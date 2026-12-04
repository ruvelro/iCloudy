import XCTest
import CryptoKit
@testable import iCloudy

/// Provider features that let the server do the work: Nextcloud's and DASL's SEARCH, Dropbox's and Box's shared and
/// recent listings, Dropbox's single-call upload and its conditional replacement.
@MainActor
final class ServerSideFeaturesTests: XCTestCase {
    override func tearDown() { StubProtocol.handler = nil; super.tearDown() }

    private func temporaryFile(_ payload: Data) throws -> URL {
        let url = try temporaryRoot().appendingPathComponent("payload")
        try payload.write(to: url)
        return url
    }
    private func checkpoint(_ file: URL, total: Int64) throws -> UploadCheckpoint {
        UploadCheckpoint(total: total, modified: try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    }
    private static func dropboxHash(_ data: Data) -> String { var hasher = DropboxContentHash(); hasher.update(data); return hasher.finalize() }

    // MARK: - Nextcloud and DASL search

    private static let searchAnswer = """
    <?xml version="1.0"?>
    <d:multistatus xmlns:d="DAV:">
    <d:response><d:href>/nube/remote.php/dav/files/ana/Fotos/Playa%202025.jpg</d:href><d:propstat><d:prop>
    <d:displayname>Playa 2025.jpg</d:displayname><d:getcontentlength>2048</d:getcontentlength><d:getcontenttype>image/jpeg</d:getcontenttype><d:resourcetype/>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    <d:response><d:href>/nube/remote.php/dav/files/ana/Playas/</d:href><d:propstat><d:prop>
    <d:displayname>Playas</d:displayname><d:resourcetype><d:collection/></d:resourcetype>
    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    </d:multistatus>
    """

    func testNextcloudSearchesOnTheServerScopedToTheUsersFiles() async throws {
        var requests: [(method: String, path: String, body: String, type: String?)] = []
        StubProtocol.handler = { request in
            requests.append((request.httpMethod ?? "", request.url!.absoluteString, requestBody(request), request.value(forHTTPHeaderField: "Content-Type")))
            return (207, [:], Data(Self.searchAnswer.utf8))
        }
        let api = makeStubbedClient(.webdav, server: "https://nube.example.com/nube/remote.php/dav/files/ana", options: ["flavor": "nextcloud"])
        let page = try await api.searchPage(term: "playa", cursor: nil)
        XCTAssertEqual(requests.count, 1, "One request instead of a listing per folder")
        XCTAssertEqual(requests[0].method, "SEARCH")
        XCTAssertEqual(requests[0].path, "https://nube.example.com/nube/remote.php/dav/")
        XCTAssertEqual(requests[0].type, "text/xml; charset=utf-8")
        let body = requests[0].body
        XCTAssertTrue(body.contains("<d:href>/files/ana</d:href>") && body.contains("<d:depth>infinity</d:depth>"), body)
        XCTAssertTrue(body.contains("<d:like><d:prop><d:displayname/></d:prop><d:literal>%playa%</d:literal></d:like>"), body)
        XCTAssertTrue(body.contains("<d:nresults>200</d:nresults><ns:firstresult>0</ns:firstresult>"), body)
        XCTAssertEqual(page.hits.map(\.file.id), ["/Fotos/Playa 2025.jpg", "/Playas"], "Ids are paths under the account, like a listing's")
        XCTAssertEqual(page.hits.map(\.parentID), ["/Fotos", "root"])
        XCTAssertEqual(page.hits[0].file.size, 2048)
        XCTAssertTrue(page.hits[1].file.isFolder)
        XCTAssertNil(page.next, "Fewer than a page: nothing more to ask")
    }

    func testANextcloudAccountScopedToASubfolderSearchesOnlyThere() async throws {
        var body = ""
        StubProtocol.handler = { request in
            body = requestBody(request)
            return (207, [:], Data("""
            <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/remote.php/dav/files/ana/Trabajo/Informe.pdf</d:href>
            <d:propstat><d:prop><d:displayname>Informe.pdf</d:displayname><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
            """.utf8))
        }
        let api = makeStubbedClient(.webdav, server: "https://nube.example.com/remote.php/dav/files/ana/Trabajo", options: ["flavor": "nextcloud"])
        let page = try await api.searchPage(term: "inf", cursor: nil)
        XCTAssertTrue(body.contains("<d:href>/files/ana/Trabajo</d:href>"), body)
        XCTAssertEqual(page.hits.map(\.file.id), ["/Informe.pdf"])
    }

    func testAFullPageOfResultsAsksForTheNextOne() async throws {
        var bodies: [String] = []
        StubProtocol.handler = { request in
            bodies.append(requestBody(request))
            let responses = (0..<WebDAVProvider.searchPageSize).map {
                "<d:response><d:href>/remote.php/dav/files/ana/f\($0).txt</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }.joined()
            return (207, [:], Data(#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">\#(responses)</d:multistatus>"#.utf8))
        }
        let api = makeStubbedClient(.webdav, server: "https://nube.example.com/remote.php/dav/files/ana", options: ["flavor": "nextcloud"])
        let first = try await api.searchPage(term: "f", cursor: nil)
        XCTAssertEqual(first.hits.count, WebDAVProvider.searchPageSize)
        XCTAssertEqual(first.next, "dasl:200")
        _ = try await api.searchPage(term: "f", cursor: first.next)
        XCTAssertTrue(bodies[1].contains("<ns:firstresult>200</ns:firstresult>"), bodies[1])
    }

    func testARefusedSearchFallsBackToWalkingTheTreeAndIsNotAskedAgain() async throws {
        var methods: [String] = []
        StubProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            if request.httpMethod == "SEARCH" { return (501, [:], Data()) }
            return (207, [:], Data("""
            <?xml version="1.0"?><d:multistatus xmlns:d="DAV:">
            <d:response><d:href>/remote.php/dav/files/ana/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            <d:response><d:href>/remote.php/dav/files/ana/playa.jpg</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            </d:multistatus>
            """.utf8))
        }
        let api = makeStubbedClient(.webdav, server: "https://nube.example.com/remote.php/dav/files/ana", options: ["flavor": "nextcloud"])
        let page = try await api.searchPage(term: "playa", cursor: nil)
        XCTAssertEqual(methods, ["SEARCH", "PROPFIND"], "One refusal, then the walk")
        XCTAssertEqual(page.hits.map(\.file.id), ["/playa.jpg"])
        methods = []
        _ = try await api.searchPage(term: "playa", cursor: nil)
        XCTAssertEqual(methods, ["PROPFIND"], "The refusal is remembered for the session")
    }

    func testPlainWebDAVSearchesOnTheServerOnlyWhenItAnnouncesDASL() async throws {
        var methods: [String] = []
        var scope = ""
        StubProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            if request.httpMethod == "OPTIONS" { return (200, ["DASL": "<DAV:basicsearch>", "DAV": "1, 2"], Data()) }
            scope = requestBody(request)
            return (207, [:], Data("""
            <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/docs/notas.txt</d:href>
            <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
            """.utf8))
        }
        let api = makeStubbedClient(.webdav, server: "https://nas.example.com/dav")
        let page = try await api.searchPage(term: "notas", cursor: nil)
        XCTAssertEqual(methods, ["OPTIONS", "SEARCH"])
        XCTAssertTrue(scope.contains("<d:href>/dav</d:href>") && !scope.contains("firstresult"), scope)
        XCTAssertEqual(page.hits.map(\.file.id), ["/docs/notas.txt"])
        XCTAssertNil(page.next)

        methods = []
        StubProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            if request.httpMethod == "OPTIONS" { return (200, ["DAV": "1, 2"], Data()) }
            return (207, [:], Data(#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#.utf8))
        }
        let silent = makeStubbedClient(.webdav, id: "otro", server: "https://nas.example.com/dav")
        _ = try await silent.searchPage(term: "notas", cursor: nil)
        XCTAssertEqual(methods, ["OPTIONS", "PROPFIND"], "Without DASL the tree is walked, as before")
    }

    // MARK: - Dropbox: shared with me

    func testDropboxSharedWithMeListsForeignFoldersAndReceivedFiles() async throws {
        var calls: [String] = []
        StubProtocol.handler = { request in
            let path = request.url!.path
            calls.append(path)
            switch path {
            case "/2/sharing/list_folders":
                return (200, [:], Data("""
                {"entries":[{"name":"Mío","shared_folder_id":"1","path_lower":"/mío","access_type":{".tag":"owner"}},
                            {"name":"Viaje","shared_folder_id":"2","path_lower":"/viaje","access_type":{".tag":"editor"}}],"cursor":"f1"}
                """.utf8))
            case "/2/sharing/list_folders/continue":
                XCTAssertTrue(requestBody(request).contains("\"cursor\":\"f1\""))
                return (200, [:], Data(#"{"entries":[{"name":"Equipo","shared_folder_id":"3","access_type":{".tag":"viewer"},"preview_url":"https://www.dropbox.com/scl/fo/x"}]}"#.utf8))
            case "/2/sharing/list_received_files":
                return (200, [:], Data(#"{"entries":[{"id":"id:abc","name":"Contrato.pdf","time_invited":"2026-03-01T10:00:00Z"}],"cursor":"r1"}"#.utf8))
            case "/2/sharing/list_received_files/continue":
                return (200, [:], Data(#"{"entries":[{"id":"id:def","name":"Foto.jpg","path_lower":"/foto.jpg"}]}"#.utf8))
            default:
                XCTFail("Unexpected \(path)"); return (500, [:], Data())
            }
        }
        let api = makeStubbedClient(.dropbox)
        let files = try await api.list(parent: Collection.shared.rootID)
        XCTAssertEqual(calls, ["/2/sharing/list_folders", "/2/sharing/list_folders/continue", "/2/sharing/list_received_files", "/2/sharing/list_received_files/continue"])
        XCTAssertEqual(Set(files.map(\.id)), ["/viaje", "ns:3", "id:abc", "/foto.jpg"], "The folder this account owns is not shared with it")
        XCTAssertEqual(files.filter(\.isFolder).map(\.name).sorted(), ["Equipo", "Viaje"])
        XCTAssertEqual(files.first { $0.id == "id:abc" }?.mime, "application/pdf")
        do {
            _ = try await api.list(parent: "ns:3")
            XCTFail("A folder not added to the person's Dropbox has no path to list")
        } catch { XCTAssertEqual(CloudError.kind(of: error), .refused, "\(error)") }
        XCTAssertTrue(AppModel.collections(for: stubbedAccount(.dropbox)).contains(.shared))
        XCTAssertFalse(AppModel.collections(for: stubbedAccount(.dropbox)).contains(.recent), "Dropbox has no recents API")
    }

    func testAReceivedDropboxFileWithoutAPathDownloadsThroughItsSharedLink() async throws {
        var calls: [(path: String, argument: String)] = []
        StubProtocol.handler = { request in
            calls.append((request.url!.path, request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? ""))
            return (200, ["Content-Length": "4"], Data("hola".utf8))
        }
        let api = makeStubbedClient(.dropbox)
        let root = try temporaryRoot()
        let received = CloudFile(id: "id:abc", name: "Contrato.pdf", mime: "application/pdf", size: nil, modified: nil,
                                 webURL: URL(string: "https://www.dropbox.com/scl/fi/x/Contrato.pdf"), isFolder: false)
        try await api.download(file: received, to: root.appendingPathComponent("a.pdf"))
        let own = CloudFile(id: "/notas.txt", name: "notas.txt", mime: "text/plain", size: nil, modified: nil, webURL: nil, isFolder: false)
        try await api.download(file: own, to: root.appendingPathComponent("b.txt"))
        XCTAssertEqual(calls.map(\.path), ["/2/sharing/get_shared_link_file", "/2/files/download"])
        XCTAssertTrue(calls[0].argument.replacingOccurrences(of: "\\/", with: "/").contains("dropbox.com/scl/fi/x/Contrato.pdf"), calls[0].argument)
        XCTAssertTrue(calls[1].argument.replacingOccurrences(of: "\\/", with: "/").contains("/notas.txt"), calls[1].argument)
    }

    // MARK: - Dropbox: single-call uploads and conditional replacement

    func testASmallDropboxFileGoesUpInOneCallWithItsHash() async throws {
        let payload = Data((0..<5000).map { UInt8($0 % 251) })
        let file = try temporaryFile(payload)
        let expected = Self.dropboxHash(payload)
        var steps: [String] = [], argument = "", sent = Data()
        StubProtocol.handler = { request in
            steps.append(request.url!.path)
            argument = request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? ""
            sent = requestData(request)
            return (200, [:], Data(#"{"name":"dato.bin","path_lower":"/destino/dato.bin","rev":"0a1","content_hash":"\#(expected)"}"#.utf8))
        }
        let api = makeStubbedClient(.dropbox)
        var saved: [UploadCheckpoint] = []
        let receipt = try await api.resumableUpload(local: file, parent: "/destino", name: "dato.bin", replacing: nil,
                                                    checkpoint: try checkpoint(file, total: Int64(payload.count)), save: { saved.append($0) }, progress: { _, _ in })
        XCTAssertEqual(steps, ["/2/files/upload"], "One request instead of start, append and finish")
        XCTAssertTrue(argument.contains("\"mode\":\"add\"") && argument.contains("\"content_hash\":\"\(expected)\""), argument)
        XCTAssertTrue(argument.contains("\"path\":\"\\/destino\\/dato.bin\""), argument)
        XCTAssertEqual(sent, payload, "The body is the file itself")
        XCTAssertEqual(receipt.verification, .verified)
        XCTAssertEqual(receipt.remoteID, "/destino/dato.bin")
        XCTAssertEqual(saved.last?.complete, true)
        XCTAssertNil(saved.last?.sessionID)
    }

    func testABigDropboxFileStillUsesASession() async throws {
        let payload = Data(repeating: 3, count: 64)
        let file = try temporaryFile(payload)
        var steps: [String] = []
        StubProtocol.handler = { request in
            steps.append(request.url!.path)
            if request.url!.path.hasSuffix("start") { return (200, [:], Data(#"{"session_id":"s1"}"#.utf8)) }
            if request.url!.path.hasSuffix("append_v2") { return (200, [:], Data()) }
            return (200, [:], Data(#"{"path_lower":"/x","content_hash":"\#(Self.dropboxHash(payload))"}"#.utf8))
        }
        let api = makeStubbedClient(.dropbox)
        (api.provider as! DropboxProvider).simpleUploadLimit = 64
        _ = try await api.resumableUpload(local: file, parent: "/", name: "x", replacing: nil, checkpoint: try checkpoint(file, total: 64), save: { _ in }, progress: { _, _ in })
        XCTAssertEqual(steps, ["/2/files/upload_session/start", "/2/files/upload_session/append_v2", "/2/files/upload_session/finish"])
        XCTAssertEqual(DropboxProvider.dropboxSimpleUploadLimit, 150_000_000)
    }

    func testReplacingAListedFileIsConditionalOnItsRevisionAndAConflictIsReported() async throws {
        let payload = Data("versión nueva".utf8)
        let file = try temporaryFile(payload)
        var arguments: [String] = []
        StubProtocol.handler = { request in
            if request.url!.path == "/2/files/list_folder" {
                return (200, [:], Data(#"{"entries":[{".tag":"file","name":"Nota.txt","path_lower":"/docs/nota.txt","rev":"015abc","size":3}],"has_more":false}"#.utf8))
            }
            arguments.append(request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? "")
            return (409, [:], Data(#"{"error_summary":"path/conflict/file/..","error":{".tag":"path","reason":{".tag":"conflict","conflict":{".tag":"file"}}}}"#.utf8))
        }
        let api = makeStubbedClient(.dropbox)
        _ = try await api.list(parent: "/docs")
        do {
            _ = try await api.resumableUpload(local: file, parent: "/docs", name: "Nota.txt", replacing: "/docs/nota.txt",
                                              checkpoint: try checkpoint(file, total: Int64(payload.count)), save: { _ in }, progress: { _, _ in })
            XCTFail("A file changed elsewhere must not be overwritten")
        } catch {
            XCTAssertEqual(CloudError.kind(of: error), .conflict, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("ha cambiado en Dropbox"), error.localizedDescription)
        }
        XCTAssertTrue(arguments[0].contains("\"update\":\"015abc\"") && arguments[0].contains("\".tag\":\"update\""), arguments[0])
        XCTAssertFalse(arguments[0].contains("overwrite"))
        XCTAssertNil((api.provider as! DropboxProvider).knownRevisions["/docs/nota.txt"], "The stale revision is forgotten")
    }

    func testReplacingAFileWhoseRevisionIsUnknownOverwritesAndRemembersTheNewOne() async throws {
        let payload = Data("x".utf8)
        let file = try temporaryFile(payload)
        var argument = ""
        StubProtocol.handler = { request in
            argument = request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? ""
            return (200, [:], Data(#"{"name":"a","path_lower":"/a","rev":"0bb","content_hash":"\#(Self.dropboxHash(payload))"}"#.utf8))
        }
        let api = makeStubbedClient(.dropbox)
        _ = try await api.resumableUpload(local: file, parent: "/", name: "a", replacing: "/a", checkpoint: try checkpoint(file, total: 1), save: { _ in }, progress: { _, _ in })
        XCTAssertTrue(argument.contains("\"mode\":\"overwrite\""), argument)
        XCTAssertEqual((api.provider as! DropboxProvider).knownRevisions["/a"], "0bb", "The next replacement is conditional on what was just written")
    }

    // MARK: - Box: recents and shared with me

    func testBoxRecentsComeFromRecentItems() async throws {
        var asked: URL?
        StubProtocol.handler = { request in
            asked = request.url
            return (200, [:], Data("""
            {"entries":[{"type":"recent_item","interaction_type":"item_preview","interacted_at":"2026-11-30T10:00:00-08:00",
                         "item":{"type":"file","id":"7","name":"Plan.docx","size":10,"modified_at":"2026-11-29T09:00:00-08:00","sha1":"aa"}},
                        {"type":"recent_item","interacted_at":"2026-11-28T10:00:00-08:00","item":{"type":"file","id":"8","name":"Viejo.txt"}},
                        {"type":"recent_item","item":{"type":"file","id":"7","name":"Plan.docx"}}],"limit":100,"next_marker":"m"}
            """.utf8))
        }
        let files = try await makeStubbedClient(.box).list(parent: Collection.recent.rootID)
        XCTAssertEqual(asked?.path, "/2.0/recent_items")
        XCTAssertEqual(URLComponents(url: asked!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "fields" }?.value, BoxProvider.boxListFields)
        XCTAssertEqual(files.map(\.id), ["7", "8"], "Each item once")
        XCTAssertNotNil(files[1].modified, "An item without its own date takes the interaction's")
        XCTAssertTrue(AppModel.collections(for: stubbedAccount(.box)).contains(.recent))
    }

    func testBoxSharedWithMeIsTheRootsItemsOwnedBySomeoneElse() async throws {
        var paths: [String] = []
        StubProtocol.handler = { request in
            paths.append(request.url!.path)
            if request.url!.path == "/2.0/users/me" { return (200, [:], Data(#"{"type":"user","id":"100"}"#.utf8)) }
            XCTAssertTrue(request.url!.query!.contains("owned_by"))
            return (200, [:], Data("""
            {"entries":[{"type":"folder","id":"1","name":"Mía","owned_by":{"type":"user","id":"100"}},
                        {"type":"folder","id":"2","name":"De Luis","owned_by":{"type":"user","id":"200"}},
                        {"type":"file","id":"3","name":"Presupuesto.xlsx","owned_by":{"type":"user","id":"300"}}]}
            """.utf8))
        }
        let api = makeStubbedClient(.box)
        let files = try await api.list(parent: Collection.shared.rootID)
        XCTAssertEqual(paths, ["/2.0/users/me", "/2.0/folders/0/items"])
        XCTAssertEqual(files.map(\.id), ["2", "3"])
        _ = try await api.list(parent: Collection.shared.rootID)
        XCTAssertEqual(paths.filter { $0 == "/2.0/users/me" }.count, 1, "Who the user is is asked once per session")
    }
}
