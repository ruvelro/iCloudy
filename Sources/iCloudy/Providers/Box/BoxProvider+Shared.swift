import Foundation

/// "Recientes" and "Compartido conmigo" on Box.
///
/// Recents are `GET /recent_items`: what the person opened, previewed or changed, newest first, each entry wrapping
/// the item. Box has no "shared with me" listing as such: an accepted collaboration puts the shared item in the
/// collaborator's own root ("All Files"), and `/collaborations` lists only the invitations still pending. So the shared
/// view is the root's items owned by someone else, which is what Box's own "Shared with me" filter shows. An item the
/// person later moved deeper into their tree is not found there.
extension BoxProvider {
    /// One page of the most recent interactions; older ones are what the folders are for.
    func boxRecents() async throws -> [CloudFile] {
        var url = URLComponents(string: "https://api.box.com/2.0/recent_items")!
        url.queryItems = [URLQueryItem(name: "fields", value: Self.boxListFields), URLQueryItem(name: "limit", value: "100")]
        let result = try await json(url.url!)
        var seen: Set<String> = []
        // Already newest first; the explorer sorts recents by date anyway.
        return (result["entries"] as? [[String: Any]] ?? []).compactMap { entry -> CloudFile? in
            guard let item = entry["item"] as? [String: Any], var file = Self.boxFile(item), seen.insert(file.id).inserted else { return nil }
            // An item without a modification date of its own is placed by when it was last touched.
            if file.modified == nil, let touched = Self.date(entry["interacted_at"] as? String) {
                file = CloudFile(id: file.id, name: file.name, mime: file.mime, size: file.size, modified: touched, webURL: file.webURL,
                                 isFolder: file.isFolder, checksum: file.checksum)
            }
            return file
        }
    }

    /// The person's own Box user id, asked once per session.
    func boxCurrentUserID() async throws -> String {
        if let boxUserID { return boxUserID }
        guard let id = try await json(URL(string: "https://api.box.com/2.0/users/me?fields=id")!)["id"] as? String else {
            throw CloudError.message(L("Box no dijo con qué usuario se ha iniciado sesión."))
        }
        boxUserID = id
        return id
    }

    /// The root's items owned by someone else, paged with a marker like any folder.
    func boxSharedWithMe(onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        let me = try await boxCurrentUserID()
        var files: [CloudFile] = []
        var marker: String?
        while true {
            var url = URLComponents(string: "https://api.box.com/2.0/folders/\(Cloud.box.rootAlias)/items")!
            url.queryItems = [URLQueryItem(name: "fields", value: Self.boxListFields + ",owned_by"), URLQueryItem(name: "limit", value: "1000"),
                              URLQueryItem(name: "usemarker", value: "true")]
                + (marker.map { [URLQueryItem(name: "marker", value: $0)] } ?? [])
            let result = try await json(url.url!)
            let entries = result["entries"] as? [[String: Any]] ?? []
            files += entries.filter { entry in
                guard let owner = (entry["owned_by"] as? [String: Any])?["id"] as? String else { return false }
                return owner != me
            }.compactMap(Self.boxFile)
            guard !entries.isEmpty, let next = result["next_marker"] as? String, !next.isEmpty, next != marker else { break }
            marker = next
            onPage?(Self.sorted(files))
        }
        return Self.sorted(files)
    }
}
