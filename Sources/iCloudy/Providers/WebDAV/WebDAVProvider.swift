import Foundation

/// Plain WebDAV, which also covers Nextcloud, ownCloud and most home NAS boxes. Items are addressed by their path
/// under the configured base URL, and "root" is that base. There is no OAuth and no recycle bin here; search is the
/// server's own where it has one (`WebDAVProvider+Search.swift`) and a walk of the tree otherwise.
@MainActor
final class WebDAVProvider: CloudSession, CloudProvider {
    /// Whether the server announced DASL searching in its OPTIONS (nil until asked), and whether a SEARCH it was sent
    /// was refused, after which this session walks the tree instead.
    var advertisesDASL: Bool?
    var serverSearchRefused = false
    /// Where Nextcloud's chunked upload starts, and the size of its chunks. Tests make both small.
    var chunkedThreshold = WebDAVProvider.chunkedUploadThreshold
    var chunkOverride: Int64?
    /// The server's Digest challenge, once it has sent one, and how many requests have answered it (`nc`).
    var digestChallenge: HTTPDigest.Challenge?
    var digestCount: UInt32 = 0
    override func authorization(method: String, url: URL) async throws -> String { try await webdavAuthorization(method: method, url: url) }
    override func answer(_ refusal: HTTPURLResponse, method: String, url: URL) async throws -> String? {
        try await webdavAnswer(refusal, method: method, url: url)
    }
}

extension WebDAVProvider {
    func webdavBase() throws -> URLComponents {
        guard let server = account.serverURL, let components = URLComponents(string: server), components.host != nil else {
            throw CloudError.message(L("Esta cuenta WebDAV no tiene una dirección de servidor válida. Vuelve a conectarla."))
        }
        return components
    }
    nonisolated static func webdavNormalize(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }
    func webdavURL(_ id: String) throws -> URL {
        var components = try webdavBase()
        let base = components.percentEncodedPath.hasSuffix("/") ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        let relative = id == "root" ? "/" : Self.webdavNormalize(id)
        let encoded = relative.split(separator: "/").map { Self.segment(String($0)) }.joined(separator: "/")
        components.percentEncodedPath = encoded.isEmpty ? (base.isEmpty ? "/" : base) : base + "/" + encoded
        guard let url = components.url else { throw CloudError.message(L("No se pudo construir la dirección del elemento en el servidor.")) }
        return url
    }
    /// Path prefix the server adds to every href, stripped so ids stay relative to the account's base.
    private func webdavBasePath() throws -> String {
        let path = try webdavBase().path
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed
    }

    func webdavRequest(_ url: URL, method: String, depth: String? = nil, body: String? = nil) async throws -> (Data, URLResponse) {
        var request = try await request(url, method: method)
        if let depth { request.setValue(depth, forHTTPHeaderField: "Depth") }
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        // A Nextcloud in maintenance answers 503 with a Retry-After, and a busy one 429. The shared policy repeats
        // only what is safe to repeat: the RFC 4918 reads are idempotent although CloudSession does not know them.
        return try await sendRetrying(&request, repeatable: Self.webdavReads.contains(method.uppercased()),
                                      onlyRefusals: Self.webdavRefusable.contains(method.uppercased()))
    }
    /// WebDAV methods that change nothing, or do the same thing twice as once.
    nonisolated static let webdavReads: Set<String> = ["PROPFIND", "PROPPATCH", "REPORT", "SEARCH", "OPTIONS"]
    /// Methods repeated only after a 429 or a 503, which say the server did not take the request. Should one have
    /// landed anyway, its repeat is refused (405 for an existing collection, 412 under `Overwrite: F`, 404 for a
    /// source already moved) instead of being applied twice; after any other failure they are not repeated.
    nonisolated static let webdavRefusable: Set<String> = ["MKCOL", "MOVE", "COPY"]

    private static let propfindBody = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:"><d:prop>
    <d:displayname/><d:getcontentlength/><d:getlastmodified/><d:getcontenttype/><d:resourcetype/>
    <d:quota-available-bytes/><d:quota-used-bytes/>
    </d:prop></d:propfind>
    """

    func webdavPropfind(_ id: String, depth: String) async throws -> [WebDAVEntry] {
        let (data, response) = try await webdavRequest(try webdavURL(id), method: "PROPFIND", depth: depth, body: Self.propfindBody)
        guard let http = response as? HTTPURLResponse else { throw CloudError.message(L("Respuesta HTTP no válida.")) }
        guard http.statusCode == 207 || (200..<300).contains(http.statusCode) else { try HTTP.validate(response, data: data); return [] }
        let entries = WebDAVEntry.parse(data, basePath: try webdavBasePath())
        // A proxy or a misread address answers a PROPFIND with the site's own web page, and a 200. Reading that as an
        // empty folder left the account showing nothing, for ever, with no error to explain it.
        guard http.statusCode == 207 || !entries.isEmpty else {
            throw CloudError.message(L("El servidor respondió algo que no es un listado de WebDAV. Comprueba la dirección de la cuenta y vuelve a conectarla."))
        }
        return entries
    }

    func webdavList(parent: String, onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        let requested = Self.webdavNormalize(parent == "root" ? "/" : parent)
        let files = try await webdavPropfind(parent, depth: "1")
            .filter { $0.path != requested }        // the first entry is the folder itself
            .map(\.file)
        return Self.sorted(files)
    }

    func webdavCreateFolder(name: String, parent: String) async throws -> String {
        let parentPath = Self.webdavNormalize(parent == "root" ? "/" : parent)
        let path = (parentPath == "/" ? "" : parentPath) + "/" + name
        let (data, response) = try await webdavRequest(try webdavURL(path), method: "MKCOL")
        try HTTP.validate(response, data: data)
        return path
    }

    /// MOVE and COPY carry the target in a header, as an absolute URL on the same server.
    private func webdavRelocate(_ file: CloudFile, to path: String, method: String) async throws {
        var request = try await request(try webdavURL(file.id), method: method)
        request.setValue(try webdavURL(path).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite") // never clobber something already there
        var mutable = request
        let (data, response) = try await sendRetrying(&mutable, onlyRefusals: Self.webdavRefusable.contains(method))
        try HTTP.validate(response, data: data)
    }
    /// What the item is called on the server: the last segment of its path. `file.name` is the `displayname`, which
    /// some servers report with different capitalisation or a title of their own, and building a destination from it
    /// renamed the item as a side effect of moving it.
    nonisolated static func webdavName(_ id: String) -> String {
        webdavNormalize(id).split(separator: "/").last.map(String.init) ?? id
    }
    func webdavRename(file: CloudFile, name: String) async throws {
        let parent = CloudSession.dropboxParent(Self.webdavNormalize(file.id))
        try await webdavRelocate(file, to: (parent == "" ? "" : parent) + "/" + name, method: "MOVE")
    }
    func webdavMove(file: CloudFile, to destination: String) async throws {
        let parent = Self.webdavNormalize(destination == "root" ? "/" : destination)
        try await webdavRelocate(file, to: (parent == "/" ? "" : parent) + "/" + Self.webdavName(file.id), method: "MOVE")
    }
    func webdavCopy(file: CloudFile, to destination: String) async throws {
        let parent = Self.webdavNormalize(destination == "root" ? "/" : destination)
        try await webdavRelocate(file, to: (parent == "/" ? "" : parent) + "/" + Self.webdavName(file.id), method: "COPY")
    }
    /// WebDAV has no trash of its own: DELETE is final. The confirmation dialog says so for these accounts.
    func webdavDelete(file: CloudFile) async throws {
        let (data, response) = try await webdavRequest(try webdavURL(file.id), method: "DELETE")
        try HTTP.validate(response, data: data)
    }
    func webdavQuota() async throws -> StorageQuota {
        guard let root = try await webdavPropfind("root", depth: "0").first, let used = root.quotaUsed else {
            throw CloudError.message(L("El proveedor no ha informado del espacio utilizado."))
        }
        // The standard reports what is left, not the capacity; the total is the sum of both.
        return StorageQuota(used: used, total: root.quotaAvailable.map { used + $0 })
    }
    /// Breadcrumbs come straight from the path; every ancestor is a collection on the same server.
    func webdavTrail(id: String) -> [CloudFile] {
        // The root has no crumbs of its own; reading the alias as a path invented a folder called "root".
        guard id != "root" else { return [] }
        let parts = Self.webdavNormalize(id).split(separator: "/").map(String.init)
        return parts.indices.map { index in
            let path = "/" + parts[0...index].joined(separator: "/")
            return CloudFile(id: path, name: parts[index], mime: "application/vnd.google-apps.folder", size: nil, modified: nil, webURL: nil, isFolder: true)
        }
    }

    /// Nextcloud and ownCloud share files through their own OCS API, which lives beside the WebDAV path rather than
    /// inside it: everything before `/remote.php` is the installation's root, so subdirectory installs work too.
    func nextcloudSharesURL() throws -> URL {
        var components = try webdavBase()
        let path = components.path
        if let marker = path.range(of: "/remote.php") { components.path = String(path[path.startIndex..<marker.lowerBound]) }
        components.path += "/ocs/v2.php/apps/files_sharing/api/v1/shares"
        components.queryItems = [URLQueryItem(name: "format", value: "json")]
        guard let url = components.url else { throw CloudError.message(L("No se pudo construir la dirección de compartición.")) }
        return url
    }

    /// The public link this item already has, if any. Nextcloud happily makes a second one every time it is asked,
    /// and each has to be revoked separately, so asking twice for the same file left a trail of live links.
    private func nextcloudExistingLink(for file: CloudFile) async throws -> URL? {
        guard var components = URLComponents(url: try nextcloudSharesURL(), resolvingAgainstBaseURL: false) else { return nil }
        let existing = components.queryItems ?? []
        components.queryItems = existing + [URLQueryItem(name: "path", value: Self.webdavNormalize(file.id))]
        guard let url = components.url else { return nil }
        var request = try await request(url, method: "GET")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        let (data, response) = try await send(&request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let body = try? HTTP.json(data), let ocs = body["ocs"] as? [String: Any],
              let shares = ocs["data"] as? [[String: Any]] else { return nil }
        // Share type 3 is the public link; the rest are shares with a person or a group.
        return shares.first { ($0["share_type"] as? NSNumber)?.intValue == 3 }
            .flatMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
    }

    func nextcloudPublicLink(for file: CloudFile) async throws -> URL {
        if let existing = try? await nextcloudExistingLink(for: file) { return existing }
        var request = try await request(try nextcloudSharesURL(), method: "POST")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // shareType 3 is a public link; permission 1 is read only.
        request.httpBody = HTTP.form(["path": Self.webdavNormalize(file.id), "shareType": "3", "permissions": "1"])
        var mutable = request
        let (data, response) = try await send(&mutable)
        // OCS puts its own refusals in the body, and only sometimes in the status. Reading the body first keeps the
        // server's explanation, such as a policy that demands a password, instead of a bare HTTP code.
        if let body = try? HTTP.json(data), let ocs = body["ocs"] as? [String: Any] {
            if let payload = ocs["data"] as? [String: Any], let link = (payload["url"] as? String).flatMap(URL.init(string:)) { return link }
            if let message = (ocs["meta"] as? [String: Any])?["message"] as? String, !message.isEmpty {
                throw CloudError.message(L("El servidor rechazó crear el enlace: \(message)"))
            }
        }
        try HTTP.validate(response, data: data)
        throw CloudError.message(L("El servidor no devolvió el enlace. Comprueba que compartir está habilitado."))
    }

    /// Plain WebDAV has no resumable protocol: a PUT either lands whole or is repeated. The file is streamed from
    /// disk. Nextcloud's chunked upload, which does resume, takes the large files (`WebDAVProvider+Chunking.swift`).
    func webdavUpload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                      save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let parentPath = Self.webdavNormalize(parent == "root" ? "/" : parent)
        let path = replacing ?? ((parentPath == "/" ? "" : parentPath) + "/" + name)
        if usesChunkedUpload(cursor) {
            return try await nextcloudChunkedUpload(local: local, path: path, replacing: replacing, cursor: &cursor, save: save, progress: progress)
        }
        let url = try webdavURL(path)
        var request = try await request(url, method: "PUT")
        request.timeoutInterval = 3600
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if replacing == nil { request.setValue("*", forHTTPHeaderField: "If-None-Match") } // do not overwrite by accident
        let total = cursor.total
        let delegate = UploadProgress { sent in Task { @MainActor in progress(min(sent, total), total) } }
        cursor.offset = 0; try save(cursor)
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var (data, response) = try await session.upload(for: request, fromFile: local, delegate: delegate)
            // The PUT streams from the file and so bypasses `send`, whose 401 policy is applied here: a Digest nonce
            // that went stale is answered, and a Basic password the server stopped accepting expires the session.
            if let http = response as? HTTPURLResponse, http.statusCode == 401 {
                var header = try await answer(http, method: "PUT", url: url)
                if header == nil { header = try await renewedAuthorization(after: http) }
                if let renewed = header {
                    request.setValue(renewed, forHTTPHeaderField: "Authorization")
                    (data, response) = try await session.upload(for: request, fromFile: local, delegate: delegate)
                    if (response as? HTTPURLResponse)?.statusCode == 401 { expireSession(); throw CloudError.sessionExpired(nil) }
                }
            }
            // The body is read again from the file, so a busy server or one in maintenance is simply asked again.
            // Creating a new file (If-None-Match) is repeated only after a refusal: after a 5xx it may have landed,
            // and its repeat would then fail with a 412 that blames the person for a file the upload itself made.
            if attempt < 3, let delay = Self.retryDelay(response, method: "PUT", attempt: attempt, onlyRefusals: replacing == nil) {
                attempt += 1
                Diagnostics.retrying(account, method: "PUT", url: url, status: (response as? HTTPURLResponse)?.statusCode, attempt: attempt, delay: delay)
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            try HTTP.validate(response, data: data)
            break
        }
        cursor.offset = total; cursor.complete = true; try save(cursor); progress(total, total)
        // Plain WebDAV reports no checksum, so the upload cannot be verified beyond the server accepting it.
        return UploadReceipt(remoteID: path, verification: .unavailable)
    }
}

/// One `<d:response>` of a PROPFIND multistatus document.
struct WebDAVEntry {
    let path: String
    let file: CloudFile
    let quotaUsed: Int64?
    let quotaAvailable: Int64?

    static func parse(_ data: Data, basePath: String) -> [WebDAVEntry] {
        let parser = XMLParser(data: data)
        let delegate = WebDAVParserDelegate(basePath: basePath)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse() else { return [] }
        return delegate.entries
    }
}

/// Minimal multistatus reader: it only looks at the handful of properties iCloudy asks for. Servers answer with one
/// `propstat` block per status, so the properties of a 404 block are dropped without discarding the whole item.
final class WebDAVParserDelegate: NSObject, XMLParserDelegate {
    private(set) var entries: [WebDAVEntry] = []
    private let basePath: String
    private var text = ""
    private var href = ""
    /// Properties accepted so far for the current response, and the ones of the propstat block being read.
    private var properties: [String: String] = [:]
    private var pending: [String: String] = [:]
    private var isCollection = false
    private var pendingCollection = false
    private var propstatStatus = ""

    init(basePath: String) { self.basePath = basePath }

    private static let known: Set<String> = ["displayname", "getcontentlength", "getlastmodified", "getcontenttype", "quota-used-bytes", "quota-available-bytes"]
    private static let rfc1123: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        switch element {
        case "response": href = ""; properties = [:]; isCollection = false; propstatStatus = ""
        case "propstat": pending = [:]; pendingCollection = false; propstatStatus = ""
        case "collection": pendingCollection = true
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch element {
        case "href": href = value
        case "status": propstatStatus = value
        case "propstat":
            // "HTTP/1.1 200 OK" and friends; anything else means those properties are not available.
            let accepted = propstatStatus.isEmpty || propstatStatus.contains(" 2")
            if accepted {
                properties.merge(pending) { _, new in new }
                isCollection = isCollection || pendingCollection
            }
        case "response": finishResponse()
        default:
            if Self.known.contains(element), !value.isEmpty { pending[element] = value }
        }
        text = ""
    }
    /// `path` without the leading `base`, compared case-insensitively and only at a segment boundary: base `/dav`
    /// is the prefix of `/dav/x` but not of `/davfiles/x`. Nil when it is not a prefix. The comparison walks both
    /// strings character by character, so a case mapping that changes the length (`ß` to `SS`) cannot cut the
    /// original in the wrong place.
    static func strip(_ base: String, from path: String) -> String? {
        guard !base.isEmpty else { return nil }
        var index = path.startIndex
        for character in base {
            guard index < path.endIndex, path[index].lowercased() == character.lowercased() else { return nil }
            index = path.index(after: index)
        }
        guard index == path.endIndex || path[index] == "/" else { return nil }
        return String(path[index...])
    }
    private func finishResponse() {
        guard !href.isEmpty else { return }
        // An href may be absolute or path-only, and is always percent-encoded.
        let rawPath = URLComponents(string: href)?.path ?? href.removingPercentEncoding ?? href
        var path = rawPath
        // Some servers, and most reverse proxies, echo the base with different capitalisation. Leaving it in made
        // every id carry the prefix twice once it was turned back into a URL.
        if let relative = Self.strip(basePath, from: path) { path = relative }
        path = WebDAVProvider.webdavNormalize(path.isEmpty ? "/" : path)
        let name = properties["displayname"] ?? path.split(separator: "/").last.map(String.init) ?? "/"
        let file = CloudFile(id: path, name: name,
                             mime: isCollection ? "application/vnd.google-apps.folder" : (properties["getcontenttype"] ?? CloudSession.mime(forName: name)),
                             size: isCollection ? nil : properties["getcontentlength"].flatMap(Int64.init),
                             modified: properties["getlastmodified"].flatMap(Self.rfc1123.date(from:)),
                             webURL: nil, isFolder: isCollection)
        entries.append(WebDAVEntry(path: path, file: file,
                                   quotaUsed: properties["quota-used-bytes"].flatMap(Int64.init),
                                   quotaAvailable: properties["quota-available-bytes"].flatMap(Int64.init).flatMap { $0 >= 0 ? $0 : nil }))
    }
}

/// Reports how many bytes of a streamed upload have left the Mac.
final class UploadProgress: RedirectGuard, @unchecked Sendable {
    private let report: (Int64) -> Void
    private let throttle = TaskThrottle(TransferThrottle.active?.upload)
    init(report: @escaping (Int64) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        report(totalBytesSent)
        throttle?.pass(bytesSent, of: task)
    }
}

extension WebDAVProvider {
    func list(parent: String, onPage: (([CloudFile]) -> Void)? = nil) async throws -> [CloudFile] {
        if parent == Collection.trash.rootID || Self.isTrashed(parent) {
            guard hasNextcloudTrash else { throw CloudError.message(L("WebDAV no tiene papelera: borrar es definitivo.")) }
            return try await nextcloudTrashList(parent: parent)
        }
        return try await webdavList(parent: parent, onPage: onPage)
    }

    func restore(file: CloudFile) async throws {
        guard hasNextcloudTrash else { throw CloudError.message(L("WebDAV no tiene papelera: borrar es definitivo.")) }
        try await nextcloudRestore(file)
    }

    func deletePermanently(file: CloudFile) async throws {
        guard hasNextcloudTrash else { try await webdavDelete(file: file); return }
        try await nextcloudDeletePermanently(file)
    }

    func emptyTrash() async throws {
        guard hasNextcloudTrash else { throw CloudError.message(L("WebDAV no tiene papelera: borrar es definitivo.")) }
        try await nextcloudEmptyTrash()
    }

    func createFolder(name: String, parent: String) async throws -> String {
        return try await webdavCreateFolder(name: name, parent: parent)
    }

    func contentRequest(for file: CloudFile, exportMime: String?) async throws -> URLRequest {
        return try await request(webdavURL(file.id))
    }

    func rename(file: CloudFile, name: String) async throws {
        try await webdavRename(file: file, name: name)
    }

    func move(file: CloudFile, to destination: String) async throws {
        try await webdavMove(file: file, to: destination); return
    }

    func copy(file: CloudFile, to destination: String, accepted: ((URL) throws -> Void)? = nil) async throws {
        try await webdavCopy(file: file, to: destination); return
    }

    func trash(file: CloudFile) async throws {
        try await webdavDelete(file: file); return
    }

    func publicLink(for file: CloudFile) async throws -> URL {
        guard account.flavor == "nextcloud" else {
                        throw CloudError.message(L("Este servidor WebDAV no admite enlaces públicos desde iCloudy. Créalos en su interfaz web."))
                    }
                    return try await nextcloudPublicLink(for: file)
    }

    func searchPage(term: String, cursor: String? = nil, filters: SearchFilters = SearchFilters(), referenceDate: Date = Date()) async throws -> SearchPage {
        try await webdavSearch(term: term, cursor: cursor)
    }

    func folderTrail(id: String) async throws -> [CloudFile] {
        // Inside the bin each step is a binned folder, named as Nextcloud shows it rather than with its suffix.
        if Self.isTrashed(id) {
            let parts = id.dropFirst(Self.trashPrefix.count).split(separator: "/").map(String.init)
            return parts.indices.map { index in
                let name = parts[index].replacingOccurrences(of: #"\.d\d+$"#, with: "", options: .regularExpression)
                return CloudFile(id: Self.trashPrefix + parts[0...index].joined(separator: "/"), name: name, mime: "application/vnd.google-apps.folder",
                                 size: nil, modified: nil, webURL: nil, isFolder: true)
            }
        }
        return webdavTrail(id: id)
    }

    func storageQuota() async throws -> StorageQuota {
        return try await webdavQuota()
    }
    func uploadFile(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint, save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        return try await webdavUpload(local: local, parent: parent, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
    }
}

extension WebDAVProvider {
    /// An upload collection of a cancelled chunked upload is deleted with the account's credentials; nothing else
    /// is, whatever URL a checkpoint carries.
    func abandonUploadSessions(urls: [URL], sessionIDs: [String]) async {
        for url in urls where isNextcloudUploadCollection(url) {
            _ = try? await webdavRequest(url, method: "DELETE")
        }
    }
    func identityChange(file: CloudFile, name: String, destination: String?) throws -> RemoteIdentityChange {
        let newID: String

                let parent = destination.map { Self.webdavNormalize($0 == "root" ? "/" : $0) } ?? CloudSession.dropboxParent(Self.webdavNormalize(file.id))
                let leaf = destination == nil ? name : Self.webdavName(file.id)
                newID = Self.webdavNormalize(parent + "/" + leaf)
        return RemoteIdentityChange(oldID: file.id, newID: newID, name: name, descendants: file.isFolder)
    }
}
