import Foundation

@MainActor
final class DemoStore {
    struct Entry: Codable {
        var file: CloudFile; var parent: String
        /// Set while the entry sits in the demo's bin: the parent it can be restored to. Older indexes lack the key.
        var trashedFrom: String?
    }
    let directory: URL
    var offline = false
    var failNext = false
    /// Lets this many renames through and refuses the next one, once: a batch that breaks half way. For tests.
    var failRenameAfter: Int?
    /// Cuts the next download after this many bytes, the way a network drop does. Consumed by that download.
    var failDownloadAfter: Int64?
    var latency: Duration = .milliseconds(60)
    /// Lists every file with a SHA-256 of its bytes, like a provider that publishes checksums. Off by default: the
    /// demo has always listed none, and the checks that depend on one are tested with it on.
    var listsChecksums = false
    /// Offers a change feed the way Drive does: every entry changed since a cursor, as it is now. Off by default, so
    /// the demo walks like most providers; the mirror tests turn it on. The journal lives for the run only.
    var reportsChanges = false
    /// Answers the next request for changes with a reset, as Graph's 410 or Dropbox's `reset` would.
    var resetChangesNext = false
    /// Folder listings served, so a test can tell a feed from a walk.
    private(set) var listings = 0
    private var revision = 0
    private var changedAt: [String: Int] = [:]
    private var entries: [String: Entry]
    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    init(directory: URL = LocalStore.directory.appendingPathComponent("Demo")) throws {
        self.directory = directory
        entries = try LocalStore.read(StoreEnvelope<[String: Entry]>.self, from: directory.appendingPathComponent("index.json"))?.items ?? [:]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if entries.isEmpty {
            let folder = try add(name: "Proyectos", parent: "root", folder: true)
            _ = try add(name: "Bienvenido.txt", parent: "root", content: Data("Demo local de iCloudy. Estos archivos no se envían a ninguna nube.\nPrueba favoritos, carpetas, conflictos y transferencias.\n".utf8))
            _ = try add(name: "Prueba de transferencia.bin", parent: "root", content: Data(repeating: 42, count: 8 * 1024 * 1024))
            _ = try add(name: "Notas.txt", parent: folder, content: Data("Notas del proyecto de demostración.\n".utf8))
        }
    }
    private func check() throws {
        try Task.checkCancellation()
        if offline { throw URLError(.notConnectedToInternet) }
        if failNext { failNext = false; throw URLError(.networkConnectionLost) }
    }
    func list(_ parent: String) throws -> [CloudFile] {
        try check()
        listings += 1
        switch parent {
        case Collection.recent.rootID:
            return entries.values.filter { !isTrashed($0.file.id) }.map(\.file).filter { !$0.isFolder }.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        case Collection.shared.rootID:
            return [] // the demo has a single local user; nothing is shared with it
        case Collection.trash.rootID:
            return entries.values.filter { $0.trashedFrom != nil }.map(\.file).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        default:
            return entries.values.filter { $0.parent == parent && $0.trashedFrom == nil }.map { described($0.file) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
    /// The entry as listed, with its checksum when the demo publishes them.
    private func described(_ file: CloudFile) -> CloudFile {
        guard listsChecksums, !file.isFolder, let digest = try? ContentHasher.digest(of: directory.appendingPathComponent(file.id), algorithm: .sha256) else { return file }
        var listed = file
        listed.checksum = ContentHash(algorithm: .sha256, value: digest.digest)
        return listed
    }
    /// True for an entry in the bin and for everything below one, which stays attached to its folder while it waits.
    func isTrashed(_ id: String) -> Bool {
        var current = id, seen: Set<String> = []
        while let entry = entries[current], seen.insert(current).inserted {
            if entry.trashedFrom != nil { return true }
            current = entry.parent
        }
        return false
    }
    func searchPage(term: String, cursor: String?, accountID: String) throws -> SearchPage {
        try check()
        let offset = cursor.flatMap(Int.init) ?? 0
        guard offset >= 0 else { throw CloudError.message(L("Página no válida.")) }
        let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
        let matches = entries.values.filter { entry in !isTrashed(entry.file.id) && words.allSatisfy { entry.file.name.localizedCaseInsensitiveContains($0) } }.sorted { $0.file.id < $1.file.id }
        let page = matches.dropFirst(offset).prefix(100).map { SearchHit(accountID: accountID, file: $0.file, parentID: $0.parent) }
        return SearchPage(hits: page, next: offset + page.count < matches.count ? String(offset + page.count) : nil)
    }
    func folderTrail(id: String) throws -> [CloudFile] {
        try check()
        var result: [CloudFile] = [], current = id, seen: Set<String> = []
        while current != "root" {
            guard seen.insert(current).inserted, let entry = entries[current], entry.file.isFolder else { throw CloudError.message(L("Carpeta no encontrada.")) }
            result.insert(entry.file, at: 0); current = entry.parent
        }
        return result
    }
    func storageQuota() throws -> StorageQuota {
        try Task.checkCancellation()
        if offline { throw URLError(.notConnectedToInternet) }
        // Do not consume failNext: that switch is reserved for transfer simulation.
        return StorageQuota(used: entries.values.reduce(0) { $0 + ($1.file.size ?? 0) }, total: 5_000_000_000)
    }
    func add(name: String, parent: String, folder: Bool = false, content: Data = Data()) throws -> String {
        try check()
        let id = UUID().uuidString
        if !folder { try content.write(to: directory.appendingPathComponent(id)) }
        entries[id] = Entry(file: CloudFile(id: id, name: name, mime: folder ? "application/vnd.google-apps.folder" : "application/octet-stream", size: folder ? nil : Int64(content.count), modified: Date(), webURL: nil, isFolder: folder), parent: parent)
        touch(id)
        try persist()
        return id
    }
    func rename(_ id: String, name: String) throws {
        try check()
        if let left = failRenameAfter {
            failRenameAfter = left > 0 ? left - 1 : nil
            if left == 0 { throw CloudError.message(L("El servidor rechazó el nuevo nombre o destino.")) }
        }
        guard let entry = entries[id] else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        entries[id] = Entry(file: CloudFile(id: id, name: name, mime: entry.file.mime, size: entry.file.size, modified: Date(), webURL: nil, isFolder: entry.file.isFolder), parent: entry.parent)
        touch(id)
        try persist()
    }
    func move(_ id: String, to parent: String) throws {
        try check()
        guard var entry = entries[id] else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        entry.parent = parent; entries[id] = entry
        touch(id)
        try persist()
    }
    @discardableResult func copy(_ id: String, to parent: String) throws -> String {
        try check()
        guard let entry = entries[id] else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        let copyID = UUID().uuidString
        if !entry.file.isFolder { try FileManager.default.copyItem(at: directory.appendingPathComponent(id), to: directory.appendingPathComponent(copyID)) }
        entries[copyID] = Entry(file: CloudFile(id: copyID, name: entry.file.name, mime: entry.file.mime, size: entry.file.size, modified: Date(), webURL: nil, isFolder: entry.file.isFolder), parent: parent)
        touch(copyID)
        for child in entries.values.filter({ $0.parent == id }) { try copy(child.file.id, to: copyID) }
        try persist()
        return copyID
    }
    /// Moves the entry to the demo's own bin, from where it can be restored or purged like in a real cloud.
    func trash(_ id: String) throws {
        try check()
        guard var entry = entries[id] else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        guard entry.trashedFrom == nil else { throw CloudError.message(L("Ese elemento ya está en la papelera.")) }
        entry.trashedFrom = entry.parent; entries[id] = entry
        touch(id)
        try persist()
    }
    /// Puts a binned entry back where it was, or at the root when that folder is gone too.
    func restore(_ id: String) throws {
        try check()
        guard var entry = entries[id] else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        guard let origin = entry.trashedFrom else { throw CloudError.message(L("Ese elemento no está en la papelera.")) }
        let parentAlive = origin == "root" || (entries[origin].map { !isTrashed($0.file.id) } ?? false)
        entry.parent = parentAlive ? origin : "root"; entry.trashedFrom = nil; entries[id] = entry
        touch(id)
        try persist()
    }
    /// Removes the entry and its descendants for good, from the bin or straight from the tree.
    func deletePermanently(_ id: String) throws {
        try check()
        guard entries[id] != nil else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        var pending = [id]
        while let current = pending.popLast() {
            pending += entries.values.filter { $0.parent == current }.map(\.file.id)
            entries[current] = nil; touch(current)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(current))
        }
        try persist()
    }
    func emptyTrash() throws {
        try check()
        for id in entries.values.filter({ $0.trashedFrom != nil }).map(\.file.id) { try deletePermanently(id) }
    }
    /// Grants live for the run only: the demo has one local user and nobody to notify.
    private var shares: [String: [SharePermission]] = [:]
    func permissions(_ id: String) throws -> [SharePermission] {
        try check()
        guard entries[id] != nil else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        return [SharePermission(id: "owner", name: L("Tú"), email: "demo@icloudy.invalid", role: nil, isOwner: true)] + (shares[id] ?? [])
    }
    func share(_ id: String, with recipient: String, role: ShareRole) throws {
        try check()
        guard entries[id] != nil else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        shares[id, default: []].removeAll { $0.email == recipient }
        shares[id, default: []].append(SharePermission(id: recipient, name: recipient, email: recipient, role: role))
    }
    func revoke(_ permissionID: String, from id: String) throws {
        try check()
        shares[id]?.removeAll { $0.id == permissionID }
    }
    func publicLink(_ id: String) throws -> URL {
        try check()
        guard entries[id] != nil else { throw CloudError.notFound(L("El archivo demo ya no existe.")) }
        return URL(string: "https://demo.icloudy.invalid/share/\(id)")!
    }
    private func persist() throws { try LocalStore.save(StoreEnvelope(entries), to: indexURL) }

    // MARK: Change feed

    private func touch(_ id: String) { revision += 1; changedAt[id] = revision }
    func changeCursor() throws -> String {
        try check()
        return String(revision)
    }
    /// Every entry changed since `cursor`, in the order of its last change: as it is now, or removed when it is gone
    /// or in the bin. A folder binned with its contents is reported alone, as Drive reports the item that was binned.
    func changes(since cursor: String) throws -> ChangePage {
        try check()
        guard let since = Int(cursor), since <= revision, !resetChangesNext else {
            resetChangesNext = false
            return ChangePage(cursor: String(revision), reset: true)
        }
        let changed = changedAt.filter { $0.value > since }.sorted { $0.value < $1.value }.map(\.key)
        let changes = changed.map { id -> RemoteChange in
            guard let entry = entries[id], !isTrashed(id) else { return .removed(id) }
            return .upserted(described(entry.file), parents: [entry.parent])
        }
        return ChangePage(changes: changes, cursor: String(revision))
    }

    /// The demo's upload session: a `.part` file in its folder, named by the checkpoint and appended to on resume.
    /// The generic upload path has already resolved the checkpoint against the source and saved it.
    func upload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint, save: (UploadCheckpoint) throws -> Void, progress: (Int64, Int64) -> Void) async throws -> String {
        try check()
        let total = cursor.total
        guard let stamp = cursor.sourceStamp else { throw CloudError.message(L("Sesión demo no válida.")) }
        if cursor.url == nil { cursor.url = directory.appendingPathComponent(UUID().uuidString + ".part"); try save(cursor) }
        let temporary = cursor.url!
        guard temporary.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else { throw CloudError.message(L("Sesión demo no válida.")) }
        if !FileManager.default.fileExists(atPath: temporary.path) { FileManager.default.createFile(atPath: temporary.path, contents: nil) }
        let output = try FileHandle(forWritingTo: temporary)
        let input = try FileHandle(forReadingFrom: local)
        defer { try? output.close(); try? input.close() }
        let actual = try output.seekToEnd()
        cursor.offset = min(Int64(actual), total)
        try input.seek(toOffset: UInt64(cursor.offset))
        progress(cursor.offset, total)
        while cursor.offset < total {
            try await Task.sleep(for: latency)
            try check()
            try stamp.validate(local)
            let data = try input.read(upToCount: 256 * 1024) ?? Data()
            try stamp.validate(local)
            guard !data.isEmpty else { throw CloudError.message(L("El archivo de origen cambió.")) }
            try await TransferThrottle.upload(data.count)
            try output.write(contentsOf: data)
            try output.synchronize()
            cursor.offset += Int64(data.count)
            try save(cursor); progress(cursor.offset, total)
        }
        try stamp.validate(local)
        let id = replacing ?? temporary.deletingPathExtension().lastPathComponent
        let target = directory.appendingPathComponent(id)
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
        } else { try FileManager.default.moveItem(at: temporary, to: target) }
        entries[id] = Entry(file: CloudFile(id: id, name: name, mime: "application/octet-stream", size: total, modified: Date(), webURL: nil, isFolder: false), parent: parent)
        touch(id)
        try persist()
        cursor.complete = true; cursor.remoteID = id; try save(cursor); progress(total, total)
        return id
    }
    /// The entry as it stands now, for the check that tells a changed file from a damaged download.
    func file(_ id: String) -> CloudFile? { entries[id].map { described($0.file) } }
    func download(_ file: CloudFile, to target: URL, maxBytes: Int64? = nil, progress: (Int64, Int64) -> Void) async throws {
        try check()
        let source = directory.appendingPathComponent(file.id)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard !FileManager.default.fileExists(atPath: target.path) else { throw CloudError.message(L("El destino ya existe.")) }
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var bytes: Int64 = 0
        while true {
            try await Task.sleep(for: latency)
            try check()
            let data = try input.read(upToCount: 256 * 1024) ?? Data()
            if data.isEmpty { break }
            if let maxBytes, bytes + Int64(data.count) > maxBytes { throw CloudError.message(L("La vista previa supera el límite de descarga autorizado.")) }
            try await TransferThrottle.download(data.count)
            try output.write(contentsOf: data)
            bytes += Int64(data.count); progress(bytes, file.size ?? bytes)
            if let limit = failDownloadAfter, bytes >= limit { failDownloadAfter = nil; throw URLError(.networkConnectionLost) }
        }
    }
}
