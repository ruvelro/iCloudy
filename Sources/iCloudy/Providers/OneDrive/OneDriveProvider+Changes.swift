import Foundation

/// Graph's delta on the drive's root. A folder's own delta would be narrower, but OneDrive for Business and SharePoint
/// only offer it on the root, so the feed covers the whole drive and the mirror keeps what lies below its folder.
extension OneDriveProvider {
    var changeFeedScope: ChangeFeedScope? { .account }
    static let deltaSelect = "id,name,size,folder,file,remoteItem,webUrl,lastModifiedDateTime,parentReference,deleted,root"

    /// `token=latest` answers at once with a delta link for "now" and no items.
    func changeCursor(root: String) async throws -> String {
        let page = try await changes(since: "\(graphDrive)/root/delta?$select=\(Self.deltaSelect)&token=latest", root: root)
        guard !page.reset else { throw CloudError.message(L("OneDrive no devolvió el punto de partida de sus cambios.")) }
        return page.cursor
    }

    /// The cursor is Graph's own delta link, followed through its next links to the next delta link.
    func changes(since cursor: String, root: String) async throws -> ChangePage {
        var changes: [RemoteChange] = []
        var next = URL(string: cursor)
        for _ in 0..<Self.changePageLimit {
            guard let url = next, url.scheme == "https", url.host == "graph.microsoft.com" else { return ChangePage(cursor: cursor, reset: true) }
            let result: [String: Any]
            // 410: Graph lost the token and asks for a full resynchronisation.
            do { result = try await json(url) }
            catch let error as ServiceError where [404, 410].contains(error.status) { return ChangePage(cursor: cursor, reset: true) }
            for value in result["value"] as? [[String: Any]] ?? [] {
                guard let change = Self.microsoftChange(value) else { return ChangePage(cursor: cursor, reset: true) }
                changes.append(change)
            }
            if let delta = result["@odata.deltaLink"] as? String { return ChangePage(changes: changes, cursor: delta) }
            next = (result["@odata.nextLink"] as? String).flatMap(URL.init(string:))
        }
        return ChangePage(cursor: cursor, reset: true)
    }

    /// nil for an item that cannot be read, which is never taken for a deletion.
    static func microsoftChange(_ value: [String: Any]) -> RemoteChange? {
        guard let id = value["id"] as? String else { return nil }
        if value["deleted"] != nil { return .removed(id) }
        guard let file = microsoftFile(value) else { return nil }
        let parent = (value["parentReference"] as? [String: Any])?["id"] as? String
        return .upserted(file, parents: parent.map { [$0] } ?? [])
    }
}
