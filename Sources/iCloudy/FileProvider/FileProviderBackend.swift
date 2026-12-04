import Foundation
import CryptoKit
import UniformTypeIdentifiers
#if canImport(FileProvider)
import FileProvider
#endif

/// One item as the Finder extension sees it: enough to draw a row and to find its way back to the provider.
/// `CloudFile` carries no parent, and the extension is asked about items by identifier alone, so the parent is
/// remembered here from the listing that produced the item.
public struct FPItem: Codable, Hashable, Sendable {
    public let id: String
    public let parentID: String
    public let name: String
    public let isFolder: Bool
    public let size: Int64?
    public let modified: Date?
    /// Uniform type identifier, e.g. `public.jpeg`; `public.folder` for folders.
    public let contentType: String
    public init(id: String, parentID: String, name: String, isFolder: Bool, size: Int64?, modified: Date?, contentType: String) {
        self.id = id; self.parentID = parentID; self.name = name; self.isFolder = isFolder; self.size = size; self.modified = modified; self.contentType = contentType
    }
    init(_ file: CloudFile, parent: String) {
        let type = file.isFolder ? UTType.folder : (UTType(mimeType: file.mime) ?? UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data)
        self.init(id: file.id, parentID: parent, name: file.name, isFolder: file.isFolder, size: file.size, modified: file.modified, contentType: type.identifier)
    }
    func cloudFile() -> CloudFile {
        CloudFile(id: id, name: name, mime: isFolder ? "application/vnd.google-apps.folder" : (UTType(contentType)?.preferredMIMEType ?? "application/octet-stream"),
                  size: size, modified: modified, webURL: nil, isFolder: isFolder)
    }
    /// The alias the providers understand for the top of an account.
    public static let rootID = "root"
    /// What the Finder is told is the version of the bytes (`NSFileProviderItemVersion.contentVersion`): size and
    /// modification date as the provider lists them, the two things every provider reports. A change it sends back
    /// names the version it started from, which is how an edit made on top of an older copy is caught.
    public var contentVersion: Data { Data("\(size ?? -1)|\(modified?.timeIntervalSince1970 ?? 0)".utf8) }
}

/// Items the extension has seen, by identifier, written to disk so a relaunch of the extension process still
/// knows where every item lives. The Finder asks for items one at a time and expects an answer without a listing.
public final class FileProviderIndex: @unchecked Sendable {
    private let url: URL
    private var items: [String: FPItem]
    private let lock = NSLock()
    /// The index's file name for a domain. It must be the same in every run: `String.hashValue` is seeded per
    /// process, and naming the file after it gave each launch of the extension a new, empty index and left the last
    /// one behind. A SHA-256 prefix is stable and keeps any character of the account id out of the path.
    public static func fileName(forDomain identifier: String) -> String {
        "iCloudy-index-" + SHA256.hash(data: Data(identifier.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() + ".json"
    }
    public init(url: URL) {
        self.url = url
        items = (try? JSONDecoder().decode([String: FPItem].self, from: Data(contentsOf: url))) ?? [:]
    }
    public func item(_ id: String) -> FPItem? { lock.withLock { items[id] } }
    public func remember(_ fresh: [FPItem]) {
        lock.withLock { for item in fresh { items[item.id] = item } }
        persist()
    }
    /// Replaces the known children of a folder with a new listing, so items gone from the cloud go from here too.
    public func replaceChildren(of parent: String, with fresh: [FPItem]) {
        lock.withLock {
            items = items.filter { $0.value.parentID != parent }
            for item in fresh { items[item.id] = item }
        }
        persist()
    }
    /// Drops an item and everything known under it, at any depth: a deleted folder leaves no grandchild behind for
    /// the Finder to ask about.
    public func forget(_ id: String) {
        lock.withLock {
            var gone: Set<String> = [id], frontier = [id]
            while let parent = frontier.popLast() {
                for (child, item) in items where item.parentID == parent && child != parent && gone.insert(child).inserted { frontier.append(child) }
            }
            for key in gone { items[key] = nil }
        }
        persist()
    }
    public func children(of parent: String) -> [FPItem] { lock.withLock { items.values.filter { $0.parentID == parent } } }
    private func persist() {
        let snapshot = lock.withLock { items }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
    }
}

/// What the app and the extension share, and where. Both live in different sandboxes, so the only ground they have
/// in common is an App Group container; its identifier comes from the bundle, where the build script writes it
/// once a Team ID exists. Without one, nothing is exported and the extension has nothing to show.
public enum FileProviderShared {
    public static var groupIdentifier: String? {
        (Bundle.main.object(forInfoDictionaryKey: "iCloudyAppGroup") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    public static func containerURL() -> URL? {
        guard let group = groupIdentifier else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("FileProvider", isDirectory: true)
    }
    /// The accounts the extension may present: identity and address only, never a secret. Credentials stay in the
    /// Keychain, which the two processes share through their keychain access group.
    struct ExportedAccount: Codable, Equatable {
        let id: String, cloud: String, name: String, email: String, serverURL: String?, options: [String: String]
    }
    static func export(_ accounts: [Account]) {
        guard let container = containerURL() else { return }
        let exported = accounts.filter { !$0.isDemo }.map { ExportedAccount(id: $0.id, cloud: $0.cloud.rawValue, name: $0.name, email: $0.email, serverURL: $0.serverURL, options: $0.options) }
        try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(exported) { try? data.write(to: container.appendingPathComponent("accounts.json"), options: .atomic) }
    }
    static func importAccounts() -> [Account] {
        guard let container = containerURL(), let data = try? Data(contentsOf: container.appendingPathComponent("accounts.json")),
              let exported = try? JSONDecoder().decode([ExportedAccount].self, from: data) else { return [] }
        return exported.compactMap { record in
            guard let cloud = Cloud(rawValue: record.cloud) else { return nil }
            return Account(id: record.id, cloud: cloud, name: record.name, email: record.email, clientID: "", clientSecret: nil,
                           serverURL: record.serverURL, bookmark: nil, options: record.options)
        }
    }
    /// Identifier and display name of every domain the Finder should show for these accounts.
    static func domains(for accounts: [Account]) -> [(id: String, name: String)] {
        accounts.filter { !$0.isDemo && $0.cloud != .volume }.map { ($0.id, $0.cloud.title + " · " + $0.email) }
    }
}

/// The extension's door into the providers. It runs on the main actor like every provider does; the extension
/// hops onto it from the Finder's callbacks.
@MainActor
public final class FileProviderBackend {
    private let api: CloudAPI
    public let accountID: String
    public init?(accountID: String) {
        guard let account = FileProviderShared.importAccounts().first(where: { $0.id == accountID }) else { return nil }
        self.accountID = accountID
        api = CloudAPI(account: account)
    }
    init(api: CloudAPI) { self.api = api; accountID = api.account.id }

    public func list(folder: String) async throws -> [FPItem] {
        try await api.list(parent: folder).map { FPItem($0, parent: folder) }
    }
    public func download(_ item: FPItem, to destination: URL) async throws {
        try await api.download(file: item.cloudFile(), to: destination)
    }
    public func createFolder(named name: String, in parent: String) async throws -> FPItem {
        let id = try await api.createFolder(name: name, parent: parent)
        return FPItem(id: id, parentID: parent, name: name, isFolder: true, size: nil, modified: Date(), contentType: UTType.folder.identifier)
    }
    public func upload(_ local: URL, named name: String, in parent: String, replacing: String?) async throws -> FPItem {
        let receipt = try await api.resumableUpload(local: local, parent: parent, name: name, replacing: replacing, checkpoint: nil, save: { _ in }, progress: { _, _ in })
        let values = try? local.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        guard let remoteID = receipt.remoteID else { throw CloudError.message(L("El proveedor no devolvió el identificador del archivo subido.")) }
        return FPItem(id: remoteID, parentID: parent, name: name, isFolder: false, size: values?.fileSize.map(Int64.init), modified: values?.contentModificationDate ?? Date(), contentType: type.identifier)
    }
    public func rename(_ item: FPItem, to name: String) async throws -> FPItem {
        let file = item.cloudFile()
        try await api.rename(file: file, name: name)
        let change = try api.provider.identityChange(file: file, name: name, destination: nil)
        return FPItem(id: change.newID, parentID: item.parentID, name: name, isFolder: item.isFolder, size: item.size, modified: item.modified, contentType: item.contentType)
    }
    public func move(_ item: FPItem, to parent: String) async throws -> FPItem {
        let file = item.cloudFile()
        try await api.move(file: file, to: parent)
        let change = try api.provider.identityChange(file: file, name: item.name, destination: parent)
        return FPItem(id: change.newID, parentID: parent, name: item.name, isFolder: item.isFolder, size: item.size, modified: item.modified, contentType: item.contentType)
    }
    public func delete(_ item: FPItem) async throws {
        try await api.trash(file: item.cloudFile())
    }

    /// What became of an edit saved in the Finder.
    public enum ContentChange: Equatable, Sendable {
        /// The cloud still had the version the edit started from, and now has the edit; `item` is as listed after it.
        case replaced(FPItem)
        /// The cloud's copy changed (or went away) since the version the edit started from. Neither side is
        /// overwritten: the edit went up as `copy`, next to the item, and `current` is the cloud's version, or nil when
        /// the item is gone.
        case conflict(current: FPItem?, copy: FPItem)
    }

    /// Writes `local` over `item` only if the cloud still holds `baseVersion`, the content version the Finder's edit
    /// started from. Otherwise the edit is uploaded as a conflict copy named as two-way sync names them, and the
    /// cloud's version is left alone. Failing the change instead was the other choice, but no File Provider error
    /// means "changed under you": the Finder would retry a change that can never apply, or drop it with the edit. A
    /// copy keeps both, and whoever made the edit finds it beside the file.
    ///
    /// There is a window between the check and the upload in which another client can still write; no provider
    /// offers a conditional upload to close it, so this narrows the race rather than removing it.
    public func replaceContents(of item: FPItem, with local: URL, baseVersion: Data, host: String = Host.current().localizedName ?? "Mac") async throws -> ContentChange {
        let current = try await list(folder: item.parentID).first { $0.id == item.id }
        guard let current, current.contentVersion == baseVersion else {
            let name = (TwoWaySyncEngine.conflictName(for: item.name, host: host) as NSString).lastPathComponent
            let copy = try await upload(local, named: name, in: item.parentID, replacing: nil)
            return .conflict(current: current, copy: copy)
        }
        let uploaded = try await upload(local, named: item.name, in: item.parentID, replacing: item.id)
        // The version the Finder keeps must be the one the next listing reports, not this Mac's dates, or the next
        // edit would look like a conflict.
        let listed = try? await list(folder: item.parentID).first { $0.id == uploaded.id }
        return .replaced(listed ?? uploaded)
    }
}

#if canImport(FileProvider)
/// How the extension tells the Finder what went wrong, decided by the kind of error and never by its words, which are
/// translated and reworded.
public enum FileProviderErrors {
    public static func code(for error: Error) -> NSFileProviderError.Code {
        if let error = error as? NSFileProviderError { return error.code }
        if error is CancellationError { return .cannotSynchronize }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return .cannotSynchronize
            case .userAuthenticationRequired, .userCancelledAuthentication: return .notAuthenticated
            case .fileDoesNotExist: return .noSuchItem
            default: break
            }
        }
        // What a provider backed by files (a volume, the demo) meets when the item is not on disk.
        if let error = error as? CocoaError, [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return .noSuchItem }
        switch CloudError.kind(of: error) {
        case .sessionExpired: return .notAuthenticated
        case .notFound: return .noSuchItem
        case .quota: return .insufficientQuota
        case .conflict: return .filenameCollision
        case .refused: return .cannotSynchronize
        case .transient, .other: return .serverUnreachable
        }
    }
}
#endif

#if canImport(FileProvider)
/// App side: keeps the Finder's list of domains equal to the list of connected accounts while the person wants
/// the integration on. Nothing happens unless the extension is inside the bundle, which only the build with a Team
/// ID produces.
@MainActor
enum FileProviderDomains {
    static var extensionPresent: Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("iCloudyFileProvider.appex").path)
    }
    /// Which domains to add and which to remove to go from `current` to what `accounts` and `enabled` call for.
    static func changes(current: [String], accounts: [Account], enabled: Bool) -> (add: [(id: String, name: String)], remove: [String]) {
        let wanted = enabled ? FileProviderShared.domains(for: accounts) : []
        let wantedIDs = Set(wanted.map(\.id))
        return (wanted.filter { !current.contains($0.id) }, current.filter { !wantedIDs.contains($0) })
    }
    static func sync(accounts: [Account], enabled: Bool) async {
        guard extensionPresent, FileProviderShared.groupIdentifier != nil else { return }
        FileProviderShared.export(accounts)
        let current = (try? await NSFileProviderManager.domains()) ?? []
        let plan = changes(current: current.map(\.identifier.rawValue), accounts: accounts, enabled: enabled)
        for domain in plan.add {
            try? await NSFileProviderManager.add(NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(domain.id), displayName: domain.name))
        }
        for id in plan.remove {
            if let domain = current.first(where: { $0.identifier.rawValue == id }) { try? await NSFileProviderManager.remove(domain) }
        }
    }
}
#endif

extension AppModel {
    /// True only in a build that carries the extension, which is the signed one.
    var finderIntegrationAvailable: Bool {
        #if canImport(FileProvider)
        return FileProviderDomains.extensionPresent && FileProviderShared.groupIdentifier != nil
        #else
        return false
        #endif
    }
    func syncFinderDomains() {
        #if canImport(FileProvider)
        guard finderIntegrationAvailable else { return }
        let accounts = self.accounts
        Task { await FileProviderDomains.sync(accounts: accounts, enabled: Prefs.bool(Prefs.finderIntegration, default: false)) }
        #endif
    }
}
