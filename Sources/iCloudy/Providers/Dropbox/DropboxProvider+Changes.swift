import Foundation

/// Dropbox's feed is a recursive `list_folder` of the mirror's folder with deleted entries, followed by
/// `list_folder/continue`. It covers that folder only. Ids are paths, so a parent is the path without its last part,
/// and a move arrives as the deletion of the old paths and a new entry for every item under the new one.
extension DropboxProvider {
    var changeFeedScope: ChangeFeedScope? { .folder }

    func changeCursor(root: String) async throws -> String {
        let result = try await dropboxRPC("files/list_folder/get_latest_cursor",
                                          ["path": dropboxPath(root), "recursive": true, "include_deleted": true], repeatable: true)
        guard let cursor = result["cursor"] as? String else { throw CloudError.message(L("Dropbox no devolvió el punto de partida de sus cambios.")) }
        return cursor
    }

    func changes(since cursor: String, root: String) async throws -> ChangePage {
        var changes: [RemoteChange] = []
        var current = cursor
        for _ in 0..<Self.changePageLimit {
            let page: [String: Any]
            // `reset`: Dropbox asks for the folder to be listed again from the start.
            do { page = try await dropboxRPC("files/list_folder/continue", ["cursor": current], repeatable: true) }
            catch let error as ServiceError where error.status == 409 && (error.code ?? "").hasPrefix("reset") { return ChangePage(cursor: cursor, reset: true) }
            for entry in page["entries"] as? [[String: Any]] ?? [] {
                guard let change = Self.dropboxChange(entry) else { return ChangePage(cursor: cursor, reset: true) }
                changes.append(change)
            }
            guard let next = page["cursor"] as? String else { return ChangePage(cursor: cursor, reset: true) }
            current = next
            if page["has_more"] as? Bool != true { return ChangePage(changes: changes, cursor: current) }
        }
        return ChangePage(cursor: cursor, reset: true)
    }

    /// nil for an entry that cannot be read, which is never taken for a deletion.
    static func dropboxChange(_ value: [String: Any]) -> RemoteChange? {
        guard let path = value["path_lower"] as? String else { return nil }
        if value[".tag"] as? String == "deleted" { return .removed(path) }
        guard let file = dropboxFile(value) else { return nil }
        return .upserted(file, parents: [RemoteTreeState.parent(of: path)])
    }
}
