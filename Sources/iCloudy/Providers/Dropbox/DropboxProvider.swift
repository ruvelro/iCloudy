import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// Dropbox addresses everything by path, so iCloudy uses `path_lower` as the item id and the empty string as the root.
/// Ids therefore change when an item is renamed or moved, which is why every write is followed by a fresh listing.
@MainActor
final class DropboxProvider: CloudSession, CloudProvider {
    /// Below this a file goes up in one `files/upload` call; from it on, in an upload session. Tests lower it.
    var simpleUploadLimit = DropboxProvider.dropboxSimpleUploadLimit
    /// The `rev` each file had when it was last listed, by path. Replacing a file sends it, so an edit made elsewhere
    /// in between is refused by Dropbox as a conflict instead of being overwritten.
    var knownRevisions: [String: String] = [:]
}

extension DropboxProvider {
    func dropboxPath(_ id: String) -> String { id == "root" || id == Cloud.dropbox.rootAlias ? "" : id }
    static func dropboxJoin(_ parent: String, _ name: String) -> String {
        (parent == "/" ? "" : parent) + "/" + name
    }
    /// HTTP headers must be ASCII, and Dropbox carries its arguments in one. Non-ASCII characters are escaped as \\uXXXX.
    static func asciiJSON(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text.unicodeScalars.reduce(into: "") { result, scalar in
            if scalar.isASCII { result.unicodeScalars.append(scalar) }
            else { for unit in String(scalar).utf16 { result += String(format: "\\u%04x", unit) } }
        }
    }

    /// Every Dropbox call is a POST, reads included, so without `repeatable` none of them would ever be retried and
    /// a single 429 during a busy minute failed the whole operation. `repeatable` is set on the calls that only read,
    /// which can be repeated as often as needed; a create or a move is left alone unless Dropbox says it refused it.
    func dropboxRPC(_ endpoint: String, _ body: [String: Any]? = nil, repeatable: Bool = false) async throws -> [String: Any] {
        var request = try await request(URL(string: "https://api.dropboxapi.com/2/" + endpoint)!, method: "POST", body: body)
        for attempt in 0..<4 {
            try Task.checkCancellation()
            let (data, response) = try await send(&request)
            if attempt < 3, let delay = CloudSession.retryDelay(response, method: "POST", attempt: attempt, repeatable: repeatable) ?? Self.dropboxBusyDelay(response, data, attempt: attempt) {
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            try HTTP.validate(response, data: data)
            return (try? await HTTP.object(data)) ?? [:]
        }
        throw CloudError.message(L("El servicio no responde."))
    }

    /// How long to wait before sending a write again that Dropbox turned away for lock contention, or nil when that
    /// was not the reason. Unlike an ordinary 429 this one is documented as not applied, so even a move or a create
    /// can be repeated safely.
    static func dropboxBusyDelay(_ response: URLResponse, _ data: Data, attempt: Int) -> Double? {
        guard let http = response as? HTTPURLResponse, [409, 429].contains(http.statusCode),
              let summary = (try? HTTP.json(data))?["error_summary"] as? String, DropboxErrors.isBusy(summary) else { return nil }
        return RetryAfter.delay(announced: RetryAfter.seconds(http), attempt: attempt)
    }

    static func dropboxFile(_ value: [String: Any]) -> CloudFile? {
        guard let name = value["name"] as? String, let path = value["path_lower"] as? String else { return nil }
        let folder = (value[".tag"] as? String) == "folder"
        return CloudFile(id: path, name: name,
                         mime: folder ? "application/vnd.google-apps.folder" : mime(forName: name),
                         size: (value["size"] as? NSNumber)?.int64Value,
                         modified: date(value["server_modified"] as? String),
                         webURL: nil, isFolder: folder,
                         checksum: (value["content_hash"] as? String).map { ContentHash(algorithm: .dropbox, value: $0) })
    }

    func dropboxList(parent: String, onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        if parent == Collection.trash.rootID { return try await dropboxListDeleted(in: "", onPage: onPage) }
        if parent.hasPrefix(Collection.trashFolderPrefix) {
            return try await dropboxListDeleted(in: String(parent.dropFirst(Collection.trashFolderPrefix.count)), onPage: onPage)
        }
        if parent == Collection.shared.rootID { return try await dropboxSharedWithMe(onPage: onPage) }
        try Self.refuseUnmounted(parent)
        var files: [CloudFile] = []
        try await dropboxPages(try await dropboxRPC("files/list_folder", ["path": dropboxPath(parent), "limit": 1000], repeatable: true),
                               each: { files += ($0["entries"] as? [[String: Any]] ?? []).compactMap(self.noteRevision) },
                               between: { onPage?(Self.sorted(files)) })
        return Self.sorted(files)
    }
    /// The item, after keeping its `rev` for a later replacement (`dropboxWriteMode`). The table is cleared rather
    /// than trimmed when it grows large: a forgotten revision only makes the next replacement unconditional.
    func noteRevision(_ value: [String: Any]) -> CloudFile? {
        if value[".tag"] as? String != "folder", let path = value["path_lower"] as? String, let rev = value["rev"] as? String {
            if knownRevisions.count >= 50_000 { knownRevisions.removeAll() }
            knownRevisions[path] = rev
        }
        return Self.dropboxFile(value)
    }
    /// How a commit treats what is already at its path: a new file is only added, and a replacement is an update of
    /// the revision iCloudy last listed, or a plain overwrite when it never listed one (a session resumed after a relaunch).
    func dropboxWriteMode(replacing: String?) -> Any {
        guard let replacing else { return "add" }
        guard let rev = knownRevisions[replacing.lowercased()] else { return "overwrite" }
        return [".tag": "update", "update": rev]
    }
    /// A replacement refused because the file is no longer at the revision it was sent against: someone changed it
    /// from another device or app since it was listed. That is a conflict for the person to settle, not a failure.
    func dropboxRefuseStaleReplacement(_ response: URLResponse, _ data: Data, name: String, replacing: String?) throws {
        guard let replacing, (response as? HTTPURLResponse)?.statusCode == 409,
              let summary = (try? HTTP.json(data))?["error_summary"] as? String, summary.contains("conflict") else { return }
        knownRevisions[replacing.lowercased()] = nil
        throw CloudError.conflict(L("«\(name)» ha cambiado en Dropbox desde que iCloudy lo listó, así que no se ha sobrescrito. Actualiza la carpeta y decide qué versión conservar."))
    }
    /// `list_folder` and its `continue`, to the end.
    func dropboxPages(_ first: [String: Any], each: ([String: Any]) -> Void, between: () -> Void) async throws {
        try await Pagination.follow(first: first, cursor: { $0["has_more"] as? Bool == true ? $0["cursor"] as? String : nil },
                                    next: { try await self.dropboxRPC("files/list_folder/continue", ["cursor": $0], repeatable: true) },
                                    each: each, between: between)
    }

    /// A deleted entry as Dropbox describes it: a name and a path, nothing else. Whether it was a file or a folder is
    /// not said, so it is shown as a file and the restoration finds out.
    static func dropboxDeleted(_ value: [String: Any]) -> CloudFile? {
        guard (value[".tag"] as? String) == "deleted", let name = value["name"] as? String, let path = value["path_lower"] as? String else { return nil }
        return CloudFile(id: path, name: name, mime: mime(forName: name), size: nil, modified: nil, webURL: nil, isFolder: false)
    }
    /// Dropbox has no bin of its own to list: `list_folder` with `include_deleted` hands deleted entries out among
    /// the live ones of one folder. Asking that recursively for the whole account, as this once did, walked every
    /// file of it on each visit to the bin. Now the bin is browsed a folder at a time, the way dropbox.com shows
    /// deleted files: what was deleted here, and the live folders to look inside. Live files are left out.
    func dropboxListDeleted(in path: String, onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        try await dropboxPages(try await dropboxRPC("files/list_folder", ["path": path, "include_deleted": true, "limit": 2000], repeatable: true),
                               each: { page in
            for entry in page["entries"] as? [[String: Any]] ?? [] {
                if let deleted = Self.dropboxDeleted(entry) { files.append(deleted) }
                else if entry[".tag"] as? String == "folder", let name = entry["name"] as? String, let path = entry["path_lower"] as? String {
                    files.append(CloudFile(id: Collection.trashFolderPrefix + path, name: name, mime: "application/vnd.google-apps.folder",
                                           size: nil, modified: nil, webURL: nil, isFolder: true))
                }
            }
        }, between: { onPage?(Self.sorted(files)) })
        return Self.sorted(files)
    }
    /// A file comes back by restoring its last revision. Folders have no revisions and no restoration in the API.
    func dropboxRestore(file: CloudFile) async throws {
        try Self.refuseBrowsingFolder(file)
        let revisions: [String: Any]
        do { revisions = try await dropboxRPC("files/list_revisions", ["path": file.id, "mode": "path", "limit": 1], repeatable: true) }
        catch let error as ServiceError where error.status == 409 {
            throw CloudError.message(L("Dropbox solo restaura archivos desde otras aplicaciones. Una carpeta borrada se recupera desde dropbox.com, con todo su contenido."))
        }
        guard let rev = (revisions["entries"] as? [[String: Any]])?.first?["rev"] as? String else {
            throw CloudError.message(L("Dropbox no conserva ninguna versión de ese archivo."))
        }
        _ = try await dropboxRPC("files/restore", ["path": file.id, "rev": rev])
    }
    /// Purging is a Business feature; a personal account gets a refusal, which is passed on with the reason.
    func dropboxDeletePermanently(file: CloudFile) async throws {
        try Self.refuseBrowsingFolder(file)
        do { _ = try await dropboxRPC("files/permanently_delete", ["path": file.id]) }
        catch let error as ServiceError where [403, 409].contains(error.status) {
            throw CloudError.message(L("Dropbox solo permite el borrado definitivo en cuentas Business. En esta cuenta los archivos borrados caducan solos al cabo de 30 días, o se eliminan desde dropbox.com."))
        }
    }

    /// A live folder shown in the bin only to be looked inside: there is nothing of it to restore or purge.
    static func refuseBrowsingFolder(_ file: CloudFile) throws {
        guard file.id.hasPrefix(Collection.trashFolderPrefix) else { return }
        throw CloudError.message(L("«\(file.name)» no está borrada: aparece en la papelera para que puedas abrirla y ver lo que se borró dentro."))
    }

    func dropboxCreateFolder(name: String, parent: String) async throws -> String {
        let result = try await dropboxRPC("files/create_folder_v2", ["path": Self.dropboxJoin(dropboxPath(parent), name), "autorename": false])
        guard let metadata = result["metadata"] as? [String: Any], let path = metadata["path_lower"] as? String else {
            throw CloudError.message(L("No se pudo crear la carpeta."))
        }
        return path
    }

    func dropboxRename(file: CloudFile, name: String) async throws {
        _ = try await dropboxRPC("files/move_v2", ["from_path": file.id, "to_path": Self.dropboxJoin(CloudSession.dropboxParent(file.id), name), "autorename": false])
    }
    func dropboxMove(file: CloudFile, to destination: String) async throws {
        _ = try await dropboxRPC("files/move_v2", ["from_path": file.id, "to_path": Self.dropboxJoin(dropboxPath(destination), file.name), "autorename": false])
    }
    func dropboxCopy(file: CloudFile, to destination: String) async throws {
        _ = try await dropboxRPC("files/copy_v2", ["from_path": file.id, "to_path": Self.dropboxJoin(dropboxPath(destination), file.name), "autorename": false])
    }
    /// Dropbox keeps deleted items recoverable from its website, so this matches the trash semantics of the other clouds.
    func dropboxTrash(file: CloudFile) async throws {
        _ = try await dropboxRPC("files/delete_v2", ["path": file.id])
    }

    func dropboxPublicLink(for file: CloudFile) async throws -> URL {
        do {
            let result = try await dropboxRPC("sharing/create_shared_link_with_settings", ["path": file.id, "settings": ["access": "viewer", "audience": "public"]])
            if let url = (result["url"] as? String).flatMap(URL.init(string:)) { return url }
        } catch let error as ServiceError where error.status == 409 {
            // Dropbox refuses to create a second link for the same item; reuse the one already there.
        }
        let existing = try await dropboxRPC("sharing/list_shared_links", ["path": file.id, "direct_only": true], repeatable: true)
        guard let link = (existing["links"] as? [[String: Any]])?.first, let url = (link["url"] as? String).flatMap(URL.init(string:)) else {
            throw CloudError.message(L("Dropbox no devolvió el enlace. La cuenta puede tener restringido compartir."))
        }
        return url
    }

    func dropboxQuota() async throws -> StorageQuota {
        let result = try await dropboxRPC("users/get_space_usage", nil, repeatable: true)
        guard let used = (result["used"] as? NSNumber)?.int64Value else { throw CloudError.message(L("El proveedor no ha informado del espacio utilizado.")) }
        let allocation = result["allocation"] as? [String: Any] ?? [:]
        // Team members report `user_within_team_space_allocated`, which is 0 when the team space is unlimited.
        let allocated = (allocation["allocated"] as? NSNumber)?.int64Value
        return StorageQuota(used: used, total: (allocated ?? 0) > 0 ? allocated : nil)
    }

    func dropboxSearch(term: String, cursor: String?) async throws -> SearchPage {
        let result: [String: Any]
        if let cursor { result = try await dropboxRPC("files/search/continue_v2", ["cursor": cursor], repeatable: true) }
        else { result = try await dropboxRPC("files/search_v2", ["query": term, "options": ["max_results": 100, "filename_only": false]], repeatable: true) }
        let hits = (result["matches"] as? [[String: Any]] ?? []).compactMap { match -> SearchHit? in
            guard let wrapper = match["metadata"] as? [String: Any],
                  let metadata = wrapper["metadata"] as? [String: Any],
                  let file = noteRevision(metadata) else { return nil }
            return SearchHit(accountID: account.id, file: file, parentID: CloudSession.dropboxParent(file.id))
        }
        return SearchPage(hits: hits, next: result["has_more"] as? Bool == true ? result["cursor"] as? String : nil)
    }

    /// The path already contains the whole ancestry, so the breadcrumbs need no requests at all.
    func dropboxTrail(id: String) -> [CloudFile] {
        let parts = dropboxPath(id).split(separator: "/").map(String.init)
        return parts.indices.map { index in
            let path = "/" + parts[0...index].joined(separator: "/")
            return CloudFile(id: path, name: parts[index], mime: "application/vnd.google-apps.folder", size: nil, modified: nil, webURL: nil, isFolder: true)
        }
    }

    /// Upload sessions take 4 MiB blocks, the same size Dropbox's content hash is defined over.
    nonisolated static let dropboxChunk: Int64 = 4 * 1024 * 1024

    /// The offset Dropbox says it is waiting for, when it refuses the one that was sent.
    ///
    /// Unlike Drive and Graph, Dropbox has no way to ask a session how far it got, and the local checkpoint is
    /// written in batches, so it can be seconds behind after a crash. Its 409 carries the answer: without reading it,
    /// every retry sent the same stale offset, was refused again, and the transfer stayed failed for good.
    static func dropboxCorrectOffset(_ response: URLResponse, _ data: Data) -> Int64? {
        guard (response as? HTTPURLResponse)?.statusCode == 409,
              let body = try? HTTP.json(data), let error = body["error"] as? [String: Any],
              error[".tag"] as? String == "incorrect_offset",
              let offset = (error["correct_offset"] as? NSNumber)?.int64Value, offset >= 0 else { return nil }
        return offset
    }

    func dropboxUpload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                       save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let total = cursor.total
        let destination = replacing ?? Self.dropboxJoin(dropboxPath(parent), name)
        if cursor.sessionID == nil, total < simpleUploadLimit {
            return try await dropboxSimpleUpload(local: local, destination: destination, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
        }
        let handle = try FileHandle(forReadingFrom: local)
        defer { try? handle.close() }
        var hasher: DropboxContentHash? = cursor.offset == 0 ? DropboxContentHash() : nil

        if cursor.sessionID == nil {
            var start = try await request(URL(string: "https://content.dropboxapi.com/2/files/upload_session/start")!, method: "POST")
            start.setValue(Self.asciiJSON(["close": false]), forHTTPHeaderField: "Dropbox-API-Arg")
            start.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await upload(&start, from: Data())
            try HTTP.validate(response, data: data)
            guard let id = (try? HTTP.json(data))?["session_id"] as? String else { throw CloudError.message(L("No se pudo iniciar la sesión de subida.")) }
            cursor.sessionID = id
            try save(cursor)
        }
        try handle.seek(toOffset: UInt64(cursor.offset))
        progress(cursor.offset, total)
        // A server that keeps answering with the same offset would otherwise be asked for ever, which is worse than
        // the failure this recovery replaces.
        var corrections = 0
        while cursor.offset < total {
            try cursor.sourceStamp?.validate(local)
            try Task.checkCancellation()
            let chunk = try await blockingIO { try handle.read(upToCount: Int(Self.dropboxChunk)) ?? Data() }
            try await TransferThrottle.upload(chunk.count)
            try cursor.sourceStamp?.validate(local)
            guard !chunk.isEmpty else { throw CloudError.message(L("El tamaño del origen ha cambiado.")) }
            hasher?.update(chunk)
            var append = try await request(URL(string: "https://content.dropboxapi.com/2/files/upload_session/append_v2")!, method: "POST")
            append.timeoutInterval = 180
            append.setValue(Self.asciiJSON(["cursor": ["session_id": cursor.sessionID!, "offset": cursor.offset], "close": false]), forHTTPHeaderField: "Dropbox-API-Arg")
            append.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await sendBlock { try await upload(&append, from: chunk) }
            if let corrected = Self.dropboxCorrectOffset(response, data) {
                corrections += 1
                guard corrected <= total, corrected != cursor.offset, corrections <= 3 else {
                    throw CloudError.message(L("Dropbox sigue rechazando el avance de esta subida. Cancélala y vuelve a subir el archivo."))
                }
                // Some of the file was sent by an attempt whose answer never arrived, so these bytes no longer
                // passed through the hasher in order. The upload continues; it just cannot be verified afterwards.
                hasher = nil
                cursor.offset = corrected
                try await blockingIO { try handle.seek(toOffset: UInt64(corrected)) }
                try save(cursor); progress(cursor.offset, total)
                continue
            }
            try HTTP.validate(response, data: data)
            cursor.offset += Int64(chunk.count)
            try save(cursor); progress(cursor.offset, total)
        }
        try cursor.sourceStamp?.validate(local)
        var finish = try await request(URL(string: "https://content.dropboxapi.com/2/files/upload_session/finish")!, method: "POST")
        finish.setValue(Self.asciiJSON(["cursor": ["session_id": cursor.sessionID!, "offset": cursor.offset],
                                        "commit": ["path": destination, "mode": dropboxWriteMode(replacing: replacing), "autorename": false, "mute": true]]),
                        forHTTPHeaderField: "Dropbox-API-Arg")
        finish.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await upload(&finish, from: Data())
        try dropboxRefuseStaleReplacement(response, data, name: name, replacing: replacing)
        try HTTP.validate(response, data: data)
        progress(total, total)
        let metadata = (try? HTTP.json(data)) ?? [:]
        _ = noteRevision(metadata)
        let verification = Self.dropboxVerify(listed: metadata["content_hash"] as? String, sent: hasher?.finalize(), name: name)
        return try cursor.finish(remoteID: metadata["path_lower"] as? String, save: save) { try verification.get() }
    }
    /// Verified only when Dropbox's hash of what it kept matches the one of the bytes sent; unavailable when either is
    /// missing. Worked out before `finish`, whose closure may not capture the answer's dictionary.
    static func dropboxVerify(listed: String?, sent: String?, name: String) -> Result<UploadVerification, Error> {
        guard let listed, let sent else { return .success(.unavailable) }
        guard listed.lowercased() == sent.lowercased() else {
            return .failure(CloudError.message(L("La suma de verificación de «\(name)» no coincide con la que informa el servidor. La copia remota puede estar dañada: revísala o vuelve a subirla.")))
        }
        return .success(.verified)
    }

    /// Dropbox takes a file of up to 150 MB in a single `files/upload` call: one request where a session costs three.
    /// The decimal reading of "MB", so that no reading of it puts a file over the limit.
    nonisolated static let dropboxSimpleUploadLimit: Int64 = 150_000_000

    /// One request, streamed from the file. The content hash is worked out first and sent along, so Dropbox itself
    /// refuses bytes that changed on the way or on disk in between, and it is compared again with the one it answers.
    private func dropboxSimpleUpload(local: URL, destination: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                                     save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let total = cursor.total
        try cursor.sourceStamp?.validate(local)
        let hash = try await blockingIO {
            let reader = try FileHandle(forReadingFrom: local)
            defer { try? reader.close() }
            var hasher = DropboxContentHash()
            while let block = try reader.read(upToCount: Int(DropboxProvider.dropboxChunk)), !block.isEmpty { hasher.update(block) }
            return hasher.finalize()
        }
        let url = URL(string: "https://content.dropboxapi.com/2/files/upload")!
        var request = try await request(url, method: "POST")
        request.timeoutInterval = 3600
        request.setValue(Self.asciiJSON(["path": destination, "mode": dropboxWriteMode(replacing: replacing), "autorename": false, "mute": true,
                                         "content_hash": hash]), forHTTPHeaderField: "Dropbox-API-Arg")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let delegate = UploadProgress { sent in Task { @MainActor in progress(min(sent, total), total) } }
        cursor.offset = 0; try save(cursor)
        progress(0, total)
        var attempt = 0
        var answer: (Data, URLResponse)
        while true {
            try Task.checkCancellation()
            answer = try await session.upload(for: request, fromFile: local, delegate: delegate)
            // Streamed from the file, so it bypasses `upload(_:from:)`, whose 401 policy is applied here.
            if let renewed = try await renewedAuthorization(after: answer.1) {
                request.setValue(renewed, forHTTPHeaderField: "Authorization")
                answer = try await session.upload(for: request, fromFile: local, delegate: delegate)
                if (answer.1 as? HTTPURLResponse)?.statusCode == 401 { expireSession(); throw CloudError.sessionExpired(nil) }
            }
            // Repeated only after the answers by which Dropbox says it applied nothing: a rate limit, a busy account.
            if attempt < 3, let delay = Self.retryDelay(answer.1, method: "POST", attempt: attempt, onlyRefusals: true)
                ?? Self.dropboxBusyDelay(answer.1, answer.0, attempt: attempt) {
                attempt += 1
                Diagnostics.retrying(account, method: "POST", url: url, status: (answer.1 as? HTTPURLResponse)?.statusCode, attempt: attempt, delay: delay)
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            break
        }
        let (data, response) = answer
        try dropboxRefuseStaleReplacement(response, data, name: name, replacing: replacing)
        try HTTP.validate(response, data: data)
        progress(total, total)
        let metadata = (try? HTTP.json(data)) ?? [:]
        _ = noteRevision(metadata)
        let verification = Self.dropboxVerify(listed: metadata["content_hash"] as? String, sent: hash, name: name)
        return try cursor.finish(remoteID: metadata["path_lower"] as? String, save: save) { try verification.get() }
    }
}

/// Dropbox's documented content hash: SHA-256 of every 4 MiB block, concatenated, then hashed again.
struct DropboxContentHash {
    private var digests = Data()
    private var pending = Data()
    mutating func update(_ data: Data) {
        pending.append(data)
        while pending.count >= Int(DropboxProvider.dropboxChunk) {
            let block = pending.prefix(Int(DropboxProvider.dropboxChunk))
            digests.append(contentsOf: SHA256.hash(data: block))
            pending.removeFirst(Int(DropboxProvider.dropboxChunk))
        }
    }
    /// Not mutating, so the result can be read from a captured copy after the last block was fed in.
    func finalize() -> String {
        var all = digests
        if !pending.isEmpty { all.append(contentsOf: SHA256.hash(data: pending)) }
        return UploadHasher.hex(SHA256.hash(data: all))
    }
}

extension DropboxProvider {
    func list(parent: String, onPage: (([CloudFile]) -> Void)? = nil) async throws -> [CloudFile] {
        return try await dropboxList(parent: parent, onPage: onPage)
    }

    func createFolder(name: String, parent: String) async throws -> String {
        return try await dropboxCreateFolder(name: name, parent: parent)
    }

    func contentRequest(for file: CloudFile, exportMime: String?) async throws -> URLRequest {
        // A file someone shared with this account that is not in its Dropbox has no path, only an `id:`, which
        // files/download does not reach; its shared link does (`DropboxProvider+Shared.swift` keeps it in `webURL`).
        if Self.isReceivedWithoutPath(file), let link = file.webURL {
            var request = try await request(URL(string: "https://content.dropboxapi.com/2/sharing/get_shared_link_file")!, method: "POST")
            request.setValue(Self.asciiJSON(["url": link.absoluteString]), forHTTPHeaderField: "Dropbox-API-Arg")
            return request
        }
        var request = try await request(URL(string: "https://content.dropboxapi.com/2/files/download")!, method: "POST")
        request.setValue(Self.asciiJSON(["path": dropboxPath(file.id)]), forHTTPHeaderField: "Dropbox-API-Arg")
        return request
    }

    func currentMetadata(of file: CloudFile) async throws -> CloudFile? {
        noteRevision(try await dropboxRPC("files/get_metadata", ["path": dropboxPath(file.id)], repeatable: true))
    }

    func rename(file: CloudFile, name: String) async throws {
        try await dropboxRename(file: file, name: name)
    }

    func move(file: CloudFile, to destination: String) async throws {
        try await dropboxMove(file: file, to: destination); return
    }

    func copy(file: CloudFile, to destination: String, accepted: ((URL) throws -> Void)? = nil) async throws {
        try await dropboxCopy(file: file, to: destination); return
    }

    func trash(file: CloudFile) async throws {
        try await dropboxTrash(file: file); return
    }
    func restore(file: CloudFile) async throws { try await dropboxRestore(file: file) }
    func deletePermanently(file: CloudFile) async throws { try await dropboxDeletePermanently(file: file) }

    func publicLink(for file: CloudFile) async throws -> URL {
        return try await dropboxPublicLink(for: file)
    }

    func searchPage(term: String, cursor: String? = nil, filters: SearchFilters = SearchFilters(), referenceDate: Date = Date()) async throws -> SearchPage {
        return try await dropboxSearch(term: term, cursor: cursor)
    }

    func folderTrail(id: String) async throws -> [CloudFile] {
        return dropboxTrail(id: id)
    }

    func storageQuota() async throws -> StorageQuota {
        return try await dropboxQuota()
    }
    func uploadFile(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint, save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        return try await dropboxUpload(local: local, parent: parent, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
    }
}

extension DropboxProvider {
    var requiresVerifiedLegacyCheckpoint: Bool { true }
}

extension DropboxProvider {
    func identityChange(file: CloudFile, name: String, destination: String?) throws -> RemoteIdentityChange {
        let newID: String

                newID = Self.dropboxJoin(destination.map(dropboxPath) ?? CloudSession.dropboxParent(file.id), name).lowercased()
        return RemoteIdentityChange(oldID: file.id, newID: newID, name: name, descendants: file.isFolder)
    }
}
