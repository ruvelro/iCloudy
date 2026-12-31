import XCTest
@testable import iCloudy

/// Change feeds: mirrors keep the remote tree between runs and bring it up to date with what the provider says
/// changed, instead of walking the whole tree. Every doubt ends in a walk, and nothing is deleted on a feed's word.
@MainActor
final class RemoteChangesTests: XCTestCase {
    private func file(_ id: String, _ name: String, size: Int64 = 1) -> CloudFile {
        CloudFile(id: id, name: name, mime: "text/plain", size: size, modified: Date(timeIntervalSince1970: 100), webURL: nil, isFolder: false)
    }
    private func folder(_ id: String, _ name: String) -> CloudFile {
        CloudFile(id: id, name: name, mime: "application/vnd.google-apps.folder", size: nil, modified: nil, webURL: nil, isFolder: true)
    }
    /// R ─ Docs (d) ─ x.txt (x), Docs/Sub (s) ─ y.txt (y); b.txt (b); node_modules (n), excluded, never looked inside.
    private func tree() -> RemoteTreeState {
        var snapshot = RemoteTree.Snapshot()
        snapshot.files = ["Docs": folder("d", "Docs"), "Docs/x.txt": file("x", "x.txt"), "Docs/Sub": folder("s", "Sub"),
                          "Docs/Sub/y.txt": file("y", "y.txt"), "b.txt": file("b", "b.txt"), "node_modules": folder("n", "node_modules")]
        snapshot.folders = ["": "R", "Docs": "d", "Docs/Sub": "s"]
        return RemoteTreeState(snapshot: snapshot, root: "R", rootIDs: ["R"], cursor: "1", walkedAt: Date())!
    }
    private var rules: SyncExclusionMatcher { SyncExclusions(patterns: ["node_modules"]).matcher(caseInsensitive: true) }
    private func apply(_ state: inout RemoteTreeState, _ changes: [RemoteChange], scope: ChangeFeedScope = .account,
                       listing: [String: [CloudFile]] = [:]) async throws -> RemoteTreeState.Outcome {
        try await state.apply(changes, scope: scope, exclusions: rules) { id in
            guard let items = listing[id] else { XCTFail("Listing \(id) was not expected"); return [] }
            return items
        }
    }

    // MARK: - Applying changes

    func testUpsertsMovesAndDeletionsLandWhereAWalkWouldPutThem() async throws {
        var state = tree()
        let outcome = try await apply(&state, [
            // A file in a folder that only arrives later in the same page.
            .upserted(file("z", "z.txt"), parents: ["new"]),
            .upserted(folder("new", "Nueva"), parents: ["R"]),
            .upserted(file("b", "c.txt", size: 9), parents: ["R"]),          // renamed and edited
            .upserted(folder("d", "Papeles"), parents: ["new"]),             // a folder moved, with all it holds
            .removed("y"),
            .upserted(file("o", "fuera.txt"), parents: ["elsewhere"]),       // outside the mirror
            .upserted(file("i", "dentro.js"), parents: ["n"]),               // inside an excluded folder
        ], listing: ["new": []])
        XCTAssertEqual(outcome, .applied)
        XCTAssertEqual(Set(state.files.keys), ["Nueva", "Nueva/z.txt", "Nueva/Papeles", "Nueva/Papeles/x.txt", "Nueva/Papeles/Sub", "c.txt", "node_modules"])
        XCTAssertEqual(state.files["c.txt"]?.size, 9)
        XCTAssertEqual(state.folders, ["": "R", "Nueva": "new", "Nueva/Papeles": "d", "Nueva/Papeles/Sub": "s"])
        let keys = state.snapshot.keys
        XCTAssertEqual(keys["Nueva/Papeles/x.txt"], "./new/d/x", "The tree keys follow the move")
    }

    func testAFolderThatEntersTheTreeIsListedAndOneThatLeavesTakesItsContents() async throws {
        var state = tree()
        // Moved in from elsewhere in the account: the feed says nothing of what it holds, so it is listed.
        let outcome = try await apply(&state, [.upserted(folder("m", "Traída"), parents: ["R"]), .upserted(folder("s", "Sub"), parents: ["elsewhere"])],
                                      listing: ["m": [file("m1", "uno.txt"), folder("m2", "Dentro")], "m2": [file("m3", "dos.txt")]])
        XCTAssertEqual(outcome, .applied)
        XCTAssertNotNil(state.files["Traída/Dentro/dos.txt"])
        XCTAssertNil(state.files["Docs/Sub"], "Moved out of the mirror")
        XCTAssertNil(state.files["Docs/Sub/y.txt"], "With what it held")
        // Renamed into an excluded name: listed no longer, its contents gone from the tree as a walk would leave them.
        _ = try await apply(&state, [.upserted(folder("d", "node_modules2"), parents: ["R"])])
        var excluding = state
        let rules = SyncExclusions(patterns: ["node_modules*"]).matcher(caseInsensitive: true)
        _ = try await excluding.apply([.upserted(folder("d", "node_modules3"), parents: ["R"])], scope: .account, exclusions: rules) { _ in [] }
        XCTAssertNotNil(excluding.files["node_modules3"])
        XCTAssertNil(excluding.files["node_modules3/x.txt"])
        XCTAssertNil(excluding.folders["node_modules3"])
    }

    func testWhatCannotBeFollowedAsksForAWalkAndLeavesTheTreeAlone() async throws {
        let original = tree()
        var state = original
        let cases: [(changes: [RemoteChange], scope: ChangeFeedScope, reason: String)] = [
            ([.upserted(file("q", "q.txt"), parents: ["unknown"])], .folder, "q has an unknown parent"),   // a folder-scoped feed knows every parent
            ([.upserted(file("q", "q.txt"), parents: ["R", "d"])], .account, "q in several folders"),
            ([.upserted(file("q", "b.txt"), parents: ["R"])], .account, "two items named b.txt"),
            ([.upserted(file("x", "x.txt"), parents: [])], .account, "x has no parent"),
            ([.upserted(file("q", "q.txt"), parents: ["R"]), .removed("R")], .account, "the mirror's folder is gone"),
        ]
        for item in cases {
            let outcome = try await apply(&state, item.changes, scope: item.scope)
            XCTAssertEqual(outcome, .walkAgain(item.reason))
            XCTAssertEqual(state, original, "Nothing of a refused page is kept")
        }
        // In an account-wide feed an unknown item with an unknown parent is just somewhere else.
        let elsewhere = try await apply(&state, [.upserted(file("q", "q.txt"), parents: ["unknown"])])
        XCTAssertEqual(elsewhere, .applied)
        XCTAssertEqual(state, original)
    }

    func testAPathAddressedFeedIgnoresWhatHappensDeepInsideAnExcludedFolder() async throws {
        // Dropbox: ids are paths, and the feed reports everything below the folder, excluded parts included.
        var snapshot = RemoteTree.Snapshot()
        snapshot.files = ["node_modules": folder("/r/node_modules", "node_modules"), "a.txt": file("/r/a.txt", "a.txt")]
        snapshot.folders = ["": "/r"]
        var state = try XCTUnwrap(RemoteTreeState(snapshot: snapshot, root: "/r", rootIDs: ["/r"], cursor: "c", walkedAt: Date()))
        let outcome = try await apply(&state, [.upserted(file("/r/node_modules/x/y.js", "y.js"), parents: ["/r/node_modules/x"]),
                                               .upserted(file("/r/b.txt", "b.txt"), parents: ["/r"])], scope: .folder)
        XCTAssertEqual(outcome, .applied)
        XCTAssertEqual(Set(state.files.keys), ["node_modules", "a.txt", "b.txt"])
    }

    func testAWalkWithTwoItemsOfOneNameKeepsNoTree() {
        var snapshot = RemoteTree.Snapshot(); snapshot.ambiguous = true
        XCTAssertNil(RemoteTreeState(snapshot: snapshot, root: "R", rootIDs: ["R"], cursor: "1", walkedAt: Date()))
    }

    // MARK: - Against the demo

    private func makeDemo() throws -> (CloudAPI, DemoStore, URL) {
        let base = try temporaryRoot("feed")
        let local = base.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let demo = try DemoStore(directory: base.appendingPathComponent("demo"))
        demo.latency = .zero; demo.reportsChanges = true
        return (CloudAPI(account: .demo, demo: demo), demo, local)
    }
    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func engine(_ api: CloudAPI, _ local: URL, _ root: String, baseline: [String: SyncEntry], state: RemoteTreeState?) -> TwoWaySyncEngine {
        let engine = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: root, baseline: baseline)
        engine.trashLocally = { try FileManager.default.removeItem(at: $0) }
        engine.remoteState = state
        return engine
    }

    func testATwoWayRunFollowsTheFeedWithoutListingAndEndsWhereAWalkWould() async throws {
        let (api, demo, local) = try makeDemo()
        let root = try demo.add(name: "Sync", parent: "root", folder: true)
        let docs = try demo.add(name: "Docs", parent: root, folder: true)
        _ = try demo.add(name: "d.txt", parent: docs, content: Data("d".utf8))
        let a = try demo.add(name: "a.txt", parent: root, content: Data("a".utf8))
        try write("local", to: local.appendingPathComponent("l.txt"))
        let first = engine(api, local, root, baseline: [:], state: nil)
        _ = try await first.run()
        let kept = try XCTUnwrap(first.remoteState, "With nothing kept, the first run walks and seeds the tree")

        // In the cloud: an edit, a new file in a subfolder, and something outside the mirror. Here: a new file.
        let staged = local.deletingLastPathComponent().appendingPathComponent("staged.txt"); try write("a editado", to: staged)
        _ = try await api.resumableUpload(local: staged, parent: root, name: "a.txt", replacing: a, checkpoint: nil, save: { _ in }, progress: { _, _ in })
        _ = try demo.add(name: "nuevo.txt", parent: docs, content: Data("nuevo".utf8))
        _ = try demo.add(name: "ajeno.txt", parent: "root", content: Data("x".utf8))
        try write("otro", to: local.appendingPathComponent("otro.txt"))
        let listings = demo.listings
        let second = engine(api, local, root, baseline: first.baseline, state: kept)
        let report = try await second.run()
        XCTAssertTrue(second.usedChanges)
        XCTAssertEqual(demo.listings, listings, "Not one folder listed, before the run nor after its upload")
        XCTAssertEqual(report.downloaded, 2); XCTAssertEqual(report.uploaded, 1)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("a.txt"), encoding: .utf8), "a editado")
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("Docs/nuevo.txt"), encoding: .utf8), "nuevo")

        // The tree the feed built is the tree a walk finds, and a walking run finds nothing left to do.
        let walked = try await RemoteTree.snapshot(api, root: root, exclusions: .none)
        let followed = try XCTUnwrap(second.remoteState)
        XCTAssertEqual(followed.files, walked.files)
        XCTAssertEqual(followed.folders, walked.folders)
        XCTAssertEqual(followed.snapshot.keys, walked.keys)
        let check = try await engine(api, local, root, baseline: second.baseline, state: nil).run()
        XCTAssertTrue(check.isEmpty, "\(check)")
    }

    func testADeletionSeenThroughTheFeedIsOnlyCarriedOutAfterAWalk() async throws {
        let (api, demo, local) = try makeDemo()
        let root = try demo.add(name: "Sync", parent: "root", folder: true)
        let gone = try demo.add(name: "borrar.txt", parent: root, content: Data("b".utf8))
        _ = try demo.add(name: "queda.txt", parent: root, content: Data("q".utf8))
        let first = engine(api, local, root, baseline: [:], state: nil)
        _ = try await first.run()
        try demo.trash(gone)
        let listings = demo.listings
        let second = engine(api, local, root, baseline: first.baseline, state: first.remoteState)
        let report = try await second.run()
        XCTAssertEqual(report.deletedLocal, 1)
        XCTAssertFalse(second.usedChanges, "The plan that deleted was made from a walk")
        XCTAssertGreaterThan(demo.listings, listings)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.appendingPathComponent("borrar.txt").path))
        XCTAssertNotNil(second.remoteState, "The walk seeds the tree again")
    }

    /// What the audit closed stays closed when the tree comes from the feed: a name that is not a file name here, or a
    /// second item with a name already taken, sends the run to a walk, which leaves those items alone.
    func testAFeedNeverBringsInANameThatIsNotAPathNorASecondItemOfOneName() async throws {
        let (api, demo, local) = try makeDemo()
        let root = try demo.add(name: "Sync", parent: "root", folder: true)
        let docs = try demo.add(name: "Docs", parent: root, folder: true)
        _ = try demo.add(name: "nota.txt", parent: docs, content: Data("nota".utf8))
        let first = engine(api, local, root, baseline: [:], state: nil)
        _ = try await first.run()
        let kept = try XCTUnwrap(first.remoteState)

        _ = try demo.add(name: "../../fuera.txt", parent: root, content: Data("x".utf8))
        _ = try demo.add(name: "Docs/colado.txt", parent: root, content: Data("x".utf8))
        _ = try demo.add(name: "bien.txt", parent: root, content: Data("ok".utf8))
        let second = engine(api, local, root, baseline: first.baseline, state: kept)
        let report = try await second.run()
        XCTAssertFalse(second.usedChanges)
        XCTAssertEqual(report.unsafeNames, 2)
        XCTAssertEqual(report.downloaded, 1)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: local.path).sorted(), ["Docs", "Docs/nota.txt", "bien.txt"])
        XCTAssertNil(second.remoteState, "A tree with such names is never kept, so each run counts them again")

        _ = try demo.add(name: "nota.txt", parent: docs, content: Data("otra, más larga".utf8))
        let third = engine(api, local, root, baseline: first.baseline, state: kept)
        let doubled = try await third.run()
        XCTAssertFalse(third.usedChanges)
        XCTAssertEqual(doubled.unsafeNames, 3)
        XCTAssertEqual(doubled.deletedLocal + doubled.deletedRemote + doubled.conflicts + doubled.uploaded, 0)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("Docs/nota.txt"), encoding: .utf8), "nota")
        XCTAssertNil(third.remoteState)
    }

    func testAResetAFeedErrorAndAnOldTreeAllWalk() async throws {
        let (api, demo, _) = try makeDemo()
        let root = try demo.add(name: "Sync", parent: "root", folder: true)
        _ = try demo.add(name: "a.txt", parent: root, content: Data("a".utf8))
        let seeded = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: nil)
        XCTAssertFalse(seeded.fromChanges)
        let state = try XCTUnwrap(seeded.state)
        let followed = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: state)
        XCTAssertTrue(followed.fromChanges, "Nothing in doubt: the feed answers")

        demo.resetChangesNext = true
        let afterReset = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: state)
        XCTAssertFalse(afterReset.fromChanges, "A reset walks")
        XCTAssertEqual(afterReset.snapshot.files.keys.sorted(), ["a.txt"])

        demo.failNext = true
        let afterError = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: state)
        XCTAssertFalse(afterError.fromChanges, "A feed that fails walks, and loses nothing")
        XCTAssertEqual(afterError.snapshot.files.keys.sorted(), ["a.txt"])

        var old = state; old.walkedAt = Date().addingTimeInterval(-2 * RemoteFeed.fullWalkInterval)
        let aged = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: old)
        XCTAssertFalse(aged.fromChanges, "Past the maximum age the tree is walked again")
        let shorter = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: state, maxAge: 0)
        XCTAssertFalse(shorter.fromChanges, "The maximum age can be set")

        var elsewhere = state; elsewhere.root = "otra"
        let moved = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: elsewhere)
        XCTAssertTrue(moved.state?.root == root, "A tree of another folder is replaced by a walk of this one")
    }

    func testThePollOfADownloadMirrorAsksOnlyForChangesAndRunsOnlyWhenThereAreSome() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("Copia")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let demo = try DemoStore(directory: root.appendingPathComponent("cloud")); demo.latency = .milliseconds(1); demo.reportsChanges = true
        let queue = TransferQueue(storeURL: root.appendingPathComponent("queue.json")); queue.retryDelay = 0.001
        queue.client = { _ in CloudAPI(account: .demo, demo: demo) }
        let manager = MirrorManager(storeURL: root.appendingPathComponent("mirrors.json"))
        manager.watching = false; manager.queue = queue
        queue.didFinish = { manager.handleFinished($0) }
        let remoteID = try demo.add(name: "Origen", parent: "root", folder: true)
        _ = try demo.add(name: "a.txt", parent: remoteID, content: Data("a".utf8))
        let remote = try XCTUnwrap(demo.list("root").first { $0.id == remoteID })
        try manager.add(local: local, account: .demo, folder: remote, path: [], mode: .download)
        try await wait { manager.mirrors.first?.lastSync != nil && manager.mirrors.first?.activeTransferID == nil }
        let id = manager.mirrors[0].id
        XCTAssertNotNil(manager.remoteTrees[id]?[MirrorManager.remoteSide], "The first run kept the tree")

        let listings = demo.listings
        var unchanged = await manager.remoteUnchanged(manager.mirrors[0])
        XCTAssertTrue(unchanged, "Nothing changed: no run")
        _ = try demo.add(name: "ajeno.txt", parent: "root", content: Data("x".utf8))
        unchanged = await manager.remoteUnchanged(manager.mirrors[0])
        XCTAssertTrue(unchanged, "A change outside the mirror is no reason to run")
        XCTAssertEqual(demo.listings, listings, "The poll listed nothing")

        _ = try demo.add(name: "b.txt", parent: remoteID, content: Data("bb".utf8))
        unchanged = await manager.remoteUnchanged(manager.mirrors[0])
        XCTAssertFalse(unchanged, "A change below the mirror runs it")
        let previous = manager.mirrors[0].lastSync
        await manager.pollRemote(id)
        try await wait { manager.mirrors[0].lastSync != previous && manager.mirrors[0].activeTransferID == nil }
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("b.txt"), encoding: .utf8), "bb")
        let followed = try XCTUnwrap(manager.remoteTrees[id]?[MirrorManager.remoteSide])
        XCTAssertNotNil(followed.files["b.txt"], "The run kept the tree with the new file in it")
        StoreWriter.shared.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: manager.remoteTreesURL(id).path), "Written to the mirror's own file")

        // Removing the mirror drops what it kept.
        manager.remove(id)
        XCTAssertNil(manager.remoteTrees[id])
    }

    // MARK: - Providers over the HTTP stub

    private func query(_ request: URLRequest) -> [String: String] {
        Dictionary((URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    func testGoogleDriveReadsItsChangesAndStartsOverOnAnUnknownToken() async throws {
        StubProtocol.handler = { request in
            let q = self.query(request)
            if request.url!.path.hasSuffix("/changes/startPageToken") {
                XCTAssertEqual(q["supportsAllDrives"], "true")
                return (200, [:], Data(#"{"startPageToken":"10"}"#.utf8))
            }
            XCTAssertEqual(q["includeRemoved"], "true"); XCTAssertEqual(q["includeItemsFromAllDrives"], "true"); XCTAssertEqual(q["supportsAllDrives"], "true")
            switch q["pageToken"] {
            case "10": return (200, [:], Data(#"{"nextPageToken":"11","changes":[{"changeType":"file","fileId":"f1","removed":false,"file":{"id":"f1","name":"a.txt","mimeType":"text/plain","size":"3","parents":["p"]}},{"changeType":"drive","driveId":"x"},{"changeType":"file","fileId":"f2","removed":true}]}"#.utf8))
            case "11": return (200, [:], Data(#"{"newStartPageToken":"12","changes":[{"changeType":"file","fileId":"f3","file":{"id":"f3","name":"b","mimeType":"text/plain","trashed":true,"parents":["p"]}}]}"#.utf8))
            default: return (404, [:], Data(#"{"error":{"code":404,"message":"Invalid pageToken"}}"#.utf8))
            }
        }
        let api = makeStubbedClient(.google)
        XCTAssertEqual(api.changeFeedScope, .account)
        let start = try await api.changeCursor(root: "p")
        XCTAssertEqual(start, "10")
        let page = try await api.changes(since: "10", root: "p")
        XCTAssertFalse(page.reset)
        XCTAssertEqual(page.cursor, "12")
        XCTAssertEqual(page.changes.map(\.id), ["f1", "f2", "f3"])
        guard case .upserted(let file, let parents) = page.changes[0] else { return XCTFail("\(page.changes[0])") }
        XCTAssertEqual(file.size, 3); XCTAssertEqual(parents, ["p"])
        XCTAssertEqual(page.changes[1], .removed("f2")); XCTAssertEqual(page.changes[2], .removed("f3"), "Binned counts as removed")
        let stale = try await api.changes(since: "viejo", root: "p")
        XCTAssertTrue(stale.reset)
    }

    func testOneDriveFollowsDeltaLinksAndResyncsOn410() async throws {
        StubProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("token=latest") { return (200, [:], Data(#"{"value":[],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/me/drive/root/delta?token=A"}"#.utf8)) }
            if url.hasSuffix("token=A") {
                return (200, [:], Data(#"{"value":[{"id":"root1","name":"root","root":{},"folder":{}},{"id":"i1","name":"a.txt","size":4,"file":{},"parentReference":{"id":"root1"}}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/drive/root/delta?token=A2"}"#.utf8))
            }
            if url.hasSuffix("token=A2") { return (200, [:], Data(#"{"value":[{"id":"i2","deleted":{},"parentReference":{"id":"root1"}}],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/me/drive/root/delta?token=B"}"#.utf8)) }
            return (410, [:], Data(#"{"error":{"code":"resyncRequired","message":"Resync"}}"#.utf8))
        }
        let api = makeStubbedClient(.microsoft)
        let start = try await api.changeCursor(root: "root")
        XCTAssertTrue(start.hasSuffix("token=A"))
        let page = try await api.changes(since: start, root: "root")
        XCTAssertEqual(page.cursor, "https://graph.microsoft.com/v1.0/me/drive/root/delta?token=B")
        XCTAssertEqual(page.changes.map(\.id), ["root1", "i1", "i2"])
        XCTAssertEqual(page.changes[2], .removed("i2"))
        guard case .upserted(_, let parents) = page.changes[1] else { return XCTFail() }
        XCTAssertEqual(parents, ["root1"])
        let gone = try await api.changes(since: "https://graph.microsoft.com/v1.0/me/drive/root/delta?token=Z", root: "root")
        XCTAssertTrue(gone.reset, "410 asks for a resync")
        let foreign = try await api.changes(since: "https://example.com/delta?token=A", root: "root")
        XCTAssertTrue(foreign.reset, "A cursor that does not point at Graph is not followed")
    }

    func testDropboxListsTheMirrorRecursivelyAndResetsWhenAsked() async throws {
        StubProtocol.handler = { request in
            let body = requestBody(request)
            switch request.url!.path {
            case "/2/files/list_folder/get_latest_cursor":
                XCTAssertTrue(body.contains(#""recursive":true"#) && body.contains(#""include_deleted":true"#) && body.contains(#""path":"\/fotos""#), body)
                return (200, [:], Data(#"{"cursor":"c1"}"#.utf8))
            default:
                if body.contains("c1") {
                    return (200, [:], Data(#"{"entries":[{".tag":"folder","name":"Viaje","path_lower":"/fotos/viaje"},{".tag":"file","name":"A.jpg","path_lower":"/fotos/viaje/a.jpg","size":5}],"cursor":"c2","has_more":true}"#.utf8))
                }
                if body.contains("c2") { return (200, [:], Data(#"{"entries":[{".tag":"deleted","name":"b.jpg","path_lower":"/fotos/b.jpg"}],"cursor":"c3","has_more":false}"#.utf8)) }
                return (409, [:], Data(#"{"error_summary":"reset/..","error":{".tag":"reset"}}"#.utf8))
            }
        }
        let api = makeStubbedClient(.dropbox)
        XCTAssertEqual(api.changeFeedScope, .folder)
        let start = try await api.changeCursor(root: "/fotos")
        XCTAssertEqual(start, "c1")
        let page = try await api.changes(since: start, root: "/fotos")
        XCTAssertEqual(page.cursor, "c3")
        XCTAssertEqual(page.changes.map(\.id), ["/fotos/viaje", "/fotos/viaje/a.jpg", "/fotos/b.jpg"])
        guard case .upserted(let photo, let parents) = page.changes[1] else { return XCTFail() }
        XCTAssertEqual(photo.name, "A.jpg"); XCTAssertEqual(parents, ["/fotos/viaje"], "The parent of a path-addressed item is its folder's path")
        XCTAssertEqual(page.changes[2], .removed("/fotos/b.jpg"))
        let reset = try await api.changes(since: "caducado", root: "/fotos")
        XCTAssertTrue(reset.reset)
    }

    func testBoxReadsItsEventsAndDoesNotTrustOneItemReportedTwoWays() async throws {
        var contradictory = false
        StubProtocol.handler = { request in
            let q = self.query(request)
            if q["stream_position"] == "now" { return (200, [:], Data(#"{"next_stream_position":1152922976252290886,"entries":[]}"#.utf8)) }
            XCTAssertEqual(q["stream_type"], "changes")
            switch q["stream_position"] {
            case "100":
                let second = contradictory ? #"{"event_type":"ITEM_TRASH","source":{"type":"file","id":"7","name":"a.txt","item_status":"trashed","parent":{"id":"0"}}}"#
                                           : #"{"event_type":"ITEM_TRASH","source":{"type":"file","id":"8","name":"b.txt","item_status":"trashed","parent":{"id":"0"}}}"#
                return (200, [:], Data(#"{"next_stream_position":"101","entries":[{"event_type":"ITEM_UPLOAD","source":{"type":"file","id":"7","name":"a.txt","size":3,"item_status":"active","parent":{"type":"folder","id":"0"}}},{"event_type":"COLLAB_INVITE","source":{"type":"collaboration","id":"c"}},{"event_type":"ITEM_CREATE","source":{"type":"web_link","id":"9","name":"Enlace","url":"https://example.com","item_status":"active","parent":{"id":"0"}}},\#(second)]}"#.utf8))
            default: return (200, [:], Data(#"{"next_stream_position":"101","entries":[]}"#.utf8))
            }
        }
        let api = makeStubbedClient(.box)
        let start = try await api.changeCursor(root: "0")
        XCTAssertEqual(start, "1152922976252290886")
        let page = try await api.changes(since: "100", root: "0")
        XCTAssertEqual(page.cursor, "101")
        XCTAssertEqual(page.changes.map(\.id), ["7", "9", "8"], "Web links are items, as in listings; collaborations are not")
        XCTAssertEqual(page.changes[2], .removed("8"))
        contradictory = true
        let doubtful = try await api.changes(since: "100", root: "0")
        XCTAssertTrue(doubtful.reset, "Box does not promise the order of its events: alive and binned at once is not followed")
    }

    func testProvidersWithoutAFeedSayNothingAndMirrorsWalk() async throws {
        XCTAssertNil(makeStubbedClient(.webdav, server: "https://dav.example.com/remote.php/dav/files/ana").changeFeedScope)
        XCTAssertNil(makeStubbedClient(.pcloud).changeFeedScope)
        let (api, demo, _) = try makeDemo()
        demo.reportsChanges = false
        let root = try demo.add(name: "Sync", parent: "root", folder: true)
        let tree = try await RemoteFeed.tree(api, root: root, exclusions: .none, state: nil)
        XCTAssertNil(tree.state, "Nothing kept without a feed")
        XCTAssertFalse(tree.fromChanges)
    }
}
