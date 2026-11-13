import CryptoKit
import Foundation

/// The sign-in O2's desktop client uses, which is the one that comes with a refresh token.
///
/// The web client's sign-in ends in a session and nothing else: when O2's server drops it after an hour of silence,
/// the only way back is Telefónica's sign-in again, which is what made the provider fragile. The desktop client
/// ("omh windows client") signs in through the same Telefónica pages, but as an OAuth client of its own with
/// `access_type=offline`, and gets an access token and a refresh token. With those, a dead session is renewed by two
/// requests and no web view: the access token is handed back to `/sapi/login/oauth`, and when that is refused too, the
/// refresh token buys a new one at Telefónica.
///
/// Endpoints, client and the shape of the `Authorization` header come from `uniextra/MovistarWebDAVProxy`, which
/// speaks this flow against O2 Spain and Movistar. Other operators on the platform (o2 Germany) have no known client,
/// so they keep the web sign-in.
enum O2OAuth {
    struct Client: Equatable {
        let authorize: URL
        let token: URL
        let id: String
        let secret: String
        /// A page on O2's own server that Telefónica sends the code to. Nothing loads it: the sign-in window stops
        /// the navigation there and takes the code from the address.
        let redirect: URL
    }
    static func client(host: String) -> Client? {
        switch host.lowercased() {
        case "cloud.o2online.es":
            return Client(authorize: URL(string: "https://apiseg.telefonica.es/openid/connect/auth/oauth/v2/o2/cus/authorize")!,
                          token: URL(string: "https://apiseg.telefonica.es/openid/connect/auth/oauth/v2/o2/cus/token")!,
                          id: "21ce2068-4966-45dc-8b7f-a4a25a3a462f", secret: "aa892341-04b1-4fd5-be41-db60d4e900e7",
                          redirect: URL(string: "https://cloud.o2online.es/ui/html/clientoauth.html")!)
        case "micloud.movistar.es":
            return Client(authorize: URL(string: "https://apiseg.telefonica.es/openid/connect/cus/col/auth/oauth/v2/authorize")!,
                          token: URL(string: "https://apiseg.telefonica.es/openid/connect/cus/col/auth/oauth/v2/token")!,
                          id: "b99e5095-7a36-42c1-83b6-6f05d0f13ea1", secret: "e22fdd6b-636a-4bfc-bb4a-aa8ed6d131d8",
                          redirect: URL(string: "https://micloud.movistar.es/ui/html/clientoauth.html")!)
        default:
            return nil
        }
    }
    /// How the desktop client introduces itself, which is only said to Telefónica's token endpoint.
    static let clientAgent = "omh windows client 32.0.7.1"
    /// What is said to O2's own server instead.
    ///
    /// CloudFront sits in front of it and answers 401 to any request that calls itself the desktop client without
    /// that client's TLS handshake. It does so even for the public `system/information`, so it never reaches O2:
    /// measured from this Mac, the desktop client's name gets 401 there and any other name gets 200. That is why
    /// every `login/oauth` came back 401 even with tokens Telefónica had just issued, and why the proxy this flow
    /// comes from ended up imitating Chrome's handshake. iCloudy cannot change the handshake of `URLSession`, so it
    /// presents itself as what that handshake is: WebKit, the same identity the web sign-in always used.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"
    static let platform = "windows"

    struct Tokens: Codable, Equatable {
        var accessToken: String
        var refreshToken: String
        var expiresIn: Int
        /// When Telefónica issued them, which the platform wants back in milliseconds.
        var issued: Date
    }

    /// One sign-in in progress: what was asked for and what has to come back.
    struct Pending: Equatable {
        let client: Client
        let verifier: String
        let state: String
        let url: URL
    }
    static func begin(host: String) -> Pending? {
        guard let client = client(host: host) else { return nil }
        let verifier = random(32), state = random(12), nonce = random(12)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var components = URLComponents(url: client.authorize, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "redirect_uri", value: client.redirect.absoluteString),
            URLQueryItem(name: "scope", value: "openid"), URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "state", value: state), URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            // What makes Telefónica hand out a refresh token at all.
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "lang", value: "es"), URLQueryItem(name: "acr_values", value: "2")]
        return Pending(client: client, verifier: verifier, state: state, url: components.url!)
    }
    private static func random(_ count: Int) -> String {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }).base64URL
    }

    /// The code, when `url` is Telefónica sending the browser back with one. A different `state` means the answer
    /// belongs to another sign-in, and it is refused like any other stranger.
    static func code(in url: URL, for pending: Pending) -> String? {
        guard url.host?.lowercased() == pending.client.redirect.host?.lowercased(),
              url.path == pending.client.redirect.path,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty,
              items.first(where: { $0.name == "state" })?.value == pending.state else { return nil }
        return code
    }

    static func exchange(code: String, pending: Pending, session: URLSession) async throws -> Tokens {
        try await token(["grant_type": "authorization_code", "code": code,
                         "redirect_uri": pending.client.redirect.absoluteString, "code_verifier": pending.verifier],
                        client: pending.client, session: session, keeping: nil)
    }
    static func refresh(_ tokens: Tokens, client: Client, session: URLSession) async throws -> Tokens {
        try await token(["grant_type": "refresh_token", "refresh_token": tokens.refreshToken],
                        client: client, session: session, keeping: tokens)
    }
    private static func token(_ form: [String: String], client: Client, session: URLSession,
                              keeping old: Tokens?) async throws -> Tokens {
        var request = URLRequest(url: client.token)
        request.httpMethod = "POST"
        O2API.uncached(&request)
        request.httpShouldHandleCookies = false
        let fields = form.merging(["client_id": client.id, "client_secret": client.secret]) { mine, _ in mine }
        request.httpBody = Data(fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(formEscape($0.value))" }.joined(separator: "&").utf8)
        request.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Basic " + Data("\(client.id):\(client.secret)".utf8).base64EncodedString(),
                         forHTTPHeaderField: "Authorization")
        request.setValue(clientAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request, delegate: RedirectGuard.shared)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        O2Log.record("token de Telefónica · \(form["grant_type"] ?? "?") · HTTP \(status)"
                     + ((body["error"] as? String).map { " · \($0)" } ?? ""))
        guard (200..<300).contains(status), let access = body["access_token"] as? String, !access.isEmpty else {
            // Only a refusal of the grant itself means the tokens are gone. An outage, a gateway error or a block at
            // the edge leaves them as good as they were, and treating that as a sign-out is what threw away a
            // session that would have come back on the next try.
            if [400, 401].contains(status) || (body["error"] as? String) == "invalid_grant" {
                throw CloudError.sessionExpired(L("Telefónica no renovó el acceso a O2 Cloud (HTTP \(status))."))
            }
            throw Unavailable(detail: "token HTTP \(status)")
        }
        // A refresh may or may not rotate the refresh token. When it does not, the old one stays good.
        let refresh = (body["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? old?.refreshToken ?? ""
        return Tokens(accessToken: access, refreshToken: refresh,
                      expiresIn: O2API.number(body["expires_in"]).map(Int.init) ?? 3600, issued: Date())
    }
    private static func formEscape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Telefónica or O2 could not be asked just now. The tokens are still good; the renewal is worth trying later.
    struct Unavailable: Error, LocalizedError {
        let detail: String
        var errorDescription: String? { L("O2 Cloud no está disponible ahora mismo (\(detail)). Se volverá a intentar.") }
    }

    /// The `Authorization` header the platform reads the tokens from: `oauth` and a JSON envelope in base64.
    static func authorization(_ tokens: Tokens) -> String {
        let data: [String: Any] = ["accesstoken": tokens.accessToken, "refreshtoken": tokens.refreshToken,
                                   "expiresin": String(tokens.expiresIn), "platform": platform,
                                   "lastrefreshdate": Int64(tokens.issued.timeIntervalSince1970 * 1000)]
        let json = (try? JSONSerialization.data(withJSONObject: ["data": data], options: [.sortedKeys])) ?? Data()
        return "oauth " + json.base64EncodedString()
    }
    /// Tokens the server rotated and sent back in the same header shape, or nil when the header says nothing new.
    static func rotated(_ header: String, over tokens: Tokens) -> Tokens? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("oauth "),
              let decoded = Data(base64Encoded: String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
              let root = (try? JSONSerialization.jsonObject(with: decoded)) as? [String: Any] else { return nil }
        let inner = root["data"] as? [String: Any] ?? root
        var fresh = tokens
        if let access = inner["accesstoken"] as? String ?? inner["access_token"] as? String, !access.isEmpty {
            fresh.accessToken = access
        }
        if let refresh = inner["refreshtoken"] as? String ?? inner["refresh_token"] as? String, !refresh.isEmpty {
            fresh.refreshToken = refresh
        }
        if let expires = O2API.number(inner["expiresin"] ?? inner["expires_in"]) { fresh.expiresIn = Int(expires) }
        guard fresh.accessToken != tokens.accessToken || fresh.refreshToken != tokens.refreshToken else { return nil }
        fresh.issued = O2API.number(inner["lastrefreshdate"] ?? root["responsetime"]).flatMap(serverDate) ?? Date()
        return fresh
    }

    /// How this Mac introduces itself to the platform when it signs in as the desktop client. Stable, for the same
    /// reason as the web one: Funambol keeps a list of devices, and some deployments cap it.
    static func deviceID(host: String) -> String {
        let key = "o2OAuthDeviceID." + host
        if let stored = UserDefaults.standard.string(forKey: key), !stored.isEmpty { return stored }
        let fresh = "fol-" + Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// A session at O2, opened with the tokens.
    struct Login {
        /// Nil when a renewal brought only a new `JSESSIONID`: the key already held stays good.
        var key: String?
        var cookies: [HTTPCookie]
        var tokens: Tokens
    }
    /// The platform's times come in milliseconds, and occasionally in seconds.
    static func serverDate(_ value: Int64) -> Date? {
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: value > 100_000_000_000 ? Double(value) / 1000 : Double(value))
    }
    /// Opens a session. Also what renews one: the server takes the same access token again and hands out a new
    /// session for it, for as long as Telefónica considers the token good.
    ///
    /// `requireProof` is for that renewal. Handed an access token that has expired, the server still answers 200 and
    /// sets cookies, but the session is anonymous and the next call is refused again. A real one comes with the
    /// tokens rotated in the `Authorization` header or with the `responsetime` that was asked for. Taking cookies
    /// alone as a renewal is what made the account expire without the refresh token ever being tried; the proxy
    /// this flow comes from fell into the same trap and fixed it the same way in its 2.4.0.
    @MainActor
    static func login(host: String, tokens: Tokens, session: URLSession, requireProof: Bool = false) async throws -> Login {
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = "/sapi/login/oauth"
        components.queryItems = [URLQueryItem(name: "action", value: "login"), URLQueryItem(name: "responsetime", value: "true")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        O2API.uncached(&request)
        request.httpShouldHandleCookies = false
        request.setValue(authorization(tokens), forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(deviceID(host: host), forHTTPHeaderField: "X-deviceid")
        request.setValue("Mac", forHTTPHeaderField: "X-devicename")
        let (data, response) = try await session.data(for: request, delegate: RedirectGuard.shared)
        guard let http = response as? HTTPURLResponse else { throw CloudError.message(L("Respuesta HTTP no válida.")) }
        let fields = http.allHeaderFields as? [String: String] ?? [:]
        var cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: components.url!)
            .filter { !$0.value.isEmpty }
        O2Log.record(O2Log.describe(path: "login/oauth", action: "login", status: http.statusCode,
                                    error: O2API.errorCode(data), keyChanged: false, cookieNames: cookies.map(\.name)))
        guard (200..<300).contains(http.statusCode) else {
            guard http.statusCode == 401 else { throw Unavailable(detail: "login/oauth HTTP \(http.statusCode)") }
            throw O2API.Failure(code: "SEC-1002", message: L("O2 Cloud rechazó el acceso (HTTP \(http.statusCode))."),
                                data: nil, origin: "login/oauth login")
        }
        let body = try O2API.payload(data)
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let answered = O2API.number(envelope["responsetime"] ?? body["responsetime"]).flatMap(serverDate)
        func field(_ names: String...) -> String? {
            for name in names {
                if let value = body[name] as? String, !value.isEmpty { return value }
            }
            return nil
        }
        let rotated = http.value(forHTTPHeaderField: "Authorization").flatMap { Self.rotated($0, over: tokens) }
        if requireProof, rotated == nil, answered == nil {
            O2Log.record("login/oauth · cookies sin prueba de sesión: el token ya no vale")
            throw O2API.Failure(code: "SEC-1002", message: L("O2 Cloud abrió una sesión vacía: el token de acceso ha caducado."),
                                data: nil, origin: "login/oauth login")
        }
        // The key arrives as a cookie, in the body, or both, and its name is not always spelt the same way.
        let key = cookies.first(where: { $0.name.lowercased() == "validationkey" })?.value ?? field("validationkey", "validationKey")
        if !cookies.contains(where: { $0.name == "JSESSIONID" }), let id = field("jsessionid", "jsessionId", "JSESSIONID"),
           let cookie = HTTPCookie(properties: [.name: "JSESSIONID", .value: id, .domain: host, .path: "/", .secure: "TRUE"]) {
            cookies.append(cookie)
        }
        guard key != nil || cookies.contains(where: { $0.name == "JSESSIONID" }) else {
            throw CloudError.message(L("O2 Cloud abrió la sesión sin devolver su clave de validación."))
        }
        var current = rotated ?? tokens
        // What the platform reads as the moment the token was last refreshed, taken from its own clock as its
        // client does, rather than from this Mac's.
        if rotated == nil, let answered { current.issued = answered }
        return Login(key: key, cookies: cookies, tokens: current)
    }
}

extension Data {
    /// Base64 for URLs, without padding, which is what PKCE asks for.
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
