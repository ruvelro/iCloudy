import CryptoKit
import XCTest
@testable import iCloudy

/// The desktop client's sign-in, which is what lets an O2 session be renewed without a web view. These tests pin down
/// what goes to Telefónica and to O2, against stand-ins shaped after `uniextra/MovistarWebDAVProxy`. They cannot prove
/// the real servers still answer like this.
@MainActor
final class O2OAuthTests: XCTestCase {
    private let accountID = "o2:cloud.o2online.es:ana@ejemplo.com"
    private var store = MemoryCredentials()
    override func setUp() { store = MemoryCredentials() }
    override func tearDown() { StubProtocol.handler = nil }

    private func tokens(_ access: String = "acceso-1", _ refresh: String = "refresco-1") -> O2OAuth.Tokens {
        O2OAuth.Tokens(accessToken: access, refreshToken: refresh, expiresIn: 3600, issued: Date(timeIntervalSince1970: 1_700_000_000))
    }
    private func stubbed() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }
    private func client(tokens: O2OAuth.Tokens? = nil) -> CloudAPI {
        let cookie = HTTPCookie(properties: [.name: "JSESSIONID", .value: "vieja", .domain: "cloud.o2online.es", .path: "/"])!
        store.stored[accountID] = Credential(accessToken: "", refreshToken: "", expires: .distantFuture,
                                             secret: O2API.store(validationKey: "clave-1", cookies: [cookie],
                                                                 userAgent: O2OAuth.userAgent, tokens: tokens ?? self.tokens()))
        let account = Account(id: accountID, cloud: .o2, name: "O2 Cloud", email: "ana@ejemplo.com", clientID: "",
                              clientSecret: nil, serverURL: "https://cloud.o2online.es", bookmark: nil,
                              options: ["host": "cloud.o2online.es"])
        return CloudAPI(account: account, session: stubbed(), credentials: store)
    }
    private func savedSession() throws -> (validationKey: String, cookies: [HTTPCookie], userAgent: String?, tokens: O2OAuth.Tokens?) {
        try XCTUnwrap(O2API.restore(try XCTUnwrap(store.stored[accountID]).secret))
    }
    /// The envelope inside an `Authorization: oauth …` header.
    private func envelope(_ header: String?) throws -> [String: Any] {
        let value = try XCTUnwrap(header)
        XCTAssertTrue(value.hasPrefix("oauth "))
        let data = try XCTUnwrap(Data(base64Encoded: String(value.dropFirst(6))))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(root["data"] as? [String: Any])
    }
    private func form(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(string: "?" + requestBody(request))?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
    private let quota = Data(#"{"data":{"used":1,"quota":2,"nolimit":false}}"#.utf8)
    /// A real session: the server answers with the `responsetime` it was asked for.
    private func sessionOpened(key: String, id: String) -> (Int, [String: String], Data) {
        (200, ["Set-Cookie": "JSESSIONID=\(id); Path=/; Secure, validationkey=\(key); Path=/"],
         Data(#"{"responsetime":1763000000000,"data":{}}"#.utf8))
    }
    /// What the server answers to an access token that has expired: 200 and cookies, for an anonymous session.
    private func emptySession() -> (Int, [String: String], Data) {
        (200, ["Set-Cookie": "JSESSIONID=anonima; Path=/; Secure, validationkey=vacia; Path=/"], Data(#"{"data":{}}"#.utf8))
    }

    // MARK: - The sign-in

    func testTheSignInAsksTelefonicaForATokenThatCanBeRefreshed() throws {
        let pending = try XCTUnwrap(O2OAuth.begin(host: "cloud.o2online.es"))
        let items = try XCTUnwrap(URLComponents(url: pending.url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(pending.url.host, "apiseg.telefonica.es")
        XCTAssertTrue(pending.url.path.contains("/o2/cus/authorize"), "El cliente de O2, no el de Movistar")
        XCTAssertEqual(query["client_id"], pending.client.id)
        XCTAssertEqual(query["redirect_uri"], "https://cloud.o2online.es/ui/html/clientoauth.html")
        XCTAssertEqual(query["access_type"], "offline", "Sin esto Telefónica no da token de refresco")
        XCTAssertEqual(query["state"], pending.state)
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["code_challenge"], Data(SHA256.hash(data: Data(pending.verifier.utf8))).base64URL)

        XCTAssertNotNil(O2OAuth.client(host: "micloud.movistar.es"))
        XCTAssertNil(O2OAuth.begin(host: "cloud.o2.de"), "Sin cliente conocido se queda el acceso web")
    }

    func testOnlyTheRedirectOfThisSignInCarriesTheCode() throws {
        let pending = try XCTUnwrap(O2OAuth.begin(host: "cloud.o2online.es"))
        let state = pending.state
        func code(_ text: String) -> String? { O2OAuth.code(in: URL(string: text)!, for: pending) }
        XCTAssertEqual(code("https://cloud.o2online.es/ui/html/clientoauth.html?code=abc&state=\(state)"), "abc")
        XCTAssertNil(code("https://cloud.o2online.es/ui/html/clientoauth.html?code=abc&state=otro"), "El de otro acceso")
        XCTAssertNil(code("https://cloud.o2online.es/ui/html/clientoauth.html?code=abc"), "Sin state no se acepta")
        XCTAssertNil(code("https://evilcloud.o2online.es/ui/html/clientoauth.html?code=abc&state=\(state)"))
        XCTAssertNil(code("https://t3.o2online.es/login?code=abc&state=\(state)"), "Una página intermedia no es el final")
    }

    func testTheCodeIsTradedWithTheClientsOwnCredentials() async throws {
        let pending = try XCTUnwrap(O2OAuth.begin(host: "cloud.o2online.es"))
        var sent: URLRequest?
        StubProtocol.handler = { request in
            sent = request
            return (200, [:], Data(#"{"access_token":"acceso","refresh_token":"refresco","expires_in":"1800"}"#.utf8))
        }
        let tokens = try await O2OAuth.exchange(code: "abc", pending: pending, session: stubbed())
        XCTAssertEqual(tokens.accessToken, "acceso")
        XCTAssertEqual(tokens.refreshToken, "refresco")
        XCTAssertEqual(tokens.expiresIn, 1800, "expires_in llega a veces como texto")
        let request = try XCTUnwrap(sent)
        XCTAssertEqual(request.url, pending.client.token)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       "Basic " + Data("\(pending.client.id):\(pending.client.secret)".utf8).base64EncodedString())
        let fields = form(request)
        XCTAssertEqual(fields["grant_type"], "authorization_code")
        XCTAssertEqual(fields["code"], "abc")
        XCTAssertEqual(fields["code_verifier"], pending.verifier)
        XCTAssertEqual(fields["redirect_uri"], pending.client.redirect.absoluteString)
    }

    func testOpeningTheSessionPresentsTheTokensAndKeepsWhatComesBack() async throws {
        var sent: URLRequest?
        StubProtocol.handler = { [self] request in
            sent = request
            return sessionOpened(key: "clave-nueva", id: "sesion-nueva")
        }
        let login = try await O2OAuth.login(host: "cloud.o2online.es", tokens: tokens(), session: stubbed())
        XCTAssertEqual(login.key, "clave-nueva", "La cookie se llama validationkey, en minúsculas")
        XCTAssertEqual(login.cookies.first { $0.name == "JSESSIONID" }?.value, "sesion-nueva")
        let request = try XCTUnwrap(sent)
        XCTAssertEqual(request.url?.path, "/sapi/login/oauth")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), O2OAuth.userAgent)
        XCTAssertFalse(O2OAuth.userAgent.contains("omh"), "CloudFront rechaza con 401 ese nombre sin la huella TLS del cliente")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-deviceid"), O2OAuth.deviceID(host: "cloud.o2online.es"))
        let data = try envelope(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(data["accesstoken"] as? String, "acceso-1")
        XCTAssertEqual(data["refreshtoken"] as? String, "refresco-1")
        XCTAssertEqual(data["platform"] as? String, "windows")
        XCTAssertEqual((data["lastrefreshdate"] as? NSNumber)?.int64Value, 1_700_000_000_000, "En milisegundos")
    }

    func testAKeyThatOnlyComesInTheBodyIsTakenFromThere() async throws {
        StubProtocol.handler = { _ in (200, [:], Data(#"{"data":{"validationkey":"del-cuerpo","jsessionid":"j"}}"#.utf8)) }
        let login = try await O2OAuth.login(host: "cloud.o2online.es", tokens: tokens(), session: stubbed())
        XCTAssertEqual(login.key, "del-cuerpo")
        XCTAssertEqual(login.cookies.map(\.name), ["JSESSIONID"])
    }

    func testTokensThatComeBackRotatedReplaceTheOldOnes() throws {
        let header = O2OAuth.authorization(tokens("acceso-2", "refresco-2"))
        let rotated = try XCTUnwrap(O2OAuth.rotated(header, over: tokens()))
        XCTAssertEqual(rotated.accessToken, "acceso-2")
        XCTAssertEqual(rotated.refreshToken, "refresco-2")
        XCTAssertNil(O2OAuth.rotated(O2OAuth.authorization(tokens()), over: tokens()), "Lo mismo no es una rotación")
        XCTAssertNil(O2OAuth.rotated("Bearer x", over: tokens()))
    }

    func testTheTokensSurviveTheKeychainAndOlderSessionsStillRead() throws {
        let stored = O2API.store(validationKey: "clave", cookies: [], tokens: tokens())
        XCTAssertEqual(try XCTUnwrap(O2API.restore(stored)).tokens, tokens())
        let older = #"{"validationKey":"clave","cookies":[]}"#
        let restored = try XCTUnwrap(O2API.restore(older), "Una sesión del acceso web, sin tokens, se sigue leyendo")
        XCTAssertNil(restored.tokens)
    }

    func testEveryCallCarriesTheTokensLikeTheDesktopClient() async throws {
        var header: String?
        StubProtocol.handler = { [self] request in
            header = request.value(forHTTPHeaderField: "Authorization")
            return (200, [:], quota)
        }
        _ = try await client().storageQuota()
        XCTAssertEqual(try envelope(header)["accesstoken"] as? String, "acceso-1")
    }

    // MARK: - Renewing

    func testADeadSessionIsOpenedAgainWithTheSameTokenAndTheCallGoesThrough() async throws {
        var paths: [String] = []
        StubProtocol.handler = { [self] request in
            let url = try XCTUnwrap(request.url)
            paths.append(url.path)
            if url.path == "/sapi/login/oauth" { return sessionOpened(key: "clave-2", id: "nueva") }
            let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "validationkey" }?.value
            // The session the server dropped after an hour of silence.
            return key == "clave-1" ? (401, [:], Data()) : (200, [:], quota)
        }
        let api = client()
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        let answer = try await api.storageQuota()
        XCTAssertEqual(answer.used, 1)
        XCTAssertFalse(expired, "Nadie tiene que volver a entrar")
        XCTAssertEqual(paths, ["/sapi/media", "/sapi/login/oauth", "/sapi/media"])
        let saved = try savedSession()
        XCTAssertEqual(saved.validationKey, "clave-2", "La sesión nueva queda en el Llavero")
        XCTAssertEqual(saved.cookies.first { $0.name == "JSESSIONID" }?.value, "nueva")
        XCTAssertEqual(saved.tokens?.refreshToken, "refresco-1")
    }

    func testWhenTheTokenIsRefusedTooTheRefreshTokenBuysANewOne() async throws {
        var refreshes: [[String: String]] = []
        StubProtocol.handler = { [self] request in
            let url = try XCTUnwrap(request.url)
            if url.host == "apiseg.telefonica.es" {
                refreshes.append(form(request))
                return (200, [:], Data(#"{"access_token":"acceso-2","refresh_token":"refresco-2","expires_in":3600}"#.utf8))
            }
            if url.path == "/sapi/login/oauth" {
                let access = try envelope(request.value(forHTTPHeaderField: "Authorization"))["accesstoken"] as? String
                return access == "acceso-2" ? sessionOpened(key: "clave-2", id: "nueva") : (401, [:], Data())
            }
            let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "validationkey" }?.value
            return key == "clave-1" ? (401, [:], Data()) : (200, [:], quota)
        }
        let answer = try await client().storageQuota()
        XCTAssertEqual(answer.used, 1)
        XCTAssertEqual(refreshes.count, 1)
        XCTAssertEqual(refreshes.first?["grant_type"], "refresh_token")
        XCTAssertEqual(refreshes.first?["refresh_token"], "refresco-1")
        let saved = try savedSession()
        XCTAssertEqual(saved.tokens?.accessToken, "acceso-2")
        XCTAssertEqual(saved.tokens?.refreshToken, "refresco-2", "El de refresco rota: el viejo ya no sirve")
        XCTAssertEqual(saved.validationKey, "clave-2")
    }

    func testARefreshTokenThatRotatedIsKeptEvenIfOpeningTheSessionFails() async throws {
        StubProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "apiseg.telefonica.es" {
                return (200, [:], Data(#"{"access_token":"acceso-2","refresh_token":"refresco-2"}"#.utf8))
            }
            return (401, [:], Data())
        }
        let api = client()
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        do { _ = try await api.storageQuota(); XCTFail("Sin sesión no hay cuota") }
        catch { guard case CloudError.sessionExpired = error else { return XCTFail("Otro error: \(error)") } }
        XCTAssertTrue(expired, "Ahora sí queda caducada, y salta la renovación por la ventana")
        XCTAssertEqual(try savedSession().tokens?.refreshToken, "refresco-2", "Perderlo cerraría la cuenta para siempre")
    }

    func testTwoCallsThatFindTheSessionDeadShareOneRenewal() async throws {
        var refreshes = 0
        StubProtocol.handler = { [self] request in
            let url = try XCTUnwrap(request.url)
            if url.host == "apiseg.telefonica.es" {
                refreshes += 1
                return (200, [:], Data(#"{"access_token":"acceso-2","refresh_token":"refresco-2"}"#.utf8))
            }
            if url.path == "/sapi/login/oauth" {
                let access = try envelope(request.value(forHTTPHeaderField: "Authorization"))["accesstoken"] as? String
                return access == "acceso-2" ? sessionOpened(key: "clave-2", id: "nueva") : (401, [:], Data())
            }
            let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "validationkey" }?.value
            return key == "clave-1" ? (401, [:], Data()) : (200, [:], quota)
        }
        let api = client()
        async let first = api.storageQuota()
        async let second = api.storageQuota()
        let both = try await [first, second]
        XCTAssertEqual(both.map(\.used), [1, 1])
        XCTAssertEqual(refreshes, 1, "Un segundo refresco con el token ya gastado cerraría la cuenta")
    }

    func testAWebSignInWithoutTokensStillExpiresAsBefore() async throws {
        StubProtocol.handler = { _ in (401, [:], Data()) }
        let cookie = HTTPCookie(properties: [.name: "JSESSIONID", .value: "abc", .domain: "cloud.o2online.es", .path: "/"])!
        store.stored[accountID] = Credential(accessToken: "", refreshToken: "", expires: .distantFuture,
                                             secret: O2API.store(validationKey: "clave-1", cookies: [cookie]))
        let account = Account(id: accountID, cloud: .o2, name: "O2 Cloud", email: "ana@ejemplo.com", clientID: "",
                              clientSecret: nil, serverURL: "https://cloud.o2online.es", bookmark: nil,
                              options: ["host": "cloud.o2online.es"])
        let api = CloudAPI(account: account, session: stubbed(), credentials: store)
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        do { _ = try await api.storageQuota(); XCTFail("Debe caducar") }
        catch { guard case CloudError.sessionExpired = error else { return XCTFail("Otro error: \(error)") } }
        XCTAssertTrue(expired)
    }

    // MARK: - The window

    func testTheWindowStopsAtTheCodeAndHandsOverASessionWithTokens() async throws {
        let login = O2WebLoginModel(host: "cloud.o2online.es")
        login.network = stubbed()
        StubProtocol.handler = { [self] request in
            if request.url?.host == "apiseg.telefonica.es" {
                return (200, [:], Data(#"{"access_token":"acceso","refresh_token":"refresco","expires_in":3600}"#.utf8))
            }
            return sessionOpened(key: "clave", id: "sesion")
        }
        let pending = try XCTUnwrap(login.pending)
        XCTAssertEqual(login.start, pending.url, "Empieza en Telefónica, como el cliente de escritorio")
        var granted: O2OAuth.Login?
        login.onGranted = { session, _ in granted = session }

        XCTAssertFalse(login.intercept(URL(string: "https://t3.o2online.es/login")!), "Las páginas del acceso siguen")
        XCTAssertTrue(login.intercept(URL(string: "https://cloud.o2online.es/ui/html/clientoauth.html?code=c&state=\(pending.state)")!),
                      "La página del código no se carga")
        for _ in 0..<400 where granted == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(granted?.key, "clave")
        XCTAssertEqual(granted?.tokens.refreshToken, "refresco")
    }

    func testAServerWithoutADesktopClientKeepsTheWebSignIn() {
        let login = O2WebLoginModel(host: "cloud.o2.de")
        XCTAssertNil(login.pending)
        XCTAssertEqual(login.start.host, "cloud.o2.de")
        XCTAssertTrue(login.start.path.hasSuffix("/sapi/oauth/pkce/authorize"))
    }

    // MARK: - What made the renewal fail

    func testCookiesForAnExpiredTokenAreNotTakenForARenewal() async throws {
        var refreshes = 0
        StubProtocol.handler = { [self] request in
            let url = try XCTUnwrap(request.url)
            if url.host == "apiseg.telefonica.es" {
                refreshes += 1
                return (200, [:], Data(#"{"access_token":"acceso-2","refresh_token":"refresco-2","expires_in":3600}"#.utf8))
            }
            if url.path == "/sapi/login/oauth" {
                let access = try envelope(request.value(forHTTPHeaderField: "Authorization"))["accesstoken"] as? String
                // The trap: the expired token still gets a 200 and cookies.
                return access == "acceso-2" ? sessionOpened(key: "clave-2", id: "nueva") : emptySession()
            }
            let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "validationkey" }?.value
            return key == "clave-2" ? (200, [:], quota) : (401, [:], Data())
        }
        let api = client()
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        let answer = try await api.storageQuota()
        XCTAssertEqual(answer.used, 1)
        XCTAssertFalse(expired)
        XCTAssertEqual(refreshes, 1, "Una sesión vacía no es una renovación: hay que refrescar el token")
        XCTAssertEqual(try savedSession().validationKey, "clave-2")
    }

    func testTelefonicaBeingDownDoesNotSignTheAccountOut() async throws {
        StubProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "apiseg.telefonica.es" { return (503, [:], Data()) }
            return (401, [:], Data())
        }
        let api = client()
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        do { _ = try await api.storageQuota(); XCTFail("Sin sesión no hay cuota") }
        catch { XCTAssertTrue(error is O2OAuth.Unavailable, "Otro error: \(error)") }
        XCTAssertFalse(expired, "Los tokens siguen valiendo: se reintenta más tarde")
        XCTAssertEqual(try savedSession().tokens?.refreshToken, "refresco-1")
    }

    func testARefusedRefreshTokenDoesSignTheAccountOut() async throws {
        StubProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "apiseg.telefonica.es" { return (400, [:], Data(#"{"error":"invalid_grant"}"#.utf8)) }
            return (401, [:], Data())
        }
        let api = client()
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        do { _ = try await api.storageQuota(); XCTFail("Sin sesión no hay cuota") }
        catch { guard case CloudError.sessionExpired = error else { return XCTFail("Otro error: \(error)") } }
        XCTAssertTrue(expired)
    }

    func testABlockFromCloudFrontIsNotADeadSession() async throws {
        var logins = 0
        StubProtocol.handler = { request in
            if request.url?.path == "/sapi/login/oauth" { logins += 1 }
            return (403, ["Server": "CloudFront", "X-Cache": "Error from cloudfront"], Data("The request could not be satisfied".utf8))
        }
        let api = client()
        var expired = false
        api.sessionDidExpire = { _ in expired = true }
        do { _ = try await api.storageQuota(); XCTFail("Bloqueada") }
        catch { if case CloudError.sessionExpired = error { XCTFail("Un 403 de CloudFront no caduca la sesión") } }
        XCTAssertFalse(expired)
        XCTAssertEqual(logins, 0, "Tampoco se gasta una renovación en ello")
    }

    func testOnlyTelefonicaHearsTheDesktopClientsName() async throws {
        let pending = try XCTUnwrap(O2OAuth.begin(host: "cloud.o2online.es"))
        var agents: [String: String] = [:]
        StubProtocol.handler = { [self] request in
            agents[request.url?.host ?? ""] = request.value(forHTTPHeaderField: "User-Agent")
            if request.url?.host == "apiseg.telefonica.es" {
                return (200, [:], Data(#"{"access_token":"a","refresh_token":"r","expires_in":3600}"#.utf8))
            }
            return sessionOpened(key: "k", id: "j")
        }
        let tokens = try await O2OAuth.exchange(code: "c", pending: pending, session: stubbed())
        _ = try await O2OAuth.login(host: "cloud.o2online.es", tokens: tokens, session: stubbed())
        XCTAssertEqual(agents["apiseg.telefonica.es"], O2OAuth.clientAgent)
        XCTAssertEqual(agents["cloud.o2online.es"], O2OAuth.userAgent)
    }

    func testASessionSavedWithTheDesktopClientsNameStopsUsingIt() async throws {
        let cookie = HTTPCookie(properties: [.name: "JSESSIONID", .value: "v", .domain: "cloud.o2online.es", .path: "/"])!
        store.stored[accountID] = Credential(accessToken: "", refreshToken: "", expires: .distantFuture,
                                             secret: O2API.store(validationKey: "clave-1", cookies: [cookie],
                                                                 userAgent: O2OAuth.clientAgent, tokens: tokens()))
        let account = Account(id: accountID, cloud: .o2, name: "O2 Cloud", email: "ana@ejemplo.com", clientID: "",
                              clientSecret: nil, serverURL: "https://cloud.o2online.es", bookmark: nil,
                              options: ["host": "cloud.o2online.es"])
        var agent: String?
        StubProtocol.handler = { [self] request in
            agent = request.value(forHTTPHeaderField: "User-Agent")
            return (200, [:], quota)
        }
        _ = try await CloudAPI(account: account, session: stubbed(), credentials: store).storageQuota()
        XCTAssertEqual(agent, O2OAuth.userAgent)
    }
}
