import XCTest
@testable import iCloudy

@MainActor
final class TokenTests: XCTestCase {
    private let account = Account(id: "google:1", cloud: .google, name: "Test", email: "test@example.com", clientID: "client", clientSecret: "desktop-metadata")
    private let tokenHost = "oauth2.googleapis.com"

    private func client(_ store: MemoryCredentials) -> CloudAPI {
        makeStubbedClient(account, credentials: store)
    }
    private func credential(expiresIn seconds: TimeInterval, access: String = "old") -> Credential {
        Credential(accessToken: access, refreshToken: "refresh-1", expires: Date().addingTimeInterval(seconds))
    }
    private let refreshed = Data(#"{"access_token":"fresh","refresh_token":"refresh-2","expires_in":3600}"#.utf8)

    func testExpiredTokenIsRefreshedOnceForConcurrentCallersAndRotationIsStored() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: -10)
        var posts = 0
        var sent: [String] = []
        StubProtocol.handler = { [tokenHost, refreshed] request in
            XCTAssertEqual(request.url?.host, tokenHost)
            let body = requestBody(request)
            XCTAssertTrue(body.contains("grant_type=refresh_token"))
            XCTAssertTrue(body.contains("client_secret=desktop-metadata"))
            sent.append(["refresh-1", "refresh-2"].first { body.contains("refresh_token=" + $0) } ?? "otro")
            posts += 1
            return (200, [:], refreshed)
        }
        let api = client(store)
        async let first = api.token()
        async let second = api.token()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, "fresh"); XCTAssertEqual(b, "fresh")
        XCTAssertEqual(posts, 1, "Concurrent callers share one refresh")
        XCTAssertEqual(store.stored[account.id]?.refreshToken, "refresh-2", "Rotated refresh tokens must be persisted")
        XCTAssertGreaterThan(store.stored[account.id]?.expires ?? .distantPast, Date())
        let readsSoFar = store.reads
        _ = try await api.token()
        XCTAssertEqual(posts, 1, "A fresh token is served from memory")
        XCTAssertEqual(store.reads, readsSoFar, "And without going back to the Keychain")
        // Renewing does read it again, on purpose: another client sharing the entry may have got there first.
        _ = try await api.token(force: true)
        XCTAssertGreaterThan(store.reads, readsSoFar)
        XCTAssertEqual(posts, 2)
        XCTAssertEqual(sent, ["refresh-1", "refresh-2"], "Y se gasta el token rotado, no el original")
    }

    func testTwoClientsSharingOneCredentialRenewItOnceBetweenThem() async throws {
        // A shared drive borrows the credential of the account it came from, so two clients read and write the same
        // entry. Microsoft retires the refresh token it just handed out, so two separate renewals leave one of them
        // holding a token the provider has already thrown away, and that account goes to "expired" for no reason.
        let parent = Account(id: "microsoft:1", cloud: .microsoft, name: "Ana", email: "ana@ejemplo.com", clientID: "client", clientSecret: nil)
        let drive = Account.scoped(to: "b!lib", named: "Documentos", from: parent)
        XCTAssertEqual(drive.credentialKey, parent.id)
        let store = MemoryCredentials(); store.stored[parent.id] = credential(expiresIn: -10)
        var used: [String] = []
        StubProtocol.handler = { request in
            let body = requestBody(request)
            used.append(body.contains("refresh_token=refresh-1") ? "refresh-1" : "otro")
            return (200, [:], Data(#"{"access_token":"fresh","refresh_token":"refresh-2","expires_in":3600}"#.utf8))
        }
        let config = StubProtocol.configuration()
        let session = URLSession(configuration: config)
        let parentAPI = CloudAPI(account: parent, session: session, credentials: store)
        let driveAPI = CloudAPI(account: drive, session: session, credentials: store)
        async let a = parentAPI.token()
        async let b = driveAPI.token()
        let (first, second) = try await (a, b)
        XCTAssertEqual(first, "fresh"); XCTAssertEqual(second, "fresh")
        XCTAssertEqual(used, ["refresh-1"], "Una sola renovación entre las dos cuentas")

        // And a client whose copy in memory is older than what another one wrote renews from the newest refresh
        // token, not from the one the provider has already retired.
        let apart = MemoryCredentials()
        apart.stored[parent.id] = Credential(accessToken: "viejo", refreshToken: "refresh-1", expires: Date().addingTimeInterval(-10))
        var spent: [String] = []
        StubProtocol.handler = { request in
            let body = requestBody(request)
            spent.append(["refresh-1", "refresh-3", "refresh-9"].first { body.contains("refresh_token=" + $0) } ?? "otro")
            return (200, [:], Data(#"{"access_token":"a","refresh_token":"refresh-9","expires_in":3600}"#.utf8))
        }
        let solo = CloudAPI(account: parent, session: session, credentials: apart)
        _ = try await solo.token()
        XCTAssertEqual(spent, ["refresh-1"], "La primera vez gasta el que había")
        // Another account sharing the entry renews it behind this one's back and leaves a newer copy in the Keychain.
        apart.stored[parent.id] = Credential(accessToken: "de otro", refreshToken: "refresh-3", expires: Date().addingTimeInterval(7200))
        _ = try await solo.token(force: true)
        XCTAssertEqual(spent, ["refresh-1", "refresh-3"], "Y después gasta el más nuevo, no el que ya está muerto")
    }

    func testAKeychainThatRefusesTheWriteDoesNotThrowAwayTheOnlyLiveToken() async throws {
        // The provider has already retired the old refresh token by the time the write happens. Losing the new one
        // as well would mean no working token at all, and the account would break in the middle of a transfer.
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: -10)
        store.refuseSaves = true
        StubProtocol.handler = { [refreshed] _ in (200, [:], refreshed) }
        let api = client(store)
        var warning: String?
        api.credentialSaveDidFail = { warning = $0 }
        let renewed = try await api.token()
        XCTAssertEqual(renewed, "fresh", "La sesión renovada se usa aunque no se pueda guardar")
        let again = try await api.token()
        XCTAssertEqual(again, "fresh", "Y se sigue usando desde memoria")
        XCTAssertFalse(api.sessionExpired)
        XCTAssertEqual(store.stored[account.id]?.refreshToken, "refresh-1", "El Llavero se quedó como estaba")
        let message = try XCTUnwrap(warning)
        XCTAssertTrue(message.contains("Llavero") || message.contains("volver a conectarla"), message)
    }

    func testWhatIsWorthRepeatingDependsOnTheStatusAndTheMethod() {
        // A 429 means the provider did not process the request at all, so repeating it is safe whatever it was. A 5xx
        // may have been applied before the error came back, so a POST that creates something is not repeated.
        XCTAssertNil(CloudSession.retryDelay(response(429), method: "POST", attempt: 0), "Podría haber creado la carpeta")
        XCTAssertNil(CloudSession.retryDelay(response(503), method: "POST", attempt: 0))
        XCTAssertNotNil(CloudSession.retryDelay(response(429), method: "POST", attempt: 0, repeatable: true), "Salvo que sea una lectura")
        XCTAssertNotNil(CloudSession.retryDelay(response(503), method: "POST", attempt: 0, repeatable: true))
        for method in ["GET", "PUT", "DELETE"] {
            XCTAssertNotNil(CloudSession.retryDelay(response(429), method: method, attempt: 0), method)
            XCTAssertNotNil(CloudSession.retryDelay(response(503), method: method, attempt: 0), method)
        }
        // A PATCH may append or increment; only the callers that know theirs is a rename or a move opt in.
        XCTAssertNil(CloudSession.retryDelay(response(503), method: "PATCH", attempt: 0), "Un PATCH no es idempotente por definición")
        XCTAssertNotNil(CloudSession.retryDelay(response(503), method: "PATCH", attempt: 0, repeatable: true))
        // MKCOL, MOVE and COPY: again after a refusal, never after a failure that may have been applied.
        XCTAssertNotNil(CloudSession.retryDelay(response(429), method: "MOVE", attempt: 0, onlyRefusals: true))
        XCTAssertNotNil(CloudSession.retryDelay(response(503), method: "MKCOL", attempt: 0, onlyRefusals: true))
        XCTAssertNil(CloudSession.retryDelay(response(500), method: "COPY", attempt: 0, onlyRefusals: true))
        XCTAssertNil(CloudSession.retryDelay(response(502), method: "PUT", attempt: 0, onlyRefusals: true), "Restringe también a los idempotentes")
        XCTAssertNil(CloudSession.retryDelay(response(404), method: "GET", attempt: 0))
        XCTAssertNil(CloudSession.retryDelay(response(200), method: "GET", attempt: 0))
        XCTAssertNil(CloudSession.retryDelay(nil, method: "GET", attempt: 0))
        // What the provider asks for wins over the backoff, within reason.
        XCTAssertEqual(CloudSession.retryDelay(response(429, retryAfter: "7"), method: "GET", attempt: 0), 7)
        XCTAssertEqual(CloudSession.retryDelay(response(429, retryAfter: "9999"), method: "GET", attempt: 0), 120, "Con un tope")
        XCTAssertEqual(CloudSession.retryDelay(response(429), method: "GET", attempt: 3), 8, "Sin cabecera, se duplica la espera")
    }
    private func response(_ status: Int, retryAfter: String? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: status, httpVersion: nil,
                        headerFields: retryAfter.map { ["Retry-After": $0] })!
    }

    func testARefusalWithRetryAfterIsRepeatedAndTheWaitTravelsToTheQueue() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: 3600)
        var attempts = 0
        StubProtocol.handler = { _ in
            attempts += 1
            if attempts == 1 { return (429, ["Retry-After": "1"], Data(#"{"error":{"message":"rate limit"}}"#.utf8)) }
            return (200, [:], Data(#"{"ok":true}"#.utf8))
        }
        let api = client(store)
        // A rename is a PATCH: repeating it leaves the same name, so it is safe to wait and ask again.
        let result = try await api.json(URL(string: "https://www.googleapis.com/drive/v3/files/abc")!, method: "PATCH", body: ["name": "x"], repeatable: true)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(attempts, 2)

        // The wait the provider asked for travels with the error, and the transfer queue honours it instead of its
        // own count-down, which was what turned one refusal into three in a couple of seconds.
        let refusal = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 429, httpVersion: nil,
                                      headerFields: ["Retry-After": "12"])!
        do {
            try HTTP.validate(refusal, data: Data())
            XCTFail("Un 429 es un error")
        } catch let error as ServiceError {
            XCTAssertEqual(error.retryAfter, 12)
            XCTAssertTrue(error.retryable)
            XCTAssertEqual(TransferQueue.retryWait(after: error, attempt: 0, base: 1), 12)
            XCTAssertEqual(TransferQueue.retryWait(after: error, attempt: 2, base: 1), 12, "No se duplica lo que el proveedor ya fijó")
        }
        let silent = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 503, httpVersion: nil, headerFields: nil)!
        do { try HTTP.validate(silent, data: Data()); XCTFail("Un 503 es un error") }
        catch let error as ServiceError {
            XCTAssertNil(error.retryAfter)
            XCTAssertEqual(TransferQueue.retryWait(after: error, attempt: 2, base: 1), 4, "Sin cabecera, la espera se duplica")
        }
        XCTAssertEqual(TransferQueue.retryWait(after: URLError(.timedOut), attempt: 1, base: 0.5), 1)
        // And una espera desmedida se recorta, para que la cola no se quede parada media hora.
        let patient = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 429, httpVersion: nil,
                                      headerFields: ["Retry-After": "3600"])!
        do { try HTTP.validate(patient, data: Data()); XCTFail("Un 429 es un error") }
        catch let error as ServiceError { XCTAssertEqual(TransferQueue.retryWait(after: error, attempt: 0, base: 1), RetryAfter.cap) }
    }

    func testInvalidGrantMarksTheSessionExpiredWithTheProviderDetail() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: -10)
        var posts = 0
        StubProtocol.handler = { _ in
            posts += 1
            return (400, [:], Data(#"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#.utf8))
        }
        let api = client(store)
        var notifications = 0
        api.sessionDidExpire = { _ in notifications += 1 }
        do { _ = try await api.token(); XCTFail("Expected an expired session") }
        catch let error as CloudError {
            XCTAssertTrue(error.isSessionExpired)
            XCTAssertTrue(error.localizedDescription.contains("revoked"), error.localizedDescription)
        }
        XCTAssertTrue(api.sessionExpired)
        XCTAssertEqual(notifications, 1)
        do { _ = try await api.token(); XCTFail("Expected an expired session") }
        catch let error as CloudError { XCTAssertTrue(error.isSessionExpired) }
        XCTAssertEqual(posts, 1, "An expired session must not hammer the token endpoint")
    }

    func testTransientTokenEndpointFailureIsNotAnExpiredSession() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: -10)
        StubProtocol.handler = { _ in (503, [:], Data()) }
        let api = client(store)
        do { _ = try await api.token(); XCTFail("Expected a service error") }
        catch let error as ServiceError { XCTAssertTrue(error.retryable) }
        XCTAssertFalse(api.sessionExpired)
    }

    func testUnauthorizedResponseForcesOneRefreshAndRetries() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: 3600)
        var sequence: [String] = []
        StubProtocol.handler = { [tokenHost, refreshed] request in
            if request.url?.host == tokenHost { sequence.append("refresh"); return (200, [:], refreshed) }
            let bearer = request.value(forHTTPHeaderField: "Authorization") ?? ""
            sequence.append(bearer)
            if bearer == "Bearer old" { return (401, [:], Data(#"{"error":{"code":401,"message":"Invalid Credentials"}}"#.utf8)) }
            return (200, [:], Data(#"{"ok":true}"#.utf8))
        }
        let api = client(store)
        let result = try await api.json(URL(string: "https://www.googleapis.com/drive/v3/about?fields=storageQuota")!)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(sequence, ["Bearer old", "refresh", "Bearer fresh"])
        XCTAssertFalse(api.sessionExpired)
    }

    func testRepeatedUnauthorizedAfterRefreshExpiresTheSession() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: 3600)
        var dataRequests = 0, refreshes = 0
        StubProtocol.handler = { [tokenHost, refreshed] request in
            if request.url?.host == tokenHost { refreshes += 1; return (200, [:], refreshed) }
            dataRequests += 1
            return (401, [:], Data())
        }
        let api = client(store)
        var notifications = 0
        api.sessionDidExpire = { _ in notifications += 1 }
        do { _ = try await api.json(URL(string: "https://www.googleapis.com/drive/v3/files")!); XCTFail("Expected an expired session") }
        catch let error as CloudError { XCTAssertTrue(error.isSessionExpired) }
        XCTAssertEqual(dataRequests, 2); XCTAssertEqual(refreshes, 1); XCTAssertEqual(notifications, 1)
        XCTAssertTrue(api.sessionExpired)
    }

    func testMissingCredentialExpiresWithoutNetwork() async throws {
        StubProtocol.handler = { _ in XCTFail("No credential, no request"); return (500, [:], Data()) }
        let api = client(MemoryCredentials())
        do { _ = try await api.token(); XCTFail("Expected an expired session") }
        catch let error as CloudError { XCTAssertTrue(error.isSessionExpired) }
    }
}

/// Google's consent screen lets people untick the Drive scope and still returns a token. Before, such an account looked
/// connected and every folder failed with "Request had insufficient authentication scopes".
extension TokenTests {
    private var scopeRefusal: Data {
        Data(#"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","errors":[{"message":"Insufficient Permission","domain":"global","reason":"insufficientPermissions"}],"status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT","domain":"googleapis.com"}]}}"#.utf8)
    }

    func testASignInWithoutTheDriveScopeIsRefusedBeforeTheAccountIsSaved() {
        let drive = OAuthProviderSettings.google.requiredScopes
        XCTAssertEqual(drive, ["https://www.googleapis.com/auth/drive"])
        XCTAssertEqual(OAuth.missingScopes(granted: "openid https://www.googleapis.com/auth/userinfo.email", required: drive), drive)
        XCTAssertEqual(OAuth.missingScopes(granted: "openid https://www.googleapis.com/auth/drive email", required: drive), [])
        XCTAssertNil(OAuth.missingScopes(granted: nil, required: drive), "A response that names no scopes granted what was asked")
        XCTAssertTrue(OAuthProviderSettings.microsoft.requiredScopes.isEmpty)
    }

    func testGoogleScopeRefusalIsReadAsSuch() {
        let (code, message) = HTTP.errorDetails(scopeRefusal)
        XCTAssertEqual(code, ServiceError.scopeInsufficient)
        XCTAssertTrue(message?.contains("Vuelve a conectarla") == true, message ?? "")
        // The older shape, with the reason only in `errors`, means the same thing.
        let legacy = Data(#"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","errors":[{"reason":"insufficientPermissions"}]}}"#.utf8)
        XCTAssertEqual(HTTP.errorDetails(legacy).code, ServiceError.scopeInsufficient)
        // Any other permission refusal stays what it was.
        let other = Data(#"{"error":{"code":403,"message":"The user does not have sufficient permissions for this file.","errors":[{"reason":"insufficientFilePermissions"}]}}"#.utf8)
        XCTAssertNotEqual(HTTP.errorDetails(other).code, ServiceError.scopeInsufficient)
    }

    func testAMissingScopeMarksTheAccountForReconnectionInsteadOfFailingEveryFolder() async throws {
        let store = MemoryCredentials(); store.stored[account.id] = credential(expiresIn: 3600)
        var requests = 0
        StubProtocol.handler = { [scopeRefusal] _ in requests += 1; return (403, [:], scopeRefusal) }
        let api = client(store)
        var notifications = 0
        api.sessionDidExpire = { _ in notifications += 1 }
        do { _ = try await api.list(parent: "root"); XCTFail("Expected an expired session") }
        catch let error as CloudError {
            XCTAssertTrue(error.isSessionExpired)
            XCTAssertTrue(error.localizedDescription.contains("Google Drive"), error.localizedDescription)
        }
        XCTAssertTrue(api.sessionExpired)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(requests, 1, "Renewing the token brings back the same grant, so it is not tried")
    }
}
