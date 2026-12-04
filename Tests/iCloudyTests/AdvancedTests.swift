import XCTest
@testable import iCloudy

/// The "advanced" providers: accounts scoped to a Google shared drive or a SharePoint library, and Nextcloud's own
/// sharing API on top of WebDAV. None of them is a new protocol; each is a narrow change to requests already covered
/// elsewhere, so what matters here is that the change reaches every call and never leaks into ordinary accounts.
@MainActor
final class AdvancedTests: XCTestCase {
    private func account(_ cloud: Cloud, options: [String: String] = [:]) -> Account {
        Account(id: "cuenta", cloud: cloud, name: "Ana", email: "ana@ejemplo.com", clientID: "id", clientSecret: nil,
                serverURL: "https://nube.ejemplo.com/remote.php/dav/files/ana", bookmark: nil, options: options)
    }

    func testAScopedAccountBorrowsTheParentCredentialInsteadOfSigningInAgain() throws {
        let parent = account(.google)
        let scoped = Account.scoped(to: "0ABCdrive", named: "Marketing", from: parent)
        XCTAssertEqual(scoped.driveID, "0ABCdrive")
        XCTAssertEqual(scoped.credentialKey, parent.id, "El token vive en la entrada del Llavero de la cuenta madre")
        XCTAssertEqual(parent.credentialKey, parent.id, "Una cuenta normal usa su propio identificador")
        XCTAssertEqual(scoped.cloud, parent.cloud)
        XCTAssertTrue(scoped.id.hasPrefix(parent.id + "/"), "El identificador deja ver de qué cuenta procede")
        XCTAssertNil(parent.driveID)
    }

    func testGoogleCallsOfAScopedAccountOptInToSharedDrives() {
        let plain = CloudAPI(account: account(.google))
        let scoped = CloudAPI(account: Account.scoped(to: "0ABCdrive", named: "Marketing", from: account(.google)))
        let base = "https://www.googleapis.com/drive/v3/files/abc?fields=id"

        // A personal account opts in as well: a folder of a shared drive can be shared with it.
        XCTAssertTrue((plain.provider as! GoogleDriveProvider).googleURL(base).absoluteString.contains("supportsAllDrives=true"))
        XCTAssertTrue((scoped.provider as! GoogleDriveProvider).googleURL(base).absoluteString.contains("supportsAllDrives=true"))
        XCTAssertTrue((scoped.provider as! GoogleDriveProvider).googleURL(base).absoluteString.contains("fields=id"), "Los parámetros originales se conservan")

        let plainScope = Dictionary(uniqueKeysWithValues: (plain.provider as! GoogleDriveProvider).googleDriveScope.map { ($0.name, $0.value) })
        XCTAssertEqual(plainScope, ["includeItemsFromAllDrives": "true", "supportsAllDrives": "true"])
        let scope = Dictionary(uniqueKeysWithValues: (scoped.provider as! GoogleDriveProvider).googleDriveScope.map { ($0.name, $0.value) })
        XCTAssertEqual(scope["corpora"], "drive")
        XCTAssertEqual(scope["driveId"], "0ABCdrive")
        XCTAssertEqual(scope["includeItemsFromAllDrives"], "true")
        XCTAssertEqual(scope["supportsAllDrives"], "true")

        // The top level of a shared drive is addressed by the drive's own id, not by the alias "root".
        XCTAssertEqual((scoped.provider as! GoogleDriveProvider).googleParent("root"), "0ABCdrive")
        XCTAssertEqual((plain.provider as! GoogleDriveProvider).googleParent("root"), "root")
        XCTAssertEqual((scoped.provider as! GoogleDriveProvider).googleParent("1xyz"), "1xyz", "Una carpeta concreta se pide igual en los dos casos")
    }

    func testMicrosoftCallsOfAScopedAccountTargetTheLibraryAndNotThePersonalDrive() {
        let plain = CloudAPI(account: account(.microsoft))
        let scoped = CloudAPI(account: Account.scoped(to: "b!raro/ID", named: "Documentos", from: account(.microsoft)))
        XCTAssertEqual((plain.provider as! OneDriveProvider).graphDrive, "https://graph.microsoft.com/v1.0/me/drive")
        XCTAssertTrue((scoped.provider as! OneDriveProvider).graphDrive.hasPrefix("https://graph.microsoft.com/v1.0/drives/"))
        XCTAssertFalse((scoped.provider as! OneDriveProvider).graphDrive.contains("/me/drive"))
        XCTAssertFalse((scoped.provider as! OneDriveProvider).graphDrive.contains("b!raro/ID"), "El identificador viaja escapado, no crudo en la ruta")
        XCTAssertTrue((scoped.provider as! OneDriveProvider).graphDrive.contains("b%21raro%2FID"))
    }

    func testEveryGoogleAndGraphCallGoesThroughTheScopedHelpers() throws {
        // A single endpoint written by hand would silently read the wrong drive, so the check is mechanical, and it
        // covers every source file: the upload and the move were once written outside the two files it looked at.
        let root = repositoryURL("Sources/iCloudy")
        let sources = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { ($0 as? URL)?.path }.filter { $0.hasSuffix(".swift") })
        XCTAssertGreaterThan(sources.count, 30)
        for path in sources {
            let text = try String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            for (number, line) in lines.enumerated() {
                let place = "\(path):\(number + 1)"
                // The helpers themselves are the one place allowed to name the unscoped endpoints.
                guard !line.contains("account.driveID") else { continue }
                // A URL built with URLComponents adds the scope when its query items are set, a few lines below. Only
                // worked out for the lines that need it: joining the rest of the file for every line took minutes.
                var scopedNearby: Bool {
                    let nearby = lines[number...].prefix { !$0.contains("try await json(") }.joined()
                    return nearby.contains("googleDriveScope") || nearby.contains("googleAllDrives")
                }

                XCTAssertFalse(line.contains("graph.microsoft.com/v1.0/me/drive"), "\(place) debería usar graphDrive")
                // `about` describes the person, not a drive; it takes no drive parameters.
                if line.contains("www.googleapis.com/drive/v3"), !line.contains("/drives?"), !line.contains("/drive/v3/about") {
                    XCTAssertTrue(line.contains("googleURL(") || scopedNearby,
                                  "\(place) debería pasar por googleURL, googleDriveScope o googleAllDrives")
                }
            }
        }
    }

    private func stubbed(_ account: Account) -> CloudAPI {
        return makeStubbedClient(account, token: "token")
    }

    func testUploadingToTheTopOfASharedDriveFilesItThereAndNotUnderMiUnidad() async throws {
        // Drive accepts the alias "root" with supportsAllDrives and files the upload in the person's own drive, so
        // a file dropped at the top of a shared drive vanished from it. The parent has to be the drive's id.
        let api = stubbed(Account.scoped(to: "0ABCdrive", named: "Marketing", from: account(.google)))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hola".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        var startBody = ""
        StubProtocol.handler = { request in
            // The session starts with a POST; the bytes follow with a PUT to the Location handed back.
            if request.httpMethod == "POST" {
                XCTAssertTrue(request.url?.query?.contains("supportsAllDrives=true") == true, request.url?.absoluteString ?? "")
                startBody = requestBody(request)
                return (200, ["Location": "https://www.googleapis.com/upload/session/1"], Data())
            }
            return (200, [:], Data(#"{"id":"nuevo","md5Checksum":"4d186321c1a7f0f354b297e8914ab240"}"#.utf8))
        }
        let checkpoint = UploadCheckpoint(total: 4, modified: try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let receipt = try await api.resumableUpload(local: source, parent: "root", name: "hola.txt", replacing: nil, checkpoint: checkpoint, save: { _ in }, progress: { _, _ in })
        XCTAssertTrue(startBody.contains(#""parents":["0ABCdrive"]"#), startBody)
        XCTAssertEqual(receipt.remoteID, "nuevo")

        // An ordinary account keeps sending the alias, which is what Drive expects there.
        StubProtocol.handler = { request in
            if request.httpMethod == "POST" { startBody = requestBody(request); return (200, ["Location": "https://www.googleapis.com/upload/session/2"], Data()) }
            return (200, [:], Data(#"{"id":"nuevo"}"#.utf8))
        }
        _ = try await stubbed(account(.google)).resumableUpload(local: source, parent: "root", name: "hola.txt", replacing: nil, checkpoint: checkpoint, save: { _ in }, progress: { _, _ in })
        XCTAssertTrue(startBody.contains(#""parents":["root"]"#), startBody)
    }

    func testSharedDrivesAreListedPastTheFirstPage() async throws {
        // Drive answers a hundred shared drives at most per page; the rest used to be dropped without a word.
        var tokens: [String?] = []
        StubProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let token = query.first { $0.name == "pageToken" }?.value
            tokens.append(token)
            XCTAssertTrue(query.first { $0.name == "fields" }?.value?.contains("nextPageToken") == true, "Sin pedirlo, Drive no lo devuelve")
            if token == nil { return (200, [:], Data(#"{"drives":[{"id":"d1","name":"Uno"}],"nextPageToken":"p2"}"#.utf8)) }
            return (200, [:], Data(#"{"drives":[{"id":"d2","name":"Dos"}]}"#.utf8))
        }
        let drives = try await stubbed(account(.google)).availableDrives()
        XCTAssertEqual(drives.map(\.id), ["d1", "d2"])
        XCTAssertEqual(tokens, [nil, "p2"])
    }

    func testMovingInsideASharedDriveOptsInOnThePatchToo() async throws {
        // The PATCH that changes the parents was the one Drive call built by hand, without supportsAllDrives, and
        // Drive answers that with 404 for anything living in a shared drive.
        let api = stubbed(Account.scoped(to: "0ABCdrive", named: "Marketing", from: account(.google)))
        var patch: URL?
        StubProtocol.handler = { request in
            if request.httpMethod == "PATCH" { patch = request.url; return (200, [:], Data(#"{"id":"f1","parents":["dest"]}"#.utf8)) }
            return (200, [:], Data(#"{"parents":["old"]}"#.utf8))
        }
        let file = CloudFile(id: "f1", name: "a.txt", mime: "text/plain", size: 1, modified: nil, webURL: nil, isFolder: false)
        try await api.move(file: file, to: "dest")
        let query = URLComponents(url: try XCTUnwrap(patch), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "supportsAllDrives" }?.value, "true", patch?.absoluteString ?? "")
        XCTAssertEqual(query.first { $0.name == "addParents" }?.value, "dest")
        XCTAssertEqual(query.first { $0.name == "removeParents" }?.value, "old")
    }

    func testSearchingAsksForOneCorpusNotTwo() async throws {
        // A scoped account once sent `corpora=user` and `corpora=drive` in the same request, which Drive rejects.
        var seen: [URL] = []
        StubProtocol.handler = { request in seen.append(request.url!); return (200, [:], Data(#"{"files":[]}"#.utf8)) }
        _ = try await stubbed(Account.scoped(to: "0ABCdrive", named: "Marketing", from: account(.google))).searchPage(term: "informe")
        _ = try await stubbed(account(.google)).searchPage(term: "informe")
        let corpora = seen.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)!.queryItems!.filter { $0.name == "corpora" }.map { $0.value ?? "" } }
        XCTAssertEqual(corpora, [["drive"], ["user"]])
    }

    func testAScopedAccountOffersNeitherPersonalListsNorABorrowedQuota() async throws {
        // "Recientes" and "Compartido conmigo" are the person's own activity, not a drive's, and Drive answers a
        // request that mixes them with a drive scope with nothing or a refusal. The quota is the same lie the other
        // way round: `about` reports the person's storage, which is not the shared drive's.
        let parent = account(.google)
        let drive = Account.scoped(to: "0ABCdrive", named: "Marketing", from: parent)
        XCTAssertTrue(parent.capabilities.recents)
        XCTAssertTrue(parent.capabilities.sharedWithMe)
        XCTAssertFalse(drive.capabilities.recents)
        XCTAssertFalse(drive.capabilities.sharedWithMe)
        // A shared drive has no personal lists, but it does have a bin of its own.
        XCTAssertEqual(AppModel.collections(for: drive), [.files, .trash], "La cabecera no ofrece lo que no existe")
        let library = Account.scoped(to: "b!lib", named: "Documentos", from: account(.microsoft))
        XCTAssertFalse(library.capabilities.recents)

        StubProtocol.handler = { _ in XCTFail("Una unidad compartida no tiene cuota que preguntar"); return (500, [:], Data()) }
        do {
            _ = try await stubbed(drive).storageQuota()
            XCTFail("Debe decir que no la informa")
        } catch { XCTAssertTrue(error.localizedDescription.contains("unidad compartida"), error.localizedDescription) }

        // A document library does have one of its own, and it is asked for on the library's endpoint.
        var asked: URL?
        StubProtocol.handler = { request in
            asked = request.url
            return (200, [:], Data(#"{"quota":{"used":10,"total":100}}"#.utf8))
        }
        let quota = try await stubbed(library).storageQuota()
        XCTAssertEqual(quota.total, 100)
        XCTAssertTrue(try XCTUnwrap(asked?.absoluteString).contains("/drives/"), asked?.absoluteString ?? "")
    }

    func testOnlyTheProvidersThatIgnoreTheLoopbackPortFallBackToAnotherOne() {
        // Google ignores the port of a loopback redirect and Box checks only scheme, host and path, so a busy 53682
        // does not block them. Microsoft and Dropbox compare the whole address, so falling back would just fail later
        // with an unregistered redirect instead of a clear message now.
        XCTAssertTrue(OAuthRequest.toleratesAnyPort(.google))
        XCTAssertTrue(OAuthRequest.toleratesAnyPort(.box))
        XCTAssertFalse(OAuthRequest.toleratesAnyPort(.microsoft))
        XCTAssertFalse(OAuthRequest.toleratesAnyPort(.dropbox))
        XCTAssertEqual(OAuthRequest.redirectURI(port: 1234), "http://127.0.0.1:1234/callback")
    }

    func testOnlyNextcloudFlavouredWebDAVOffersPublicLinks() async throws {
        XCTAssertFalse(account(.webdav).capabilities.publicLinks, "WebDAV por sí solo no sabe compartir")
        XCTAssertTrue(account(.webdav, options: ["flavor": "nextcloud"]).capabilities.publicLinks)
        XCTAssertFalse(account(.ftp, options: ["flavor": "nextcloud"]).capabilities.publicLinks, "La marca no vale para otro protocolo")

        let file = CloudFile(id: "/nota.txt", name: "nota.txt", mime: "text/plain", size: 4, modified: nil, webURL: nil, isFolder: false)
        do {
            _ = try await CloudAPI(account: account(.webdav)).publicLink(for: file)
            XCTFail("Un servidor WebDAV cualquiera debe avisar en vez de intentarlo")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no admite enlaces públicos"), error.localizedDescription)
        }
    }

    func testTheSharingEndpointSitsBesideTheWebDAVPathAndNotInsideIt() throws {
        let api = CloudAPI(account: account(.webdav, options: ["flavor": "nextcloud"]))
        let url = try (api.provider as! WebDAVProvider).nextcloudSharesURL()
        XCTAssertEqual(url.absoluteString, "https://nube.ejemplo.com/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json")

        // A Nextcloud installed in a subdirectory keeps that prefix; cutting at the host would miss it.
        var inSubdirectory = account(.webdav, options: ["flavor": "nextcloud"])
        inSubdirectory.serverURL = "https://ejemplo.com/nube/remote.php/dav/files/ana"
        let nested = try (CloudAPI(account: inSubdirectory).provider as! WebDAVProvider).nextcloudSharesURL()
        XCTAssertEqual(nested.path, "/nube/ocs/v2.php/apps/files_sharing/api/v1/shares")
    }

    func testAccountsSavedBeforeOptionsExistedStillLoad() throws {
        let old = #"{"id":"vieja","cloud":"webdav","name":"Ana","email":"ana@ejemplo.com","clientID":"id"}"#
        let account = try JSONDecoder().decode(Account.self, from: Data(old.utf8))
        XCTAssertTrue(account.options.isEmpty)
        XCTAssertNil(account.driveID)
        XCTAssertNil(account.flavor)
        XCTAssertEqual(account.credentialKey, "vieja", "Sin opciones, la credencial sigue donde estaba")

        let saved = try JSONEncoder().encode(Account.scoped(to: "0ABC", named: "Marketing", from: account))
        let restored = try JSONDecoder().decode(Account.self, from: saved)
        XCTAssertEqual(restored.driveID, "0ABC")
        XCTAssertEqual(restored.credentialKey, "vieja")
    }
}
