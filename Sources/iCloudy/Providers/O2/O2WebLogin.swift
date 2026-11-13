import SwiftUI
import WebKit

/// Signing in to O2 Cloud happens on O2's own pages, inside a window of its own.
///
/// This is not a shortcut, it is the only way in. The "Acceder" button of O2's web client does nothing but navigate
/// to `/sapi/oauth/pkce/authorize`, and the server takes it from there: it sends the browser to Telefónica's Mi O2
/// sign-in, which asks either for a national identity number and a password or for a mobile number and a code sent
/// by text message, and then brings the session back. None of that can be reproduced from a form inside iCloudy.
///
/// It is also the better arrangement for the person using it. The password, or the code, is typed on O2's pages and
/// iCloudy never sees it. What iCloudy keeps afterwards is the session the server handed out, nothing more.
/// Which server to sign in to, and the WebKit store the sign-in happens in, in the shape a sheet can present.
///
/// Every window gets a store of its own. The account does not exist yet while it is open (its identifier comes from
/// what the server says once the session works), so the store is born with the window and handed to the account
/// that comes out of it. A window that ends without one has its store removed.
struct O2LoginRequest: Identifiable, Hashable {
    let host: String
    let store: UUID
    var id: UUID { store }
    init(host: String, store: UUID = UUID()) { self.host = host; self.store = store }
}

@MainActor
final class O2WebLoginModel: ObservableObject {
    /// Which server to sign in to. It is a setting and not a constant because the platform is resold by several
    /// operators: `cloud.o2online.es` is O2 Spain, `cloud.o2.de` is o2 Germany, and the protocol is the same.
    @Published private(set) var host: String
    @Published var status: String = L("Abriendo el acceso de O2…")
    @Published var failed: String?
    /// Receives the session once O2 has granted one.
    var onSuccess: (@MainActor (String, [HTTPCookie], String?, [HTTPCookie]) -> Void)?
    /// Receives the session opened as the desktop client, with the tokens that renew it, and the sign-in's cookies.
    var onGranted: (@MainActor (O2OAuth.Login, [HTTPCookie]) -> Void)?
    /// The desktop client's sign-in, on the servers that have one. The others keep the web client's.
    private(set) var pending: O2OAuth.Pending?
    /// Where the code is traded for tokens. A test hands in a stand-in.
    var network = URLSession(configuration: .ephemeral)
    /// Identifies the persistent store this sign-in happens in, which becomes the account's own.
    let store: UUID
    /// A persistent store, on purpose. O2's server ends a session after about an hour of silence, so a Mac that
    /// spends the night switched off always comes back to a dead one. What survives that is the sign-in at
    /// Telefónica, and it only survives if its cookies are kept, exactly as a browser keeps them. With them, renewing
    /// the session needs no typing, and usually no window at all.
    ///
    /// And one per account rather than the shared default: two O2 accounts in one store shared Telefónica's
    /// cookies, so signing in to the second could quietly come back as the first.
    private(set) lazy var dataStore = WKWebsiteDataStore(forIdentifier: store)
    private var watcher: Task<Void, Never>?
    private var done = false
    private weak var webView: WKWebView?
    /// True once O2's pages have taken the person somewhere other than the sign-in, which is when finishing by hand
    /// makes sense.
    @Published var canFinishByHand = false

    init(host: String, store: UUID = UUID()) {
        self.host = host; self.store = store
        pending = O2OAuth.begin(host: host)
    }

    /// Where the sign-in starts: Telefónica's page for the desktop client when this server has one, and the
    /// address O2's web client uses otherwise.
    var start: URL { pending?.url ?? O2WebSession.start(host: host) }

    /// Points the window at another operator's server. The view is rebuilt around the new host, so whatever the old
    /// one had loaded is left behind rather than half-replaced.
    func use(host newHost: String) {
        let clean = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
            .split(separator: "/").first.map(String.init) ?? ""
        guard !clean.isEmpty, clean != host else { return }
        stop()
        done = false
        canFinishByHand = false
        failed = nil
        status = L("Abriendo el acceso de O2…")
        pending = O2OAuth.begin(host: clean)
        host = clean
    }

    /// Looks at where the window is about to go. Telefónica ends the desktop client's sign-in by sending the browser
    /// to a page on O2's server with the code in the address; that page is never loaded, the code is taken from the
    /// address and traded here. Says whether the navigation has to stop.
    func intercept(_ url: URL) -> Bool {
        guard let pending, let code = O2OAuth.code(in: url, for: pending) else { return false }
        guard !done else { return true }
        done = true
        status = L("Abriendo la sesión…")
        Task { await grant(code: code, pending: pending) }
        return true
    }
    private func grant(code: String, pending: O2OAuth.Pending) async {
        do {
            let tokens = try await O2OAuth.exchange(code: code, pending: pending, session: network)
            let login = try await O2OAuth.login(host: host, tokens: tokens, session: network)
            guard self.pending == pending else { return }
            status = L("Sesión iniciada. Cerrando…")
            stop()
            onGranted?(login, await signInCookies())
        } catch {
            guard self.pending == pending else { return }
            // A code is good once. Starting again is what a second try needs, so the window is told to reload.
            done = false
            self.pending = O2OAuth.begin(host: host)
            failed = L("No se pudo abrir la sesión: \(error.localizedDescription) Vuelve a intentarlo.")
            restart?(start)
        }
    }
    /// Loads the sign-in again from the start. The web view supplies it.
    var restart: (@MainActor (URL) -> Void)?

    /// How long the watcher waits between two looks at the cookies, and how many looks it takes before giving up.
    var pollInterval: Duration = .milliseconds(700)
    var pollAttempts = 600
    /// Reads every cookie in the window's store. The web view supplies it; a test can hand in a jar of its own.
    private var readCookies: (@MainActor () async -> [HTTPCookie])?

    /// Watches the web view's cookies. The web client stores the key that authorises every later call in a cookie
    /// called `validationKey`, so its appearance is what says the session is ready.
    func watch(_ webView: WKWebView) {
        self.webView = webView
        let jar = webView.configuration.websiteDataStore.httpCookieStore
        watch { await jar.cookies() }
    }
    func watch(reading cookies: @escaping @MainActor () async -> [HTTPCookie]) {
        readCookies = cookies
        guard watcher == nil else { return }
        let interval = pollInterval, attempts = pollAttempts
        watcher = Task { [weak self] in
            for _ in 0..<attempts {
                // A cancelled sleep throws at once. Swallowing that turned "stop" into running every remaining check
                // back to back, and one of them could still hand a session to a window that had been closed.
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, !self.done, !Task.isCancelled else { return }
                let all = await self.allCookies()
                guard !Task.isCancelled else { return }
                let mine = all.filter { O2WebSession.isServerCookie($0, host: self.host) }
                // Any cookie at all appears the moment the first page loads, so offering the way out from there
                // invited people to press it before they had typed anything. A session cookie is the earliest sign
                // that there is something worth keeping.
                self.canFinishByHand = mine.contains { $0.name.uppercased().contains("SESSION") || $0.name == "validationKey" }
                guard let key = mine.first(where: { $0.name == "validationKey" })?.value, !key.isEmpty else { continue }
                let agent = await self.identity()
                let sso = await self.signInCookies()
                guard !Task.isCancelled, !self.done else { return }
                self.done = true
                self.status = L("Sesión iniciada. Cerrando…")
                self.onSuccess?(key, mine, agent, sso)
                return
            }
            guard !Task.isCancelled else { return }
            self?.failed = L("No se completó el acceso. Cierra esta ventana y vuelve a intentarlo.")
        }
    }
    func stop() { watcher?.cancel(); watcher = nil }

    /// How this window introduces itself to the server. The session is granted to that identity, so iCloudy keeps
    /// using it instead of presenting itself as a different program halfway through.
    private func identity() async -> String? {
        guard let webView else { return nil }
        let value = try? await webView.evaluateJavaScript("navigator.userAgent")
        return (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func allCookies() async -> [HTTPCookie] { await readCookies?() ?? [] }
    private func sessionCookies() async -> [HTTPCookie] {
        await allCookies().filter { O2WebSession.isServerCookie($0, host: host) }
    }
    /// The cookies of the sign-in itself, which belong to Telefónica rather than to O2. They are kept because they
    /// are what lets the session be renewed later without asking anyone anything, and because the web view throws
    /// them away when the app quits: they carry no expiry, so WebKit treats them as belonging to that run alone.
    /// Nothing outside the sign-in is taken: the window visits no other site.
    private func signInCookies() async -> [HTTPCookie] {
        await allCookies().filter { O2WebSession.isSignInCookie($0, host: host) }
    }

    /// The way out if the session is established but the key never shows up on its own. Nothing is stored unless the
    /// session really works, because the caller checks it against the server first.
    func finishByHand() async {
        guard !done else { return }
        let cookies = await sessionCookies()
        guard !cookies.isEmpty else {
            failed = L("Todavía no hay sesión. Termina de entrar en la página y vuelve a pulsar.")
            return
        }
        done = true
        onSuccess?(cookies.first { $0.name == "validationKey" }?.value ?? "", cookies, await identity(),
                   await signInCookies())
    }
}

/// The web view itself. Navigation is O2's business, so nothing here steers it.
struct O2WebView: NSViewRepresentable {
    @ObservedObject var model: O2WebLoginModel

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = model.dataStore
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: model.start))
        model.restart = { [weak webView] url in webView?.load(URLRequest(url: url)) }
        model.watch(webView)
        return webView
    }
    func updateNSView(_ webView: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let model: O2WebLoginModel
        init(model: O2WebLoginModel) { self.model = model }
        /// Server redirects come through here too, which is how Telefónica hands the code back.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let stop = navigationAction.request.url.map(model.intercept) ?? false
            decisionHandler(stop ? .cancel : .allow)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            // Stopping at the page that carries the code is a cancelled navigation, not a failure.
            if (error as NSError).domain == "WebKitErrorDomain", (error as NSError).code == 102 { return }
            if (error as NSError).code == NSURLErrorCancelled { return }
            model.failed = error.localizedDescription
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model.status = webView.url?.host.map { L("En \($0)") } ?? L("Cargando…")
        }
    }
}

struct O2WebLoginView: View {
    @Bindable var model: AppModel
    @StateObject private var login: O2WebLoginModel
    @Environment(\.dismiss) private var dismiss
    @State private var showServer = false
    @State private var server = ""

    init(model: AppModel, request: O2LoginRequest) {
        self.model = model
        _login = StateObject(wrappedValue: O2WebLoginModel(host: request.host, store: request.store))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("O2 Cloud", systemImage: "antenna.radiowaves.left.and.right").font(.headline)
                Text("Experimental").font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.orange.opacity(0.18), in: Capsule()).foregroundStyle(.orange)
                Spacer()
                Text(login.failed ?? login.status).font(.caption).foregroundStyle(login.failed == nil ? Color.secondary : Color.red)
                    .lineLimit(1).truncationMode(.middle)
                if login.canFinishByHand {
                    Button("Ya he entrado") { Task { await login.finishByHand() } }
                        .help("Úsalo solo si has iniciado sesión y esta ventana no se cierra sola")
                }
                Button(showServer ? "Ocultar servidor" : "Servidor…") {
                    server = login.host
                    showServer.toggle()
                }.help("Elegir el servidor de otro operador con la misma plataforma")
                Button("Cancelar") { finish() }.keyboardShortcut(.cancelAction)
            }.padding(12)
            if showServer {
                HStack(spacing: 8) {
                    Text("Servidor").font(.caption)
                    TextField("cloud.o2online.es", text: $server).textFieldStyle(.roundedBorder)
                    Button("Cargar") { login.use(host: server) }.disabled(server.trimmingCharacters(in: .whitespaces).isEmpty)
                }.padding(.horizontal, 12).padding(.bottom, 8)
                Text("La plataforma la revenden varios operadores. Déjalo como está para O2 España; para o2 Alemania es cloud.o2.de.")
                    .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            O2WebView(model: login).id(login.host)
            Divider()
            Text("Escribes tus datos en las páginas de O2. iCloudy no ve la contraseña ni el código: solo guarda la sesión que devuelve el servidor.")
                .font(.caption2).foregroundStyle(.secondary).padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 720, height: 720)
        .onAppear {
            login.onGranted = { session, sso in
                Task {
                    await model.completeO2(host: login.host, validationKey: session.key ?? "", cookies: session.cookies,
                                           userAgent: O2OAuth.userAgent, sso: sso, webStore: login.store,
                                           tokens: session.tokens)
                    finish()
                }
            }
            login.onSuccess = { key, cookies, agent, sso in
                Task {
                    await model.completeO2(host: login.host, validationKey: key, cookies: cookies,
                                           userAgent: agent, sso: sso, webStore: login.store)
                    finish()
                }
            }
        }
        .onDisappear {
            login.stop()
            // The store goes with the window unless an account came out of it.
            model.o2LoginEnded(store: login.store)
        }
    }
    private func finish() {
        login.stop()
        model.o2Login = nil
        dismiss()
    }
}

/// The sign-in that lives in WebKit's own store, which is not the Keychain and not iCloudy's to keep quietly.
///
/// Signing in happens on O2's pages, and what makes a silent renewal possible is that the session at Telefónica
/// outlives the one at O2. That is a credential in everything but name: with it, opening the sign-in window hands
/// out a working session without anybody typing anything. Disconnecting the account has to take it too, or
/// "disconnect" would mean rather less than it says.
enum O2WebSession {
    /// How this Mac introduces itself to the platform.
    ///
    /// Funambol keeps a list of devices per account. A fresh random identifier on every sign-in and every silent
    /// renewal filled that list with thirty entries a month, and some deployments cap it and start expelling the
    /// oldest — which is one more way for a session to die for no reason anybody can see from here.
    static func deviceID(host: String) -> String {
        let key = "o2DeviceID." + host
        if let stored = UserDefaults.standard.string(forKey: key), !stored.isEmpty { return stored }
        let fresh = "web-icloudy-" + UUID().uuidString.prefix(12)
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
    /// Where the sign-in starts. O2's own client does nothing but navigate here; the server takes it from there.
    static func start(host: String) -> URL {
        URL(string: "https://\(host)/sapi/oauth/pkce/authorize?platform=web&deviceid=\(deviceID(host: host))")
            ?? URL(string: "https://\(host)/")!
    }
    /// The operator's own domains, where the sign-in that outlives the O2 session really happens. The silent
    /// renewal keeps cookies from exactly these, so disconnecting has to clear exactly these too: one list, not two
    /// that drift apart.
    static let signInDomains = ["o2online.es", "telefonica.es", "movistar.es"]
    /// Cleared as well, although nothing is ever kept from them: o2 Germany's own domain and Telefónica's other
    /// one. Deleting more than was stored is the safe direction for a disconnection.
    private static let alsoCleared = ["o2.de", "telefonica.com"]
    /// Hosts whose stored data belongs to this sign-in: O2's own server and the operator's identity provider.
    static func belongs(_ record: String, host: String) -> Bool {
        if domain(record, covers: host) { return true }
        return signInDomains.contains(record.lowercased()) || alsoCleared.contains(record.lowercased())
    }
    /// Whether something scoped to `domain` reaches `host`, the way a browser decides whether to send a cookie.
    ///
    /// A domain covers itself and every name below it, with or without the leading dot a `Set-Cookie` may carry,
    /// and never a name that merely ends in the same letters: ".o2.es" covers "o2.es" and "x.o2.es", not
    /// "evilo2.es". Comparing bare suffixes got that last one wrong, and every filter of O2's cookies went through it.
    static func domain(_ domain: String, covers host: String) -> Bool {
        let scope = bare(domain), name = bare(host)
        guard !scope.isEmpty, !name.isEmpty else { return false }
        return name == scope || name.hasSuffix("." + scope)
    }
    private static func bare(_ name: String) -> String {
        let lower = name.lowercased()
        return lower.hasPrefix(".") ? String(lower.dropFirst()) : lower
    }
    /// A cookie of O2's own server: one it would be sent to, or one set for a name below it.
    static func isServerCookie(_ cookie: HTTPCookie, host: String) -> Bool {
        domain(cookie.domain, covers: host) || domain(host, covers: cookie.domain)
    }
    /// A cookie of the operator's sign-in, which is what lets a session be renewed later. The server's own are left
    /// out: O2 Spain's server lives under one of the sign-in domains itself.
    static func isSignInCookie(_ cookie: HTTPCookie, host: String) -> Bool {
        signInDomains.contains { domain($0, covers: cookie.domain) } && !isServerCookie(cookie, host: host)
    }

    // MARK: One store per account

    /// The account option holding the identifier of its own WebKit store.
    static let storeOption = "webStore"
    static func storeID(of account: Account) -> UUID? { account.options[storeOption].flatMap(UUID.init(uuidString:)) }
    /// The options of the O2 account a sign-in produces. A renewal keeps the account's own, its store included; a
    /// sign-in in the window hands over the store that window used.
    static func options(keeping renewing: Account?, host: String, store: UUID?) -> [String: String] {
        var options = renewing?.options ?? [:]
        options["host"] = host
        if let store { options[storeOption] = store.uuidString }
        return options
    }
    /// The store a renewal of this account runs in. An account signed in before stores were kept apart, and not yet
    /// moved to one of its own, keeps the shared default store it has always used: that is where its sign-in is, and
    /// leaving it there is better than signing anybody out.
    @MainActor
    static func dataStore(_ id: UUID?) -> WKWebsiteDataStore {
        id.map { WKWebsiteDataStore(forIdentifier: $0) } ?? .default()
    }

    /// Removes an account's store with everything in it, while `unused` says no account has claimed it.
    @MainActor
    static func discard(_ id: UUID, while unused: @escaping @MainActor () -> Bool = { true }) async {
        guard unused() else { return }
        do {
            let store = WKWebsiteDataStore(forIdentifier: id)
            await store.erase(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
        // A web view that has just closed, or a renewal just cancelled, may hold the store a moment longer, and
        // removing a store in use fails. What it held is already gone; this is only the empty shell.
        for _ in 0..<10 {
            guard unused() else { return }
            do {
                try await WKWebsiteDataStore.removeStore(forIdentifier: id)
                O2Log.record("almacén web eliminado")
                return
            } catch {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        O2Log.record("almacén web vaciado, pero no se pudo eliminar")
    }

    /// Gives accounts signed in before stores were kept apart a store of their own, carrying over what each one kept
    /// in the shared default store: O2's cookies and the sign-in's. Returns the new store of each account.
    ///
    /// Several such accounts all used the one shared store, so each gets a copy of it, which is exactly what it had.
    /// The shared store is not emptied here: that waits until the accounts have been saved pointing at their new
    /// stores, so a failure in between leaves everything where it was.
    @MainActor
    static func moveToOwnStores(_ accounts: [(id: String, host: String)]) async -> [String: UUID] {
        await moveToOwnStores(accounts, from: WKWebsiteDataStore.default().httpCookieStore,
                              makeStore: { WKWebsiteDataStore(forIdentifier: $0).httpCookieStore })
    }
    @MainActor
    static func moveToOwnStores(_ accounts: [(id: String, host: String)], from source: O2CookieJar,
                                makeStore: (UUID) -> O2CookieJar) async -> [String: UUID] {
        guard !accounts.isEmpty else { return [:] }
        let shared = await source.cookies()
        var moved: [String: UUID] = [:]
        for account in accounts {
            let id = UUID()
            let wanted = shared.filter { isServerCookie($0, host: account.host) || isSignInCookie($0, host: account.host) }
            let target = makeStore(id)
            for cookie in wanted { await target.store(cookie) }
            // WebKit refuses a cookie it considers malformed without saying so; reading back is the only way to know.
            let kept = Set(await target.cookies().map { $0.name + "@" + $0.domain })
            let refused = wanted.filter { !kept.contains($0.name + "@" + $0.domain) }.count
            O2Log.record("almacén web propio · \(wanted.count - refused) cookies llevadas"
                         + (refused == 0 ? "" : " · \(refused) rechazadas"))
            moved[account.id] = id
        }
        return moved
    }

    /// Clears this server's sign-in from the shared default store. An account with a store of its own simply has
    /// that store removed; this is for the ones still in the shared store, and for emptying it once they leave it.
    @MainActor
    static func forget(host: String) async {
        let store = WKWebsiteDataStore.default()
        let types: Set<String> = [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage,
                                  WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases]
        let records = await store.records(ofTypes: types)
        let doomed = records.filter { belongs($0.displayName, host: host) }
        guard !doomed.isEmpty else { return }
        await store.erase(ofTypes: types, for: doomed)
        O2Log.record("sesión web olvidada · \(doomed.count) registros")
    }
}

/// Where cookies are read and written: a WebKit store, or a stand-in in the tests.
@MainActor
/// WebKit's store meets it through the wrappers of `WebKitCalls.swift`, not through the `async` versions Swift
/// generates, which crashed in the Swift 6 language mode.
protocol O2CookieJar: AnyObject {
    func cookies() async -> [HTTPCookie]
    func store(_ cookie: HTTPCookie) async
}
extension WKHTTPCookieStore: O2CookieJar {}

/// Renews an O2 session without asking the person anything.
///
/// O2's server ends a session after about an hour without requests, so a Mac that was switched off overnight always
/// finds a dead one in the morning. Having to sign in by hand every day would make the provider useless.
///
/// What makes this possible is that the sign-in at Telefónica outlives the session at O2. Loading the same address
/// the web client uses, with the cookies from the last sign-in, ends with the server handing out a new session and
/// no interaction at all. Nothing is typed, nothing is stored beyond what a browser would store, and if Telefónica
/// does want to see the person again, this simply fails and the window is shown instead.
@MainActor
final class O2SilentRenewal {
    private var webView: WKWebView?
    private let host: String
    /// Where the sign-in happens. Cookies from these are kept so it can be repeated without anyone taking part.
    /// The same list the sign-in window harvests from and disconnecting clears.
    static let signInDomains = O2WebSession.signInDomains
    /// The account's own store, so renewing one account never reads, or clears, another one's sign-in.
    private let store: UUID?
    init(host: String, store: UUID?) { self.host = host; self.store = store }

    typealias Renewed = (key: String, cookies: [HTTPCookie], userAgent: String?, sso: [HTTPCookie],
                         tokens: O2OAuth.Tokens?)
    /// Returns the new session, or nil when it could not be had without the person taking part.
    func attempt(sso: [HTTPCookie] = [], timeout: TimeInterval = 25) async -> Renewed? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = O2WebSession.dataStore(store)
        let webView = WKWebView(frame: .init(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        self.webView = webView
        defer { self.webView = nil }

        // An account that signed in as the desktop client renews the same way, so it gets tokens back and the next
        // death of the session needs no web view at all.
        let pending = O2OAuth.begin(host: host)
        let catcher = O2CodeCatcher(pending: pending)
        webView.navigationDelegate = catcher
        let start = pending?.url ?? O2WebSession.start(host: host)
        // The key from the dead session is still in the store. Clearing it first means that seeing one again can
        // only mean the server has just handed out a new one, rather than this reading its own leftovers.
        let jar = configuration.websiteDataStore.httpCookieStore
        for cookie in await jar.cookies() where cookie.name == "validationKey" {
            await jar.remove(cookie)
        }
        // Put the sign-in back the way it was. Without this the web view arrives as a stranger and Telefónica shows
        // its login page, which is exactly what a real record showed happening three times in a row.
        for cookie in sso { await jar.store(cookie) }
        // Counting what was handed over says nothing about what was accepted. WebKit refuses a cookie it considers
        // malformed, and a rejected one looks exactly like one that was never kept. So the jar is read back.
        let present = Set(await jar.cookies().map(\.name))
        let accepted = sso.filter { present.contains($0.name) }.map(\.name)
        let refused = sso.filter { !present.contains($0.name) }.map(\.name)
        O2Log.record("renovación silenciosa · acceso restaurado: \(accepted.count) de \(sso.count)"
                     + (accepted.isEmpty ? "" : " [\(accepted.joined(separator: ","))]")
                     + (refused.isEmpty ? "" : " · rechazadas [\(refused.joined(separator: ","))]"))
        webView.load(URLRequest(url: start))

        O2Log.record("renovación silenciosa · empieza")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // Cancelled means the account was disconnected or signed in to again: the web view stops here rather
            // than carrying on to a session nobody will adopt.
            do { try await Task.sleep(nanoseconds: 700_000_000) } catch { break }
            if let code = catcher.code, let pending {
                let network = URLSession(configuration: .ephemeral)
                defer { network.invalidateAndCancel() }
                do {
                    let tokens = try await O2OAuth.exchange(code: code, pending: pending, session: network)
                    let login = try await O2OAuth.login(host: host, tokens: tokens, session: network)
                    guard !Task.isCancelled else { break }
                    let fresh = await jar.cookies().filter { O2WebSession.isSignInCookie($0, host: host) }
                    O2Log.record("renovación silenciosa · conseguida sin intervención, con token")
                    return (login.key ?? "", login.cookies, O2OAuth.userAgent, fresh, login.tokens)
                } catch {
                    O2Log.record("renovación silenciosa · el código no abrió sesión: \(error.localizedDescription)")
                    return nil
                }
            }
            let cookies = await configuration.websiteDataStore.httpCookieStore.cookies()
            guard !Task.isCancelled else { break }
            let mine = cookies.filter { O2WebSession.isServerCookie($0, host: host) }
            if let key = mine.first(where: { $0.name == "validationKey" })?.value, !key.isEmpty {
                let agent = (try? await webView.evaluateJavaScript("navigator.userAgent")) as? String
                guard !Task.isCancelled else { break }
                let fresh = cookies.filter { O2WebSession.isSignInCookie($0, host: host) }
                O2Log.record("renovación silenciosa · conseguida sin intervención")
                return (key, mine, agent, fresh, nil)
            }
        }
        if Task.isCancelled {
            webView.stopLoading()
            O2Log.record("renovación silenciosa · cancelada")
            return nil
        }
        // Normally this means Telefónica wants to see the person again. Saying which page it stopped on is the only
        // clue available afterwards, and it is why this is written down at all.
        let stuck = webView.url?.host ?? "sin página"
        O2Log.record("renovación silenciosa · no se pudo, se quedó en \(stuck)")
        return nil
    }
}

/// Stops a hidden renewal at the page Telefónica sends the code to, and keeps the code.
@MainActor
final class O2CodeCatcher: NSObject, WKNavigationDelegate {
    private let pending: O2OAuth.Pending?
    private(set) var code: String?
    init(pending: O2OAuth.Pending?) { self.pending = pending }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if let pending, let url = navigationAction.request.url, let found = O2OAuth.code(in: url, for: pending) {
            code = found
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }
}
