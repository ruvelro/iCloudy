import Foundation

/// The server's own search, where it has one: WebDAV SEARCH with a DASL `basicsearch` (RFC 5323), a name `like`
/// `%term%` over the account's folder at infinite depth. One request answers what walking the tree took a listing per
/// folder to find.
///
/// Nextcloud implements it at `/remote.php/dav/`, scoped to `/files/{user}`, and pages it with `nresults` and its own
/// `firstresult`. Another server is searched only when its OPTIONS announce `DASL: <DAV:basicsearch>`, at the
/// account's own address and in one answer. A refusal (a 4xx, a 501, or something that is not a multistatus) falls
/// back to the walk of `TreeWalkSearch` and is remembered for the session; ownCloud, which answers search with a
/// REPORT of its own, ends up there.
extension WebDAVProvider {
    /// Where a SEARCH goes, the scope it names, and the path its answers are relative to once ids are made of them.
    struct SearchScope {
        let url: URL
        let href: String
        let basePath: String
        let paged: Bool
    }
    nonisolated static let searchPageSize = 200
    nonisolated static let searchCursorPrefix = "dasl:"

    func webdavSearch(term: String, cursor: String?) async throws -> SearchPage {
        if let cursor, !cursor.hasPrefix(Self.searchCursorPrefix) { return try await walkSearch(term: term, cursor: cursor) }
        let offset = cursor.flatMap { Int($0.dropFirst(Self.searchCursorPrefix.count)) } ?? 0
        guard !serverSearchRefused, let scope = try await searchScope() else { return try await walkSearch(term: term, cursor: nil) }
        do { return try await serverSearch(term: term, offset: offset, in: scope) }
        catch let error as ServiceError where cursor == nil && ((400..<500).contains(error.status) || error.status == 501) {
            serverSearchRefused = true
            return try await walkSearch(term: term, cursor: nil)
        } catch is NotMultistatus where cursor == nil {
            serverSearchRefused = true
            return try await walkSearch(term: term, cursor: nil)
        }
    }

    /// Nextcloud's scope when the account is one (and its address says whose files these are), otherwise the
    /// account's own folder on a server that announces DASL, otherwise nil.
    func searchScope() async throws -> SearchScope? {
        if account.flavor == "nextcloud", let scope = try? await nextcloudSearchScope() { return scope }
        if advertisesDASL == nil { advertisesDASL = await webdavAnnouncesDASL() }
        guard advertisesDASL == true else { return nil }
        let base = try webdavURL("root")
        let path = try webdavBase().path
        let href = URLComponents(url: base, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? base.path
        return SearchScope(url: base, href: href, basePath: path.hasSuffix("/") ? String(path.dropLast()) : path, paged: false)
    }

    /// `/files/{user}` plus the folder the account is scoped to, whether the address is the current
    /// `/remote.php/dav/files/{user}/…` or the legacy `/remote.php/webdav/…`.
    func nextcloudSearchScope() async throws -> SearchScope? {
        let path = try webdavBase().path
        let inside: [Substring]
        if let range = path.range(of: "/remote.php/dav/files/") { inside = Array(path[range.upperBound...].split(separator: "/").dropFirst()) }
        else if let range = path.range(of: "/remote.php/webdav") { inside = path[range.upperBound...].split(separator: "/") }
        else { return nil }
        let user = try await nextcloudUser()
        let files = "/files/" + user + inside.map { "/" + $0 }.joined()
        let root = try nextcloudRoot().path
        return SearchScope(url: try nextcloudURL("/remote.php/dav/"), href: files,
                           basePath: (root.hasSuffix("/") ? String(root.dropLast()) : root) + "/remote.php/dav" + files, paged: true)
    }

    /// Whether OPTIONS on the account's address lists `basicsearch` in its `DASL` header. A failure is a no.
    func webdavAnnouncesDASL() async -> Bool {
        guard let url = try? webdavURL("root"), let (_, response) = try? await webdavRequest(url, method: "OPTIONS"),
              let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "DASL") else { return false }
        return header.lowercased().contains("basicsearch")
    }

    struct NotMultistatus: Error {}

    static func searchBody(term: String, scope: SearchScope, offset: Int) -> String {
        // `%` and `_` are wildcards of `like`; a name that contains them literally is still found, along with a few more.
        let literal = S3XML.escape("%" + term + "%")
        let limit = scope.paged
            ? "<d:orderby><d:order><d:prop><d:getlastmodified/></d:prop><d:descending/></d:order></d:orderby>"
                + "<d:limit><d:nresults>\(searchPageSize)</d:nresults><ns:firstresult>\(offset)</ns:firstresult></d:limit>"
            : ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <d:searchrequest xmlns:d="DAV:" xmlns:ns="https://github.com/icewind1991/SearchDAV/ns"><d:basicsearch>
        <d:select><d:prop><d:displayname/><d:getcontentlength/><d:getlastmodified/><d:getcontenttype/><d:resourcetype/></d:prop></d:select>
        <d:from><d:scope><d:href>\(S3XML.escape(scope.href))</d:href><d:depth>infinity</d:depth></d:scope></d:from>
        <d:where><d:like><d:prop><d:displayname/></d:prop><d:literal>\(literal)</d:literal></d:like></d:where>
        \(limit)</d:basicsearch></d:searchrequest>
        """
    }

    func serverSearch(term: String, offset: Int, in scope: SearchScope) async throws -> SearchPage {
        var request = try await request(scope.url, method: "SEARCH")
        request.httpBody = Data(Self.searchBody(term: term, scope: scope, offset: offset).utf8)
        // The media type of Nextcloud's own examples; RFC 5323 accepts either XML type.
        request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await sendRetrying(&request, repeatable: true)
        try HTTP.validate(response, data: data)
        guard (response as? HTTPURLResponse)?.statusCode == 207 else { throw NotMultistatus() }
        let answered = WebDAVEntry.parse(data, basePath: scope.basePath)
        let hits = answered.filter { $0.path != "/" }.map { entry in
            let parent = CloudSession.dropboxParent(entry.path)
            return SearchHit(accountID: account.id, file: entry.file, parentID: parent.isEmpty ? "root" : parent)
        }
        let full = scope.paged && answered.count >= Self.searchPageSize
        return SearchPage(hits: hits, next: full ? Self.searchCursorPrefix + String(offset + Self.searchPageSize) : nil)
    }
}
