import Foundation
import CryptoKit

/// Box uses numeric ids and keeps files and folders on separate routes, so every call needs to know which one it is.
@MainActor
final class BoxProvider: CloudSession, CloudProvider {
    /// The signed-in user's id, which tells the items shared with them from their own (`BoxProvider+Shared.swift`).
    var boxUserID: String?
}

extension BoxProvider {
    func boxID(_ id: String) -> String { id == "root" ? Cloud.box.rootAlias : id }
    static func boxRoute(_ file: CloudFile) -> String { file.isFolder ? "folders" : "files" }
    static let boxListFields = "id,name,size,modified_at,type,shared_link,sha1"

    static func boxFile(_ value: [String: Any]) -> CloudFile? {
        guard let id = value["id"] as? String, let name = value["name"] as? String else { return nil }
        let type = value["type"] as? String
        // Web links are bookmarks, not content: expose them the same way shortcuts are elsewhere.
        if type == "web_link" {
            return CloudFile(id: id, name: name, mime: "application/vnd.google-apps.shortcut", size: nil, modified: date(value["modified_at"] as? String),
                             webURL: (value["url"] as? String).flatMap(URL.init(string:)), isFolder: false)
        }
        let folder = type == "folder"
        return CloudFile(id: id, name: name,
                         mime: folder ? "application/vnd.google-apps.folder" : mime(forName: name),
                         size: (value["size"] as? NSNumber)?.int64Value,
                         modified: date(value["modified_at"] as? String),
                         webURL: ((value["shared_link"] as? [String: Any])?["url"] as? String).flatMap(URL.init(string:)),
                         isFolder: folder,
                         checksum: (value["sha1"] as? String).flatMap { $0.isEmpty ? nil : ContentHash(algorithm: .sha1, value: $0) })
    }

    /// Paged with a marker rather than an offset: Box refuses an offset past 10 000, so a folder with more items than
    /// that was silently cut short at the ten thousandth.
    func boxList(parent: String, onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        var marker: String?
        // The trash is addressed as a folder of its own, listed flat: Box shows what was binned, not what hung below it.
        let route = parent == Collection.trash.rootID ? "folders/trash/items" : "folders/\(Self.segment(boxID(parent)))/items"
        while true {
            var url = URLComponents(string: "https://api.box.com/2.0/" + route)!
            url.queryItems = [URLQueryItem(name: "fields", value: Self.boxListFields), URLQueryItem(name: "limit", value: "1000"),
                              URLQueryItem(name: "usemarker", value: "true")]
                + (marker.map { [URLQueryItem(name: "marker", value: $0)] } ?? [])
            let result = try await json(url.url!)
            let entries = result["entries"] as? [[String: Any]] ?? []
            files += entries.compactMap(Self.boxFile)
            // A marker that comes back unchanged is a server, or a cache in front of it, repeating itself; following
            // it would grow this list until the app ran out of memory.
            guard !entries.isEmpty, let next = result["next_marker"] as? String, !next.isEmpty, next != marker else { break }
            marker = next
            onPage?(Self.sorted(files))
        }
        return Self.sorted(files)
    }

    func boxUpdate(_ file: CloudFile, body: [String: Any]) async throws -> [String: Any] {
        try await json(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))")!, method: "PUT", body: body)
    }
    func boxCopy(file: CloudFile, to destination: String) async throws {
        _ = try await json(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))/copy")!, method: "POST", body: ["parent": ["id": boxID(destination)]])
    }
    /// Box moves deleted items to its own trash, where they stay for the retention period set by the account.
    func boxTrash(file: CloudFile) async throws {
        let suffix = file.isFolder ? "?recursive=true" : ""
        var request = try await request(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))" + suffix)!, method: "DELETE")
        let (data, response) = try await send(&request)
        try HTTP.validate(response, data: data)
    }
    /// Box restores to the original parent when it still exists, and refuses otherwise; the refusal is shown as is.
    func boxRestore(file: CloudFile) async throws {
        _ = try await json(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))")!, method: "POST", body: [:])
    }
    /// Only what is already in the trash can be purged, so an item still in the tree is binned first. Both steps
    /// answer 204 without a body; a 404 on the purge means Box had already removed it.
    func boxDeletePermanently(file: CloudFile, inTrash: Bool) async throws {
        if !inTrash { try await boxTrash(file: file) }
        var request = try await request(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))/trash")!, method: "DELETE")
        let (data, response) = try await send(&request)
        do { try HTTP.validate(response, data: data) }
        catch let error as ServiceError where error.status == 404 && inTrash {}
    }
    /// Box has no single call for this: the trash is listed and purged entry by entry, stopping at the first refusal.
    func boxEmptyTrash() async throws {
        for file in try await boxList(parent: Collection.trash.rootID, onPage: nil) {
            try Task.checkCancellation()
            try await boxDeletePermanently(file: file, inTrash: true)
        }
    }
    func boxPublicLink(for file: CloudFile) async throws -> URL {
        let result = try await boxUpdate(file, body: ["shared_link": ["access": "open", "permissions": ["can_download": true]]])
        guard let url = ((result["shared_link"] as? [String: Any])?["url"] as? String).flatMap(URL.init(string:)) else {
            throw CloudError.message(L("Box no devolvió el enlace. La organización puede no permitir enlaces públicos."))
        }
        return url
    }
    func boxQuota() async throws -> StorageQuota {
        let result = try await json(URL(string: "https://api.box.com/2.0/users/me?fields=space_amount,space_used")!)
        guard let used = (result["space_used"] as? NSNumber)?.int64Value else { throw CloudError.message(L("El proveedor no ha informado del espacio utilizado.")) }
        let total = (result["space_amount"] as? NSNumber)?.int64Value
        // Box reports an enormous allocation for unlimited accounts; treat a non-positive value as unknown.
        return StorageQuota(used: used, total: (total ?? 0) > 0 ? total : nil)
    }
    /// Box stops answering its search beyond this offset, and there is no marker for it as there is for a listing.
    /// Asking past the cap returns an error instead of a page, so the results end here and say nothing more.
    static let boxSearchCap = 10_000

    func boxSearch(term: String, cursor: String?) async throws -> SearchPage {
        let offset = Int(cursor ?? "0") ?? 0
        var url = URLComponents(string: "https://api.box.com/2.0/search")!
        url.queryItems = [URLQueryItem(name: "query", value: term), URLQueryItem(name: "limit", value: "100"),
                          URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "fields", value: Self.boxListFields + ",parent")]
        let result = try await json(url.url!)
        let entries = result["entries"] as? [[String: Any]] ?? []
        let hits = entries.compactMap { value -> SearchHit? in
            guard let file = Self.boxFile(value) else { return nil }
            return SearchHit(accountID: account.id, file: file, parentID: (value["parent"] as? [String: Any])?["id"] as? String)
        }
        let total = (result["total_count"] as? NSNumber)?.intValue ?? entries.count
        let next = offset + entries.count
        return SearchPage(hits: hits, next: next < total && next < Self.boxSearchCap && !entries.isEmpty ? String(next) : nil, incomplete: next < total && (next >= Self.boxSearchCap || entries.isEmpty))
    }
    /// `path_collection` already carries every ancestor, so one request rebuilds the whole breadcrumb trail.
    func boxTrail(id: String) async throws -> [CloudFile] {
        let result = try await json(URL(string: "https://api.box.com/2.0/folders/\(Self.segment(boxID(id)))?fields=id,name,path_collection")!)
        let ancestors = ((result["path_collection"] as? [String: Any])?["entries"] as? [[String: Any]] ?? [])
            .filter { ($0["id"] as? String) != Cloud.box.rootAlias }
        var trail = ancestors.compactMap(Self.boxFile)
        if let id = result["id"] as? String, id != Cloud.box.rootAlias, let name = result["name"] as? String {
            trail.append(CloudFile(id: id, name: name, mime: "application/vnd.google-apps.folder", size: nil, modified: nil, webURL: nil, isFolder: true))
        }
        return trail
    }

    /// Box refuses upload sessions below 20 MB, so smaller files go through the single-shot multipart endpoint.
    static let boxSessionThreshold: Int64 = 20 * 1024 * 1024

    func boxUpload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                   save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let total = cursor.total
        if total < Self.boxSessionThreshold {
            return try await boxSimpleUpload(local: local, parent: parent, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
        }
        let handle = try FileHandle(forReadingFrom: local)
        defer { try? handle.close() }
        if cursor.sessionID == nil {
            let route = replacing.map { "files/\(Self.segment($0))/upload_sessions" } ?? "files/upload_sessions"
            var body: [String: Any] = ["file_size": total, "file_name": name]
            if replacing == nil { body["folder_id"] = boxID(parent) }
            let started = try await json(URL(string: "https://upload.box.com/api/2.0/" + route)!, method: "POST", body: body)
            guard let id = started["id"] as? String, let part = (started["part_size"] as? NSNumber)?.int64Value, part > 0 else {
                throw CloudError.message(L("No se pudo iniciar la sesión de subida."))
            }
            cursor.sessionID = id; cursor.chunkSize = part; cursor.parts = []
            try save(cursor)
        }
        guard let sessionID = cursor.sessionID, let partSize = cursor.chunkSize else { throw CloudError.message(L("No hay sesión de subida.")) }
        // Box requires the digest of the whole file when the session is committed, resumed or not, and it is also
        // what makes the upload verifiable. A resumed session did not see the earlier blocks leave, so it reads them
        // again from the local file, which is still here: that is cheaper than a commit Box refuses.
        var whole = Insecure.SHA1()
        if cursor.offset > 0 {
            let prefix = cursor.offset
            whole = try await blockingIO {
                var hasher = Insecure.SHA1()
                let reader = try FileHandle(forReadingFrom: local)
                defer { try? reader.close() }
                var remaining = prefix
                while remaining > 0 {
                    let piece = try reader.read(upToCount: Int(min(remaining, 4 * 1024 * 1024))) ?? Data()
                    guard !piece.isEmpty else { throw CloudError.message(L("El tamaño del origen ha cambiado.")) }
                    hasher.update(data: piece); remaining -= Int64(piece.count)
                }
                return hasher
            }
        }
        try handle.seek(toOffset: UInt64(cursor.offset))
        progress(cursor.offset, total)
        let stamp = try local.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        while cursor.offset < total {
            try cursor.sourceStamp?.validate(local)
            try Task.checkCancellation()
            // Drive and Graph check this between blocks and Box did not, so a file edited mid-upload arrived as a
            // mixture of both versions and Box's own hash check was the only thing that noticed.
            let now = try local.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard now.fileSize == stamp.fileSize, now.contentModificationDate == stamp.contentModificationDate else {
                throw CloudError.message(L("El archivo cambió durante la subida."))
            }
            let chunk = try await blockingIO { try handle.read(upToCount: Int(partSize)) ?? Data() }
            try await TransferThrottle.upload(chunk.count)
            try cursor.sourceStamp?.validate(local)
            guard !chunk.isEmpty else { throw CloudError.message(L("El tamaño del origen ha cambiado.")) }
            whole.update(data: chunk)
            var upload = try await request(URL(string: "https://upload.box.com/api/2.0/files/upload_sessions/\(Self.segment(sessionID))")!, method: "PUT")
            upload.timeoutInterval = 180
            upload.setValue("bytes \(cursor.offset)-\(cursor.offset + Int64(chunk.count) - 1)/\(total)", forHTTPHeaderField: "Content-Range")
            upload.setValue("sha=" + Data(Insecure.SHA1.hash(data: chunk)).base64EncodedString(), forHTTPHeaderField: "Digest")
            upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await sendBlock { try await self.upload(&upload, from: chunk) }
            try HTTP.validate(response, data: data)
            guard let part = (try? HTTP.json(data))?["part"] as? [String: Any],
                  let encoded = try? JSONSerialization.data(withJSONObject: part), let text = String(data: encoded, encoding: .utf8) else {
                throw CloudError.message(L("Box no confirmó el bloque enviado."))
            }
            cursor.parts.append(text)
            cursor.offset += Int64(chunk.count)
            try save(cursor); progress(cursor.offset, total)
        }
        let parts = cursor.parts.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let digest = whole.finalize()
        var commit = try await request(URL(string: "https://upload.box.com/api/2.0/files/upload_sessions/\(Self.segment(sessionID))/commit")!, method: "POST", body: ["parts": parts])
        commit.setValue("sha=" + Data(digest).base64EncodedString(), forHTTPHeaderField: "Digest")
        // Box answers 202 while it is still assembling the parts, with a Retry-After. The file exists only once it
        // answers 201, so the commit is asked again instead of returning a transfer with no file behind it.
        try cursor.sourceStamp?.validate(local)
        var committed: (Data, URLResponse)?
        for attempt in 0..<6 {
            let answer = try await send(&commit)
            committed = answer
            guard (answer.1 as? HTTPURLResponse)?.statusCode == 202 else { break }
            guard attempt < 5 else { throw CloudError.message(L("Box sigue ensamblando «\(name)» y no ha confirmado la subida. Compruébalo en su web antes de volver a subirlo.")) }
            try await Task.sleep(for: .seconds(RetryAfter.delay(announced: RetryAfter.seconds(answer.1), attempt: attempt)))
        }
        guard let (data, response) = committed else { throw CloudError.message(L("Box no confirmó la subida.")) }
        try HTTP.validate(response, data: data)
        progress(total, total)
        let entry = ((try? HTTP.json(data))?["entries"] as? [[String: Any]])?.first ?? [:]
        return try cursor.finish(remoteID: entry["id"] as? String, save: save) { try Self.boxVerify(entry, sha1: UploadHasher.hex(digest), name: name) }
    }
    /// Box stores the SHA-1 of what it kept. Only an answer that matches the bytes sent counts as verified; a stored
    /// hash on its own says the file exists, not that it is the right one.
    static func boxVerify(_ entry: [String: Any], sha1: String, name: String) throws -> UploadVerification {
        guard let stored = entry["sha1"] as? String, !stored.isEmpty else { return .unavailable }
        guard stored.lowercased() == sha1.lowercased() else {
            throw CloudError.message(L("La suma de verificación de «\(name)» no coincide con la que informa el servidor. La copia remota puede estar dañada: revísala o vuelve a subirla."))
        }
        return .verified
    }

    /// Single request with a multipart body. Bounded by `boxSessionThreshold`, so memory use stays modest.
    private func boxSimpleUpload(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint,
                                 save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        let payload = try await blockingIO { try Data(contentsOf: local) }
        try await TransferThrottle.upload(payload.count)
        try cursor.sourceStamp?.validate(local)
        let boundary = "icloudy-" + UUID().uuidString
        var attributes: [String: Any] = ["name": name]
        if replacing == nil { attributes["parent"] = ["id": boxID(parent)] }
        let json = String(data: try JSONSerialization.data(withJSONObject: attributes), encoding: .utf8) ?? "{}"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"attributes\"\r\n\r\n\(json)\r\n".utf8))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(payload)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let route = replacing.map { "files/\(Self.segment($0))/content" } ?? "files/content"
        var request = try await request(URL(string: "https://upload.box.com/api/2.0/" + route)!, method: "POST")
        request.timeoutInterval = 180
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // This endpoint takes the hash in `content-md5`, in hex, despite the name: `Digest` belongs to the session
        // endpoints and is ignored here. Box refuses the upload when it does not match what arrived.
        let sha1 = UploadHasher.hex(Insecure.SHA1.hash(data: payload))
        request.setValue(sha1, forHTTPHeaderField: "content-md5")
        let (data, response) = try await upload(&request, from: body)
        try HTTP.validate(response, data: data)
        cursor.offset = cursor.total; progress(cursor.total, cursor.total)
        let entry = ((try? HTTP.json(data))?["entries"] as? [[String: Any]])?.first ?? [:]
        return try cursor.finish(remoteID: entry["id"] as? String, save: save) { try Self.boxVerify(entry, sha1: sha1, name: name) }
    }
}

extension BoxProvider {
    func list(parent: String, onPage: (([CloudFile]) -> Void)? = nil) async throws -> [CloudFile] {
        if parent == Collection.recent.rootID { return try await boxRecents() }
        if parent == Collection.shared.rootID { return try await boxSharedWithMe(onPage: onPage) }
        return try await boxList(parent: parent, onPage: onPage)
    }

    func createFolder(name: String, parent: String) async throws -> String {
        let result: [String: Any]
        result = try await json(URL(string: "https://api.box.com/2.0/folders")!, method: "POST", body: ["name": name, "parent": ["id": boxID(parent)]])
        guard let id = result["id"] as? String else { throw CloudError.message(L("No se pudo crear la carpeta.")) }
                return id
    }

    func contentRequest(for file: CloudFile, exportMime: String?) async throws -> URLRequest {
        return try await request(URL(string: "https://api.box.com/2.0/files/\(Self.segment(file.id))/content")!)
    }

    func currentMetadata(of file: CloudFile) async throws -> CloudFile? {
        Self.boxFile(try await json(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))?fields=\(Self.boxListFields)")!))
    }

    func rename(file: CloudFile, name: String) async throws {
        _ = try await boxUpdate(file, body: ["name": name])
    }

    func move(file: CloudFile, to destination: String) async throws {
        _ = try await boxUpdate(file, body: ["parent": ["id": boxID(destination)]]); return
    }

    func copy(file: CloudFile, to destination: String, accepted: ((URL) throws -> Void)? = nil) async throws {
        try await boxCopy(file: file, to: destination); return
    }

    func trash(file: CloudFile) async throws {
        try await boxTrash(file: file); return
    }
    func restore(file: CloudFile) async throws { try await boxRestore(file: file) }
    /// Whether the item is in the trash cannot be read from its id, so it is asked; a 404 there means it was binned.
    func deletePermanently(file: CloudFile) async throws {
        let binned: Bool
        do {
            let info = try await json(URL(string: "https://api.box.com/2.0/\(Self.boxRoute(file))/\(Self.segment(file.id))?fields=item_status")!)
            binned = (info["item_status"] as? String) == "trashed"
        } catch let error as ServiceError where error.status == 404 { binned = true }
        try await boxDeletePermanently(file: file, inTrash: binned)
    }
    func emptyTrash() async throws { try await boxEmptyTrash() }

    func publicLink(for file: CloudFile) async throws -> URL {
        return try await boxPublicLink(for: file)
    }

    func searchPage(term: String, cursor: String? = nil, filters: SearchFilters = SearchFilters(), referenceDate: Date = Date()) async throws -> SearchPage {
        return try await boxSearch(term: term, cursor: cursor)
    }

    func folderTrail(id: String) async throws -> [CloudFile] {
        return try await boxTrail(id: id)
    }

    func storageQuota() async throws -> StorageQuota {
        return try await boxQuota()
    }
    func uploadFile(local: URL, parent: String, name: String, replacing: String?, cursor: inout UploadCheckpoint, save: (UploadCheckpoint) throws -> Void, progress: @escaping (Int64, Int64) -> Void) async throws -> UploadReceipt {
        return try await boxUpload(local: local, parent: parent, name: name, replacing: replacing, cursor: &cursor, save: save, progress: progress)
    }
    func abandonUploadSessions(urls: [URL], sessionIDs: [String]) async {
        for url in urls where url.scheme == "https" {
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            _ = try? await session.data(for: request, delegate: RedirectGuard.shared)
        }
        for id in sessionIDs {
            guard var request = try? await request(URL(string: "https://upload.box.com/api/2.0/files/upload_sessions/\(Self.segment(id))")!, method: "DELETE") else { continue }
            _ = try? await send(&request)
        }
    }
}

extension BoxProvider {
    var requiresVerifiedLegacyCheckpoint: Bool { true }
}
