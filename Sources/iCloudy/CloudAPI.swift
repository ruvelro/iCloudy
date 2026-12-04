import Foundation

/// Application-facing facade. Provider selection happens once, when the account client is created.
@MainActor
final class CloudAPI {
    let provider: any CloudProvider
    /// The demo's storage, when this is the demo account.
    var demo: DemoStore? { (provider as? DemoProvider)?.store }
    var account: Account { provider.account }
    var session: URLSession { provider.session }
    var sessionExpired: Bool { provider.sessionExpired }
    var invalidated: Bool { provider.invalidated }
    var sessionDidExpire: ((String?) -> Void)? {
        get { provider.sessionDidExpire }
        set { provider.sessionDidExpire = newValue }
    }
    var bookmarkDidRenew: ((Data) -> Void)? {
        get { provider.bookmarkDidRenew }
        set { provider.bookmarkDidRenew = newValue }
    }
    var credentialSaveDidFail: ((String) -> Void)? {
        get { provider.credentialSaveDidFail }
        set { provider.credentialSaveDidFail = newValue }
    }
    init(account: Account, session: URLSession = .shared, demo: DemoStore? = nil, tokenProvider: (() async throws -> String)? = nil, credentials: CredentialStore = KeychainCredentialStore()) {
        if let demo { provider = DemoProvider(account: account, store: demo) }
        else { provider = CloudProviderFactory.make(account: account, session: session, tokenProvider: tokenProvider, credentials: credentials) }
    }
    /// A client over a provider built elsewhere: the encryption layer wraps another account's provider in its own.
    init(provider: any CloudProvider) {
        self.provider = provider
    }
    func canResumeWithoutSource(_ checkpoint: UploadCheckpoint?) -> Bool { provider.canResumeWithoutSource(checkpoint) }
    func dropCaches() { provider.dropCaches() }
    func invalidate() { provider.invalidate() }
    func token(force: Bool = false) async throws -> String { try await provider.token(force: force) }
    func send(_ request: inout URLRequest) async throws -> (Data, URLResponse) { try await provider.send(&request) }
    func json(_ url: URL, method: String = "GET", body: [String: Any]? = nil, repeatable: Bool = false) async throws -> [String: Any] {
        try await provider.json(url, method: method, body: body, repeatable: repeatable)
    }
    func rootID() async throws -> String {
        return try await provider.rootID()
    }
    func availableDrives() async throws -> [RemoteDrive] { try await provider.availableDrives() }
    func remoteCopyStatus(_ url: URL) async throws -> RemoteCopy.State { try await provider.remoteCopyStatus(url) }
    func abandonUploadSessions(urls: [URL], sessionIDs: [String]) async { await provider.abandonUploadSessions(urls: urls, sessionIDs: sessionIDs) }
    func list(parent: String, onPage: (([CloudFile]) -> Void)? = nil) async throws -> [CloudFile] {
        return try await provider.list(parent: parent, onPage: onPage)
    }
    func createFolder(name: String, parent: String) async throws -> String {
        return try await provider.createFolder(name: name, parent: parent)
    }
    func contentRequest(for file: CloudFile, exportMime: String?) async throws -> URLRequest {
        return try await provider.contentRequest(for: file, exportMime: exportMime)
    }
    func thumbnail(of file: CloudFile, side: Int) async throws -> Data? {
        return try await provider.thumbnail(of: file, side: side)
    }
    func rename(file: CloudFile, name: String) async throws {
        return try await provider.rename(file: file, name: name)
    }
    func move(file: CloudFile, to destination: String) async throws {
        return try await provider.move(file: file, to: destination)
    }
    func copy(file: CloudFile, to destination: String, accepted: ((URL) throws -> Void)? = nil) async throws {
        return try await provider.copy(file: file, to: destination, accepted: accepted)
    }
    func trash(file: CloudFile) async throws {
        return try await provider.trash(file: file)
    }
    func restore(file: CloudFile) async throws {
        return try await provider.restore(file: file)
    }
    func deletePermanently(file: CloudFile) async throws {
        return try await provider.deletePermanently(file: file)
    }
    func emptyTrash() async throws {
        return try await provider.emptyTrash()
    }
    func publicLink(for file: CloudFile) async throws -> URL {
        return try await provider.publicLink(for: file)
    }
    func permissions(for file: CloudFile) async throws -> [SharePermission] {
        return try await provider.permissions(for: file)
    }
    func share(file: CloudFile, with recipient: String, role: ShareRole) async throws {
        try await provider.share(file: file, with: recipient, role: role)
    }
    func revoke(_ permission: SharePermission, from file: CloudFile) async throws {
        try await provider.revoke(permission, from: file)
    }
    func searchPage(term: String, cursor: String? = nil, filters: SearchFilters = SearchFilters(), referenceDate: Date = Date()) async throws -> SearchPage {
        return try await provider.searchPage(term: term, cursor: cursor, filters: filters, referenceDate: referenceDate)
    }
    func folderTrail(id: String) async throws -> [CloudFile] {
        return try await provider.folderTrail(id: id)
    }
    func storageQuota() async throws -> StorageQuota {
        return try await provider.storageQuota()
    }
    /// Bytes `range` of `file`, for the media player of the preview. Asks again for what is missing when a provider
    /// answers with less than the range before the end of the file, and stops at the end of the file.
    func read(file: CloudFile, range: Range<Int64>) async throws -> Data {
        let end = file.size.map { min($0, range.upperBound) } ?? range.upperBound
        guard range.lowerBound < end else { return Data() }
        var data = Data()
        while range.lowerBound + Int64(data.count) < end {
            try Task.checkCancellation()
            let more = try await provider.read(file: file, range: (range.lowerBound + Int64(data.count))..<end)
            if more.isEmpty { break }
            data.append(more)
        }
        return data
    }
    /// The change feed mirrors follow instead of walking the tree; see `RemoteFeed`.
    var changeFeedScope: ChangeFeedScope? { provider.changeFeedScope }
    func changeCursor(root: String) async throws -> String { try await provider.changeCursor(root: root) }
    func changes(since cursor: String, root: String) async throws -> ChangePage { try await provider.changes(since: cursor, root: root) }
    /// Every download ends checked against the listed size and, when `checksum` allows it and the provider listed
    /// one, its checksum. A copy that fails the check is deleted before the error reaches the caller.
    @discardableResult
    func download(file: CloudFile, to destination: URL, exportMime: String? = nil, maxBytes: Int64? = nil, checksum: Bool = true,
                  progress: @escaping (Int64, Int64) -> Void = { _, _ in }) async throws -> DownloadVerification {
        // An earlier version, handed over by the versions sheet to the same preview and queue as any other file.
        if let reference = VersionedFile.reference(file) {
            return try await downloadVersion(file, reference: reference, to: destination, exportMime: exportMime, maxBytes: maxBytes, checksum: checksum, progress: progress)
        }
        // A provider that lists no checksum may still answer one per file; it is asked before the bytes travel.
        var file = file
        if checksum, exportMime == nil, file.checksum == nil, !file.isFolder,
           let asked = try await provider.downloadChecksum(of: file) { file.checksum = asked }
        try await provider.download(file: file, to: destination, exportMime: exportMime, maxBytes: maxBytes, progress: progress)
        if let maxBytes, Int64((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > maxBytes {
            try? FileManager.default.removeItem(at: destination)
            throw CloudError.message(L("La vista previa supera el límite de descarga autorizado."))
        }
        return try await verifyDownload(file, at: destination, exported: exportMime != nil, checksum: checksum)
    }
}
