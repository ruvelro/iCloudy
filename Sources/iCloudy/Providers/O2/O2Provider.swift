import Foundation

/// O2 Cloud, the storage that comes with an O2 line in Spain and Germany. Under the brand it is Funambol
/// OneMediaHub, whose API O2 neither documents nor promises to keep: what iCloudy speaks is the protocol its own web
/// client uses. That is why the provider is marked experimental, like Mega.
///
/// Two things shape the code. Folders and files live in separate numbering spaces, so a folder 12 and a file 12 are
/// different things; iCloudy prefixes every identifier to keep them apart. And each file has a media type, picture,
/// video, audio or file, which decides the endpoint that renames or deletes it.
@MainActor
final class O2Session {
    let host: String
    /// Sent with every request beside the session cookie. The server rotates it and says so with SEC-1003.
    var validationKey: String
    /// The cookies the web sign-in produced. They are sent as a header rather than left to URLSession's own jar, so
    /// the session belongs to this account alone and never leaks into another provider's requests. That also means
    /// following `Set-Cookie` by hand, which matters: this is how the server renews the session.
    private(set) var cookies: [HTTPCookie]
    /// The browser identity the session was granted to. A session handed to one client and then used by another that
    /// introduces itself differently is a thing servers reject, so iCloudy keeps presenting the same one.
    let userAgent: String?
    /// Set when the server renewed something, so the caller knows the Keychain copy is behind.
    var renewed = false
    var rootFolder: String?
    /// The desktop client's tokens, when the account signed in that way. Every call carries them, as that client
    /// does, and they are what renews the session once the server has dropped it.
    var tokens: O2OAuth.Tokens?
    init(host: String, validationKey: String, cookies: [HTTPCookie] = [], userAgent: String? = nil,
         tokens: O2OAuth.Tokens? = nil) {
        self.host = host; self.validationKey = validationKey; self.cookies = cookies; self.userAgent = userAgent
        self.tokens = tokens
    }
    /// Headers every request to this server carries, whatever it is asking for.
    func apply(to request: inout URLRequest) {
        // The platform checks the referer on every call; without it the request is refused as cross-site.
        request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        request.httpShouldHandleCookies = false
        if let cookieHeader { request.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        if let tokens {
            request.setValue(O2OAuth.authorization(tokens), forHTTPHeaderField: "Authorization")
            request.setValue(O2OAuth.deviceID(host: host), forHTTPHeaderField: "X-deviceid")
        }
    }
    /// Takes over a session the server has just opened for the same tokens.
    func adopt(_ login: O2OAuth.Login) {
        absorb(login.cookies)
        if let key = login.key { validationKey = key }
        tokens = login.tokens
        renewed = true
    }
    /// Takes in whatever the server just set. The platform renews the key through the cookie rather than through the
    /// body, so ignoring this is what made sessions die after a few minutes of use.
    func absorb(_ fresh: [HTTPCookie]) {
        guard !fresh.isEmpty else { return }
        var merged = cookies
        for cookie in fresh {
            // A server clears a cookie by sending it back empty or already expired. Storing that over a good value
            // would send an empty session on the next call, which looks exactly like an expired account.
            let cleared = cookie.value.isEmpty || (cookie.expiresDate.map { $0 < Date() } ?? false)
            guard !cleared else { continue }
            guard merged.first(where: { $0.name == cookie.name })?.value != cookie.value else { continue }
            merged.removeAll { $0.name == cookie.name }
            merged.append(cookie)
            renewed = true
            // The web client spells it validationKey; the session the desktop client opens, validationkey.
            if cookie.name.lowercased() == "validationkey", cookie.value != validationKey { validationKey = cookie.value }
        }
        cookies = merged
    }
    var cookieHeader: String? {
        guard !cookies.isEmpty else { return nil }
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
}

/// How a renewal with the desktop client's tokens ended.
enum O2Renewal: Sendable {
    case renewed
    /// Telefónica or O2 said no: the tokens are spent and only signing in again helps.
    case refused
    /// Nobody could be asked. The tokens are kept and the next call tries again.
    case unavailable(String)
}

/// Which endpoint a file is renamed or deleted through.
enum O2MediaKind: String {
    case picture, video, audio, file
    /// The server names the property itself, but neither it nor the content type can be requested as fields, so a
    /// listing may carry neither. The name then decides, which is enough because the four kinds map onto media types.
    static func of(_ values: [String: Any], name: String = "") -> O2MediaKind {
        if let named = (values["mediatype"] as? String).flatMap(O2MediaKind.init(rawValue:)) { return named }
        var type = (values["contenttype"] as? String ?? "").lowercased()
        if type.isEmpty, !name.isEmpty { type = CloudSession.mime(forName: name).lowercased() }
        if type.hasPrefix("image/") { return .picture }
        if type.hasPrefix("video/") { return .video }
        if type.hasPrefix("audio/") { return .audio }
        return .file
    }
}

@MainActor
final class O2Provider: CloudSession, CloudProvider {
    var o2SessionCache: O2Session?
    /// The token renewal in flight. Two calls that find the session dead at once share it: the refresh token may
    /// rotate when used, and a second renewal with the one just spent would fail and sign the account out.
    var o2TokenRenewal: Task<O2Renewal, Never>?
    override func dropCaches() { o2SessionCache?.rootFolder = nil }
    override func invalidate() { super.invalidate(); o2SessionCache = nil }
}

extension O2Provider {
    // MARK: - Identifiers

    /// Folders and files are numbered separately, so the kind travels inside the identifier.
    nonisolated static func o2FolderID(_ id: String) -> String { "f:" + id }
    nonisolated static func o2MediaID(_ id: String, kind: O2MediaKind) -> String { "m:\(kind.rawValue):\(id)" }
    /// Reads one back. A folder gives a nil kind.
    nonisolated static func o2Split(_ id: String) -> (value: String, kind: O2MediaKind?)? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2, parts[0] == "f" { return (parts[1], nil) }
        if parts.count == 3, parts[0] == "m", let kind = O2MediaKind(rawValue: parts[1]) { return (parts[2], kind) }
        return nil
    }
    private func o2Folder(_ id: String) async throws -> String {
        if id == "root" { return try await o2Root() }
        guard let parsed = Self.o2Split(id), parsed.kind == nil else {
            throw CloudError.message(L("Ese destino no es una carpeta de O2 Cloud."))
        }
        return parsed.value
    }
    private func o2Media(_ file: CloudFile) throws -> (value: String, kind: O2MediaKind) {
        guard let parsed = Self.o2Split(file.id), let kind = parsed.kind else {
            throw CloudError.message(L("Ese elemento de O2 Cloud no es un archivo."))
        }
        return (parsed.value, kind)
    }

    // MARK: - Session

    var o2Host: String { account.options["host"] ?? "cloud.o2online.es" }

    /// Restores the session obtained through O2's own sign-in pages. There is no password to replay. An account signed
    /// in as the desktop client also has tokens, which renew the session; one signed in through the web client does
    /// not, and when its session goes the only way back is signing in again.
    func o2Session() throws -> O2Session {
        guard !invalidated else { throw CancellationError() }
        if let o2SessionCache { return o2SessionCache }
        guard let credential = try credentials.read(account.credentialKey),
              let restored = O2API.restore(credential.secret) else {
            throw CloudError.sessionExpired(L("La sesión de O2 Cloud ha caducado. Vuelve a iniciar sesión."))
        }
        // Sessions written before CloudFront was found to refuse the desktop client's name kept that name; carrying
        // it on would get every call refused.
        let agent = restored.userAgent == O2OAuth.clientAgent ? O2OAuth.userAgent : restored.userAgent
        let state = O2Session(host: o2Host, validationKey: restored.validationKey, cookies: restored.cookies,
                              userAgent: agent, tokens: restored.tokens)
        o2SessionCache = state
        return state
    }

    /// Runs one exchange with this server and, when the platform answers that the validation key has just rotated,
    /// runs it again with the new one.
    ///
    /// Everything that talks to O2 goes through here: the plain calls, the upload and the download. The last two
    /// used to build their own requests and skip all of it, so a key that rotated mid-transfer lost the whole
    /// transfer with a message about a password nobody had typed, and a session that had really ended left the
    /// account looking healthy, with no renewal attempted and no way back but noticing by hand.
    func o2Retrying<T>(_ path: String, _ action: String, _ work: (O2Session) async throws -> T) async throws -> T {
        let state = try o2Session()
        do { return try await o2Rotating(state, work) }
        catch let error as O2API.Failure where Self.o2IsDead(error) {
            // A session opened with the desktop client's tokens can be opened again with them, without anybody
            // taking part. Only when that fails too is the account really signed out.
            guard state.tokens != nil else { throw o2Expire(error, path, action) }
            switch await o2Renew(state) {
            case .renewed: break
            case .refused: throw o2Expire(error, path, action)
            // Telefónica or O2 could not be reached. The tokens are still good, so the account is not signed out:
            // the next call, or the next keep-alive, tries again.
            case .unavailable(let detail): throw O2OAuth.Unavailable(detail: detail)
            }
            do { return try await o2Rotating(state, work) }
            catch let again as O2API.Failure where Self.o2IsDead(again) { throw o2Expire(again, path, action) }
        }
    }
    /// The session is over, as opposed to a key that rotated and came with its replacement.
    nonisolated static func o2IsDead(_ error: O2API.Failure) -> Bool {
        error.isExpiredSession || (error.code == "SEC-1003" && (error.data ?? "").isEmpty)
    }
    /// Runs the work and, when the platform answers that the validation key has just rotated, runs it again with the
    /// new one. The key rotates while the session lives on, and the replacement comes inside the error itself.
    private func o2Rotating<T>(_ state: O2Session, _ work: (O2Session) async throws -> T) async throws -> T {
        do {
            let result = try await work(state)
            o2Persist(state)
            return result
        } catch let error as O2API.Failure where error.code == "SEC-1003" && !(error.data ?? "").isEmpty {
            state.validationKey = error.data!
            state.renewed = true
            o2Persist(state)
            let result = try await work(state)
            o2Persist(state)
            return result
        }
    }
    private func o2Expire(_ error: O2API.Failure, _ path: String, _ action: String) -> CloudError {
        let origin = error.origin ?? path + " " + action
        let detail = error.code == "SEC-1003" ? L("SEC-1003 sin clave nueva, en \(origin)") : L("\(error.code) en \(origin)")
        expireSession(detail)
        return CloudError.sessionExpired(L("La sesión de O2 Cloud ha caducado (\(detail)). Vuelve a iniciar sesión."))
    }

    /// Opens a new session for a dead one with the desktop client's tokens: first by handing the access token back
    /// to the platform, which is what its own client does, and when Telefónica no longer accepts it, by trading the
    /// refresh token for new ones. Says whether a working session came out of it.
    func o2Renew(_ state: O2Session) async -> O2Renewal {
        if let running = o2TokenRenewal { return await running.value }
        let task = Task { @MainActor in await self.o2RenewNow(state) }
        o2TokenRenewal = task
        defer { o2TokenRenewal = nil }
        return await task.value
    }
    private func o2RenewNow(_ state: O2Session) async -> O2Renewal {
        guard let tokens = state.tokens, !invalidated else { return .refused }
        O2Log.record("renovación con token · empieza")
        do {
            let login = try await O2OAuth.login(host: state.host, tokens: tokens, session: session, requireProof: true)
            state.adopt(login)
            o2Persist(state)
            O2Log.record("renovación con token · sesión nueva con el mismo token")
            return .renewed
        } catch {
            O2Log.record("renovación con token · el mismo token no sirve: \(error.localizedDescription)")
        }
        guard let client = O2OAuth.client(host: state.host), !tokens.refreshToken.isEmpty, !invalidated else {
            O2Log.record("renovación con token · no hay con qué refrescarlo")
            return .refused
        }
        do {
            let fresh = try await O2OAuth.refresh(tokens, client: client, session: session)
            // Written before anything else: if the refresh token rotated, the old one is spent, and losing the new
            // one to a failure below would sign the account out for good.
            state.tokens = fresh
            state.renewed = true
            o2Persist(state)
            let login = try await O2OAuth.login(host: state.host, tokens: fresh, session: session)
            state.adopt(login)
            o2Persist(state)
            O2Log.record("renovación con token · token refrescado y sesión nueva")
            return .renewed
        } catch let unavailable as O2OAuth.Unavailable {
            O2Log.record("renovación con token · sin respuesta útil, se reintentará: \(unavailable.detail)")
            return .unavailable(unavailable.detail)
        } catch let error as URLError {
            O2Log.record("renovación con token · sin red, se reintentará: \(error.code.rawValue)")
            return .unavailable("URLError \(error.code.rawValue)")
        } catch {
            O2Log.record("renovación con token · no se pudo: \(error.localizedDescription)")
            return .refused
        }
    }

    /// One SAPI call. `body` is sent as JSON when present, which is what the web client does for everything but login.
    @discardableResult
    func o2Call(_ path: String, action: String, query: [URLQueryItem] = [], body: [String: Any]? = nil,
                method: String? = nil) async throws -> [String: Any] {
        try await o2Retrying(path, action) { state in
            try await O2API.call(path, action: action, query: query, body: body, method: method,
                                 state: state, session: session)
        }
    }

    /// Writes a renewed session back to the Keychain. Without this the next launch would start from a key the
    /// server had already replaced, and the account would look expired before doing anything.
    func o2Persist(_ state: O2Session) {
        guard state.renewed, !invalidated else { return }
        do {
            guard var credential = try credentials.read(account.credentialKey) else { return }
            let sso = O2API.restoreSSO(credential.secret)
            credential.secret = O2API.store(validationKey: state.validationKey, cookies: state.cookies,
                                            userAgent: state.userAgent, sso: sso, tokens: state.tokens)
            try credentials.save(credential, key: account.credentialKey)
            state.renewed = false
        } catch {
            credentialSaveDidFail?(L("No se pudo guardar la sesión renovada de O2 Cloud: \(error.localizedDescription)"))
        }
    }

    func o2Root() async throws -> String {
        let state = try o2Session()
        if let cached = state.rootFolder { return cached }
        // Asking for one folder and taking it is a guess about the order the server answers in. An account with
        // several top-level folders would have had whichever came first treated as the root of everything.
        let answer = try await o2Call("media/folder", action: "get", query: [URLQueryItem(name: "limit", value: "20")])
        let folders = answer["folders"] as? [[String: Any]] ?? []
        let top = folders.first { O2API.identifier($0["parentid"]) == nil } ?? folders.first
        guard let id = O2API.identifier(top?["id"]) else {
            throw CloudError.message(L("O2 Cloud no devolvió la carpeta raíz de la cuenta."))
        }
        state.rootFolder = id
        return id
    }

    // MARK: - Browsing

    func o2List(parent: String) async throws -> [CloudFile] {
        let folder = try await o2Folder(parent)
        var files: [CloudFile] = []

        // Folders and files come from different endpoints, each paged on its own.
        //
        // Asking for another page while the last one brought something new is what a capped page size needs: some
        // deployments answer fewer items than the limit asked for, and stopping at the first short page cut a large
        // folder off without a word. Counting what is actually new also ends the walk on a server that ignores the
        // offset and keeps handing back the same page.
        var seen: Set<String> = []
        var offset = 0
        while true {
            let page = try await o2Call("media/folder", action: "list", query: [
                URLQueryItem(name: "parentid", value: folder),
                URLQueryItem(name: "limit", value: String(O2API.pageSize))] + O2API.skip(offset), method: "GET")
            let batch = (page["folders"] as? [[String: Any]] ?? []).compactMap(Self.o2FolderFile)
            let fresh = batch.filter { seen.insert($0.id).inserted }
            files.append(contentsOf: fresh)
            guard !fresh.isEmpty, page["more"] as? Bool != false else { break }
            offset += batch.count
            try Task.checkCancellation()
        }

        offset = 0
        while true {
            let page = try await o2Call("media", action: "get", query: [
                URLQueryItem(name: "folderid", value: folder),
                URLQueryItem(name: "limit", value: String(O2API.pageSize))] + O2API.skip(offset),
                body: ["data": ["fields": O2API.mediaFields]])
            let batch = (page["media"] as? [[String: Any]] ?? []).compactMap(Self.o2MediaFile)
            let fresh = batch.filter { seen.insert($0.id).inserted }
            files.append(contentsOf: fresh)
            guard !fresh.isEmpty, page["more"] as? Bool != false else { break }
            offset += batch.count
            try Task.checkCancellation()
        }
        return Self.sorted(files)
    }
    nonisolated static func o2FolderFile(_ values: [String: Any]) -> CloudFile? {
        guard let id = O2API.identifier(values["id"]), let name = values["name"] as? String else { return nil }
        return CloudFile(id: o2FolderID(id), name: name, mime: "application/vnd.google-apps.folder", size: nil,
                         modified: O2API.date(values["modificationdate"]), webURL: nil, isFolder: true)
    }
    nonisolated static func o2MediaFile(_ values: [String: Any]) -> CloudFile? {
        guard let id = O2API.identifier(values["id"]), let name = values["name"] as? String else { return nil }
        let size = O2API.number(values["size"])
        return CloudFile(id: o2MediaID(id, kind: O2MediaKind.of(values, name: name)), name: name,
                         mime: values["contenttype"] as? String ?? mime(forName: name),
                         size: size, modified: O2API.date(values["modificationdate"]),
                         webURL: (values["viewurl"] as? String).flatMap(URL.init(string:)), isFolder: false)
    }

    /// Walks up from a folder to the root. Funambol gives a folder its parent, so this is one request per level.
    func o2Trail(id: String) async throws -> [CloudFile] {
        let root = try await o2Root()
        var current = try await o2Folder(id)
        var trail: [CloudFile] = []
        while current != root, trail.count < 64 {
            let answer = try await o2Call("media/folder", action: "get",
                                          query: [URLQueryItem(name: "id", value: current)], method: "GET")
            guard let values = (answer["folders"] as? [[String: Any]])?.first ?? answer["folder"] as? [String: Any],
                  let file = Self.o2FolderFile(values) else { break }
            trail.append(file)
            guard let parent = O2API.identifier(values["parentid"]), parent != current else { break }
            current = parent
        }
        return trail.reversed()
    }

    func o2Quota() async throws -> StorageQuota {
        let answer = try await o2Call("media", action: "get-storage-space",
                                      query: [URLQueryItem(name: "softdeleted", value: "true")], method: "GET")
        let used = O2API.number(answer["used"]) ?? 0
        let unlimited = answer["nolimit"] as? Bool ?? (answer["nolimit"] as? String == "true")
        let quota = O2API.number(answer["quota"])
        return StorageQuota(used: used, total: unlimited ? nil : quota)
    }

    // MARK: - Changing things

    func o2CreateFolder(name: String, parent: String) async throws -> String {
        let answer = try await o2Call("media/folder", action: "save",
                                      body: ["data": ["magic": false, "offline": false, "name": name,
                                                      "parentid": try await o2Folder(parent)]])
        guard let id = O2API.identifier(answer["id"]) ?? O2API.identifier((answer["folder"] as? [String: Any])?["id"]) else {
            throw CloudError.message(L("O2 Cloud no devolvió la carpeta creada."))
        }
        return Self.o2FolderID(id)
    }
    func o2Rename(file: CloudFile, name: String) async throws {
        if file.isFolder {
            let id = try await o2Folder(file.id)
            try await o2Call("media/folder", action: "save", body: ["data": ["id": id, "name": name]])
        } else {
            let media = try o2Media(file)
            try await o2Call("upload/" + media.kind.rawValue, action: "save-metadata",
                             body: ["data": ["id": media.value, "name": name]])
        }
    }
    func o2Move(file: CloudFile, to destination: String) async throws {
        let target = try await o2Folder(destination)
        if file.isFolder {
            let id = try await o2Folder(file.id)
            // The name goes along because this endpoint saves the folder rather than patching one field.
            try await o2Call("media/folder", action: "save",
                             body: ["data": ["id": id, "parentid": target, "name": file.name]])
        } else {
            let media = try o2Media(file)
            try await o2Call("upload/" + media.kind.rawValue, action: "save-metadata",
                             body: ["data": ["id": media.value, "folderid": target]])
        }
    }
    /// Deleting is a soft delete, so the item lands in O2's own bin and can be restored from its web interface.
    func o2Trash(file: CloudFile) async throws {
        if file.isFolder {
            let id = try await o2Folder(file.id)
            try await o2Call("media/folder", action: "softdelete", body: ["data": ["folders": [id]]])
        } else {
            let media = try o2Media(file)
            try await o2Call("media/" + media.kind.rawValue, action: "delete",
                             query: [URLQueryItem(name: "softdelete", value: "true")],
                             body: ["data": [media.kind.rawValue + "s": [media.value]]])
        }
    }
    /// The same delete without the soft-delete flag removes a file for good. Folders only have the soft variant
    /// among the calls seen in use, so a folder is refused rather than guessed at.
    func o2DeletePermanently(file: CloudFile) async throws {
        guard !file.isFolder else {
            throw CloudError.message(L("O2 Cloud solo elimina archivos de forma definitiva desde otras aplicaciones. Envía la carpeta a la papelera y vacíala desde su web."))
        }
        let media = try o2Media(file)
        try await o2Call("media/" + media.kind.rawValue, action: "delete",
                         body: ["data": [media.kind.rawValue + "s": [media.value]]])
    }
    /// O2 shares folders through a link of its own. Single files go through its web interface, which builds a
    /// shared set first, so iCloudy says so instead of guessing at a two-step flow it cannot verify.
    func o2PublicLink(for file: CloudFile) async throws -> URL {
        guard file.isFolder else {
            throw CloudError.message(L("O2 Cloud crea enlaces de carpetas. Para un archivo suelto, compártelo desde su web."))
        }
        let answer = try await o2Call("link/folder", action: "save",
                                      body: ["data": ["folderid": try await o2Folder(file.id)]])
        // The field has changed name between versions of the platform, so every plausible one is accepted.
        for key in ["url", "link", "shorturl", "shortUrl", "publicurl"] {
            if let text = answer[key] as? String, let url = URL(string: text) { return url }
        }
        if let token = (answer["key"] as? String) ?? (answer["token"] as? String) ?? O2API.identifier(answer["id"]),
           let url = URL(string: "https://\(o2Host)/link/\(token)") {
            return url
        }
        throw CloudError.message(L("O2 Cloud no devolvió el enlace de la carpeta."))
    }

    // MARK: - Contents

    func o2Download(file: CloudFile, to destination: URL, maxBytes: Int64? = nil, progress: @escaping (Int64, Int64) -> Void) async throws {
        let media = try o2Media(file)
        try await o2Retrying("media", "get") { state in
            let answer = try await O2API.call("media", action: "get", query: [],
                                              body: ["data": ["ids": [media.value], "fields": ["url", "name", "size"]]],
                                              method: nil, state: state, session: session)
            // Its own clients are served over TLS, so an address that arrives without it is upgraded rather than
            // attempted in the clear, which macOS would refuse anyway.
            guard let entry = (answer["media"] as? [[String: Any]])?.first,
                  let address = entry["url"] as? String, let url = CloudSession.secureURL(address) else {
                throw CloudError.message(L("O2 Cloud no devolvió la dirección de descarga."))
            }
            var request = URLRequest(url: url)
            O2API.uncached(&request)
            // The address O2 hands out may well be a different fleet of servers. The session belongs to O2's own
            // host and nowhere else: sending it wherever the answer points would hand the account's cookies to
            // whoever that turns out to be.
            if let answering = url.host, O2WebSession.domain(o2Host, covers: answering) {
                state.apply(to: &request)
            }
            let sent = state.validationKey
            // A transfer of any size deserves a moving bar; this one reported nothing until the last byte.
            let reporter = DownloadProgress(maxBytes: maxBytes) { bytes, total in Task { @MainActor in progress(bytes, total) } }
            let (temporary, response) = try await session.download(for: request, delegate: reporter)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try O2API.interpret(response, data: Data(), state: state, path: "descarga", action: media.kind.rawValue, sentKey: sent)
            try DownloadBudget.check(Int64(try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0), maximum: maxBytes)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            let written = Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            progress(written, max(written, file.size ?? written))
        }
    }

    /// One multipart request, which is all the platform offers third parties: there is no resumable upload, so a
    /// restart begins again. The envelope is built on disk so a large file never sits in memory.
    func o2Upload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                  save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let folder = try await o2Folder(parent)
        let total = cursor.total
        cursor.offset = 0; cursor.url = nil; try save(cursor)

        let boundary = "iCloudy-" + UUID().uuidString
        let metadata: [String: Any] = ["data": ["name": name, "size": total, "folderid": folder,
                                                "contenttype": Self.mime(forName: name),
                                                "modificationdate": O2API.stamp(cursor.modified ?? Date())]]
        // Built once, outside the retry: a rotated key costs another request, not another copy of the whole file.
        let envelope = try await Self.o2Envelope(local: local, name: name, boundary: boundary, metadata: metadata)
        defer { try? FileManager.default.removeItem(at: envelope) }

        let answer = try await o2Retrying("upload", "save") { state in
            var request = URLRequest(url: O2API.url(host: o2Host, path: "upload", action: "save",
                                                    validationKey: state.validationKey,
                                                    query: [URLQueryItem(name: "acceptasynchronous", value: "true")]))
            request.httpMethod = "POST"
            O2API.uncached(&request)
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            state.apply(to: &request)
            let sent = state.validationKey
            let reporter = O2UploadReporter(total: total, progress: progress)
            let (data, response) = try await session.upload(for: request, fromFile: envelope, delegate: reporter)
            try O2API.interpret(response, data: data, state: state, path: "upload", action: "save", sentKey: sent)
            return try O2API.result(data, state: state, path: "upload", action: "save", sentKey: sent)
        }

        cursor.offset = total; cursor.complete = true; try save(cursor); progress(total, total)
        // Replacing means uploading beside the old copy and then binning it: the platform has no overwrite.
        if let replacing, let previous = Self.o2Split(replacing), previous.kind != nil {
            let old = CloudFile(id: replacing, name: name, mime: "", size: nil, modified: nil, webURL: nil, isFolder: false)
            do { try await o2Trash(file: old) }
            catch {
                // The new copy is there and the old one is not going anywhere. Swallowing this left two files with
                // the same name and a transfer that claimed to have replaced one of them.
                throw CloudError.message(L("Se subió «\(name)», pero la copia anterior no se pudo enviar a la papelera: \(error.localizedDescription) Bórrala desde la web de O2."))
            }
        }
        let id = O2API.identifier(answer["id"]) ?? O2API.identifier((answer["media"] as? [[String: Any]])?.first?["id"])
        // The platform reports no checksum, so there is nothing to compare the upload against.
        return UploadReceipt(remoteID: id.map { Self.o2MediaID($0, kind: O2MediaKind.of([:], name: name)) },
                             verification: .unavailable)
    }
    /// Writes the multipart body to a temporary file, copying the source in blocks.
    nonisolated static func o2Envelope(local: URL, name: String, boundary: String, metadata: [String: Any]) async throws -> URL {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("o2-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw CloudError.message(L("No se pudo preparar la subida."))
        }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        let json = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        var header = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"data\"\r\nContent-Type: application/json\r\n\r\n".utf8)
        header.append(json)
        // A quotation mark in the name would end the header early, so it is the one character replaced.
        let safe = name.replacingOccurrences(of: "\"", with: "'")
        header.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safe)\"\r\nContent-Type: \(mime(forName: name))\r\n\r\n".utf8))
        try output.write(contentsOf: header)

        let input = try FileHandle(forReadingFrom: local)
        defer { try? input.close() }
        while true {
            try Task.checkCancellation()
            let chunk = try await blockingIO { try input.read(upToCount: 4 * 1024 * 1024) ?? Data() }
            if chunk.isEmpty { break }
            try await blockingIO { try output.write(contentsOf: chunk) }
        }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        return target
    }
}

/// Reports how much of the upload has left this Mac. Funambol offers no resumable protocol, so this is the only
/// progress there is.
final class O2UploadReporter: RedirectGuard, @unchecked Sendable {
    private let total: Int64
    private let progress: (Int64, Int64) -> Void
    private let throttle = TaskThrottle(TransferThrottle.active?.upload)
    init(total: Int64, progress: @escaping (Int64, Int64) -> Void) { self.total = total; self.progress = progress }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        throttle?.pass(bytesSent, of: task)
        let sent = min(totalBytesSent, total)
        let report = progress
        Task { @MainActor in report(sent, max(self.total, sent)) }
    }
}

extension O2Provider {
    func list(parent: String, onPage: (([CloudFile]) -> Void)? = nil) async throws -> [CloudFile] {
        return try await o2List(parent: parent)
    }

    func createFolder(name: String, parent: String) async throws -> String {
        return try await o2CreateFolder(name: name, parent: parent)
    }

    func contentRequest(for file: CloudFile, exportMime: String?) async throws -> URLRequest {
        // None of them fetches with a plain request; `download` branches before reaching here.
                    throw CloudError.message(L("Este proveedor no usa peticiones HTTP."))
    }

    func rename(file: CloudFile, name: String) async throws {
        try await o2Rename(file: file, name: name)
    }

    func move(file: CloudFile, to destination: String) async throws {
        try await o2Move(file: file, to: destination); return
    }

    func copy(file: CloudFile, to destination: String, accepted: ((URL) throws -> Void)? = nil) async throws {
        throw CloudError.message(L("O2 Cloud no copia archivos en el servidor. Descárgalo y vuelve a subirlo."))
    }

    func trash(file: CloudFile) async throws {
        try await o2Trash(file: file); return
    }
    func deletePermanently(file: CloudFile) async throws { try await o2DeletePermanently(file: file) }

    func publicLink(for file: CloudFile) async throws -> URL {
        return try await o2PublicLink(for: file)
    }

    func searchPage(term: String, cursor: String? = nil, filters: SearchFilters = SearchFilters(), referenceDate: Date = Date()) async throws -> SearchPage {
        // No search of its own: the tree is walked and names are matched here.
        try await walkSearch(term: term, cursor: cursor)
    }

    func folderTrail(id: String) async throws -> [CloudFile] {
        return try await o2Trail(id: id)
    }

    func storageQuota() async throws -> StorageQuota {
        return try await o2Quota()
    }
    func uploadFile(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint, save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        return try await o2Upload(local: local, parent: parent, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
    }
    func download(file: CloudFile, to destination: URL, exportMime: String?, maxBytes: Int64?, progress: @escaping (Int64, Int64) -> Void) async throws {
        try await o2Download(file: file, to: destination, maxBytes: maxBytes, progress: progress)
    }
}
