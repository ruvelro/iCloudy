import Foundation

/// Drive's change feed: `changes.getStartPageToken` for a cursor and `changes.list` for what changed since. It covers
/// the whole account (or the shared drive of a shared-drive account), shared-drive items included, as listings do.
extension GoogleDriveProvider {
    var changeFeedScope: ChangeFeedScope? { .account }

    /// A shared-drive account follows that drive; any other follows the person's own corpus, shared-drive items included.
    private var googleChangeDrive: [URLQueryItem] {
        account.driveID.map { [URLQueryItem(name: "driveId", value: $0)] } ?? []
    }

    func changeCursor(root: String) async throws -> String {
        var url = URLComponents(string: "https://www.googleapis.com/drive/v3/changes/startPageToken")!
        url.queryItems = googleAllDrives + googleChangeDrive
        guard let token = try await json(url.url!)["startPageToken"] as? String else {
            throw CloudError.message(L("Google Drive no devolvió el punto de partida de sus cambios."))
        }
        return token
    }

    func changes(since cursor: String, root: String) async throws -> ChangePage {
        var changes: [RemoteChange] = []
        var token = cursor
        for _ in 0..<Self.changePageLimit {
            var url = URLComponents(string: "https://www.googleapis.com/drive/v3/changes")!
            url.queryItems = [
                URLQueryItem(name: "pageToken", value: token), URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "includeRemoved", value: "true"), URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
                URLQueryItem(name: "fields", value: "nextPageToken,newStartPageToken,changes(changeType,removed,fileId,file(\(Self.googleFileFields),parents,trashed))"),
            ] + googleAllDrives + googleChangeDrive
            let result: [String: Any]
            // A token Drive no longer knows: start over.
            do { result = try await json(url.url!) }
            catch let error as ServiceError where [400, 404, 410].contains(error.status) { return ChangePage(cursor: cursor, reset: true) }
            for value in result["changes"] as? [[String: Any]] ?? [] {
                // Changes to a shared drive itself (its name, its settings) are not about any item.
                if let type = value["changeType"] as? String, type != "file" { continue }
                guard let change = Self.googleChange(value) else { return ChangePage(cursor: cursor, reset: true) }
                changes.append(change)
            }
            if let next = result["newStartPageToken"] as? String { return ChangePage(changes: changes, cursor: next) }
            guard let next = result["nextPageToken"] as? String, next != token else { return ChangePage(cursor: cursor, reset: true) }
            token = next
        }
        return ChangePage(cursor: cursor, reset: true)
    }

    /// nil for a change that cannot be read, which is never taken for a deletion.
    static func googleChange(_ value: [String: Any]) -> RemoteChange? {
        guard let id = value["fileId"] as? String else { return nil }
        if value["removed"] as? Bool == true { return .removed(id) }
        guard let file = value["file"] as? [String: Any] else { return nil }
        // Binned, or below a binned folder: listings ask for `trashed = false`, so it is gone for them too.
        if file["trashed"] as? Bool == true { return .removed(id) }
        guard let parsed = googleFile(file) else { return nil }
        return .upserted(parsed, parents: file["parents"] as? [String] ?? [])
    }
}
