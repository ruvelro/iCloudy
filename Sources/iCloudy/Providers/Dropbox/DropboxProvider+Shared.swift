import Foundation

/// "Compartido conmigo" on Dropbox: the folders other people share with this account (`sharing/list_folders`) and the
/// files shared with it one by one (`sharing/list_received_files`), each paged with its own `continue`.
///
/// A shared folder the person has added to their Dropbox ("mounted") has a path like any other and opens as usual. One
/// that is not added has no path at all: it is listed under `ns:` and its shared-folder id, and opening it explains
/// that it has to be added first, which iCloudy does not do on its own because it changes the account. The same goes
/// for a received file: with a path when it lives in the person's Dropbox, by its `id:` otherwise.
///
/// Dropbox has no "recent files" call in its public API (the list on dropbox.com is the web client's own), so
/// `recents` stays off for it.
extension DropboxProvider {
    /// The id prefix of a shared folder that is not in the person's Dropbox.
    static let unmountedPrefix = "ns:"

    static func dropboxSharedFolder(_ value: [String: Any]) -> CloudFile? {
        guard let name = value["name"] as? String else { return nil }
        // Folders this account owns and shares with others are its own, not shared with it.
        if (value["access_type"] as? [String: Any])?[".tag"] as? String == "owner" { return nil }
        let id: String
        if let path = value["path_lower"] as? String { id = path }
        else if let shared = value["shared_folder_id"] as? String { id = unmountedPrefix + shared }
        else { return nil }
        return CloudFile(id: id, name: name, mime: "application/vnd.google-apps.folder", size: nil,
                         modified: date(value["time_invited"] as? String),
                         webURL: (value["preview_url"] as? String).flatMap(URL.init(string:)), isFolder: true)
    }
    /// A received file listed by its `id:` because it has no place in this account's Dropbox; only its shared link
    /// downloads it. Files of the account's own tree are listed by path and carry no link.
    static func isReceivedWithoutPath(_ file: CloudFile) -> Bool { !file.isFolder && file.id.hasPrefix("id:") && file.webURL != nil }
    static func dropboxReceivedFile(_ value: [String: Any]) -> CloudFile? {
        guard let name = value["name"] as? String, let id = value["path_lower"] as? String ?? value["id"] as? String else { return nil }
        return CloudFile(id: id, name: name, mime: mime(forName: name), size: nil,
                         modified: date(value["time_invited"] as? String),
                         webURL: (value["preview_url"] as? String).flatMap(URL.init(string:)), isFolder: false)
    }

    /// Both listings, folders first. Each answer carries a `cursor` only while there is more to read.
    func dropboxSharedWithMe(onPage: (([CloudFile]) -> Void)?) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        try await Pagination.follow(first: try await dropboxRPC("sharing/list_folders", ["limit": 1000], repeatable: true),
                                    cursor: { $0["cursor"] as? String },
                                    next: { try await self.dropboxRPC("sharing/list_folders/continue", ["cursor": $0], repeatable: true) },
                                    each: { files += ($0["entries"] as? [[String: Any]] ?? []).compactMap(Self.dropboxSharedFolder) },
                                    between: { onPage?(Self.sorted(files)) })
        onPage?(Self.sorted(files))
        try await Pagination.follow(first: try await dropboxRPC("sharing/list_received_files", ["limit": 300], repeatable: true),
                                    cursor: { $0["cursor"] as? String },
                                    next: { try await self.dropboxRPC("sharing/list_received_files/continue", ["cursor": $0], repeatable: true) },
                                    each: { files += ($0["entries"] as? [[String: Any]] ?? []).compactMap(Self.dropboxReceivedFile) },
                                    between: { onPage?(Self.sorted(files)) })
        // A received file that sits inside a shared folder already listed shows up once.
        var seen: Set<String> = []
        return Self.sorted(files.filter { seen.insert($0.id).inserted })
    }

    /// Opening a shared folder that is not in the person's Dropbox.
    static func refuseUnmounted(_ id: String) throws {
        guard id.hasPrefix(unmountedPrefix) else { return }
        throw CloudError.refused(L("Esta carpeta compartida no está añadida a tu Dropbox. Añádela desde dropbox.com para abrirla en iCloudy."))
    }
}
