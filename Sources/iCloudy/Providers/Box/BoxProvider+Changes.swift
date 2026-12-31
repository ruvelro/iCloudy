import Foundation

/// Box's event stream of type `changes`, which covers the whole account. Box does not promise the order of its events
/// and may repeat them, so a page that reports one item in two different states (alive and binned, or under two names)
/// is not followed: the tree is walked instead.
extension BoxProvider {
    var changeFeedScope: ChangeFeedScope? { .account }
    static func boxPosition(_ value: Any?) -> String? { (value as? String) ?? (value as? NSNumber)?.stringValue }

    func changeCursor(root: String) async throws -> String {
        guard let position = Self.boxPosition(try await json(URL(string: "https://api.box.com/2.0/events?stream_position=now")!)["next_stream_position"]) else {
            throw CloudError.message(L("Box no devolvió el punto de partida de sus cambios."))
        }
        return position
    }

    func changes(since cursor: String, root: String) async throws -> ChangePage {
        var changes: [RemoteChange] = []
        var reported: [String: RemoteChange] = [:]
        var position = cursor
        for _ in 0..<Self.changePageLimit {
            var url = URLComponents(string: "https://api.box.com/2.0/events")!
            url.queryItems = [URLQueryItem(name: "stream_type", value: "changes"), URLQueryItem(name: "stream_position", value: position),
                              URLQueryItem(name: "limit", value: "500")]
            let result = try await json(url.url!)
            guard let next = Self.boxPosition(result["next_stream_position"]) else { return ChangePage(cursor: cursor, reset: true) }
            let entries = result["entries"] as? [[String: Any]] ?? []
            for entry in entries {
                // Web links are listed as shortcuts, so they are followed too; collaborations and the like are not items.
                guard let source = entry["source"] as? [String: Any], ["file", "folder", "web_link"].contains(source["type"] as? String ?? "") else { continue }
                guard let change = Self.boxChange(source) else { return ChangePage(cursor: cursor, reset: true) }
                if let earlier = reported[change.id], earlier != change { return ChangePage(cursor: cursor, reset: true) }
                reported[change.id] = change
                changes.append(change)
            }
            let caughtUp = entries.isEmpty || next == position
            position = next
            if caughtUp { return ChangePage(changes: changes, cursor: position) }
        }
        return ChangePage(cursor: cursor, reset: true)
    }

    /// nil for an item that cannot be read, which is never taken for a deletion.
    static func boxChange(_ source: [String: Any]) -> RemoteChange? {
        guard let id = source["id"] as? String else { return nil }
        if let status = source["item_status"] as? String, status != "active" { return .removed(id) }
        guard let file = boxFile(source) else { return nil }
        let parent = (source["parent"] as? [String: Any])?["id"] as? String
        return .upserted(file, parents: parent.map { [$0] } ?? [])
    }
}
