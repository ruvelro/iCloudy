import XCTest
@testable import iCloudy

/// The ways a sync could lose files that the audit of 4 December 2026 found, one test each: a folder that cannot be
/// read taken for deleted, names that differ only in case, an edit saved during a run, a removed mirror that kept
/// running, the queue sweeping a cloud pair's staging folder, and a failing verification retried every second.
@MainActor
final class SyncDataLossTests: XCTestCase {
    private func stamp(_ size: Int64, _ t: TimeInterval = 100) -> FileStamp { FileStamp(size: size, modified: Date(timeIntervalSince1970: t)) }
    private func remote(_ id: String, name: String? = nil, size: Int64 = 1, t: TimeInterval = 100, folder: Bool = false) -> CloudFile {
        CloudFile(id: id, name: name ?? String(id.split(separator: "/").last ?? "x"), mime: folder ? "application/vnd.google-apps.folder" : "text/plain",
                  size: folder ? nil : size, modified: folder ? nil : Date(timeIntervalSince1970: t), webURL: nil, isFolder: folder)
    }
    private func agreed(_ local: FileStamp, _ file: CloudFile) -> SyncEntry {
        SyncEntry(local: local, remoteID: file.id, remoteSize: file.size, remoteModified: file.modified, isFolder: false)
    }
    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // MARK: - An unreadable folder is not a deleted one

    func testAFolderThatCannotBeReadFailsTheScanInsteadOfLookingDeleted() throws {
        let root = try temporaryRoot()
        try write("a", to: root.appendingPathComponent("a.txt"))
        let locked = root.appendingPathComponent("Privado")
        try write("secreto", to: locked.appendingPathComponent("b.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        guard (try? FileManager.default.contentsOfDirectory(atPath: locked.path)) == nil else { throw XCTSkip("Running with permission to read anything") }

        XCTAssertThrowsError(try MirrorPlanner.scan(root, exclusions: .none)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Privado"), error.localizedDescription)
        }
        // Readable again, the same folder scans whole.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        XCTAssertEqual(Set(try MirrorPlanner.scan(root, exclusions: .none).stamps.keys), ["a.txt", "Privado", "Privado/b.txt"])
    }

    func testATwoWayRunOverAnUnreadableFolderTouchesNothingInTheCloud() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        try write("dentro", to: local.appendingPathComponent("Carpeta/b.txt"))
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        let first = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:])
        _ = try await first.run()
        let folder = local.appendingPathComponent("Carpeta")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        guard (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == nil else { throw XCTSkip("Running with permission to read anything") }

        let second = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: first.baseline)
        do { _ = try await second.run(); XCTFail("The run must stop") } catch {}
        let names = try await api.list(parent: remoteRoot).map(\.name)
        XCTAssertEqual(names, ["Carpeta"], "Nothing deleted in the cloud")
        XCTAssertTrue(try demo.list(Collection.trash.rootID).isEmpty)
    }

    // MARK: - Names that differ only in case

    func testNamesThatDifferOnlyInCaseAreLeftAloneOnBothSides() throws {
        // Two files in a case-sensitive cloud that the Mac's disk would make one.
        let upper = remote("U", name: "Foo.txt"), lower = remote("L", name: "foo.txt", size: 2)
        let plan = try TwoWayPlanner.plan(local: [:], remote: ["Foo.txt": upper, "foo.txt": lower, "otro.txt": remote("O")], baseline: [:])
        XCTAssertEqual(plan, [.download("otro.txt", remote("O"))])

        // Synced before, then a second spelling appears in the cloud: nothing is downloaded over the first and,
        // the next time round, nothing is deleted.
        let baseline = ["foo.txt": agreed(stamp(2), lower)]
        let later = try TwoWayPlanner.plan(local: ["foo.txt": stamp(2)], remote: ["Foo.txt": upper, "foo.txt": lower], baseline: baseline)
        XCTAssertTrue(later.isEmpty, "\(later)")
        let afterOverwrite = try TwoWayPlanner.plan(local: ["Foo.txt": stamp(1, 300)], remote: ["Foo.txt": upper, "foo.txt": lower], baseline: baseline)
        XCTAssertTrue(afterOverwrite.isEmpty, "Never a deleteRemote of the spelling the disk no longer shows: \(afterOverwrite)")

        // A rename that only changes case, here and there: neither the upload nor the deletion it would mean.
        let renamed = try TwoWayPlanner.plan(local: ["Foo.txt": stamp(2)], remote: ["foo.txt": lower], baseline: baseline)
        XCTAssertTrue(renamed.isEmpty, "\(renamed)")

        // Folders: everything below two spellings of one folder waits too.
        let folders = try TwoWayPlanner.plan(local: ["Fotos": stamp(-1, 0), "Fotos/a.jpg": stamp(1)],
                                             remote: ["fotos": remote("F", folder: true), "fotos/b.jpg": remote("F/b")], baseline: [:])
        XCTAssertTrue(folders.isEmpty, "\(folders)")
        XCTAssertEqual(TwoWayPlanner.caseCollisions(local: ["Fotos": stamp(-1, 0)], remote: ["fotos": remote("F", folder: true)]), ["Fotos", "fotos"])
    }

    func testUnicodeFormsOfOneNameAreNotACollision() {
        let composed = "Canci\u{F3}n.txt", decomposed = "Cancio\u{301}n.txt"
        XCTAssertTrue(TwoWayPlanner.caseCollisions(local: [decomposed: stamp(1)], remote: [composed: remote("c")]).isEmpty,
                      "NFC in the cloud and NFD on the Mac are the same file, not two")
    }

    func testTheEngineReportsWhatItLeftAloneForCase() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        _ = try demo.add(name: "Foo.txt", parent: remoteRoot, content: Data("uno".utf8))
        _ = try demo.add(name: "foo.txt", parent: remoteRoot, content: Data("dos".utf8))
        let report = try await TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:]).run()
        XCTAssertEqual(report.caseClashes, 2)
        XCTAssertEqual(report.downloaded, 0)
        XCTAssertTrue(report.summary.contains("2"), report.summary)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: local.path).isEmpty)
    }

    // MARK: - An edit saved during a run

    func testAnEditSavedDuringTheRunIsNotOverwrittenByTheDownload() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        try write("v1", to: local.appendingPathComponent("nota.txt"))
        let first = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:])
        _ = try await first.run()

        // The cloud's copy changes, so the next plan downloads it...
        let listed = try await api.list(parent: remoteRoot)
        let staged = root.appendingPathComponent("staged.txt"); try write("v2 de la nube", to: staged)
        _ = try await api.resumableUpload(local: staged, parent: remoteRoot, name: "nota.txt", replacing: try XCTUnwrap(listed.first).id,
                                          checkpoint: nil, save: { _ in }, progress: { _, _ in })
        // ...and the person saves their own edit while the bytes are coming down.
        let second = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: first.baseline)
        second.willReplace = { target in try Data("mi edición, más larga".utf8).write(to: target) }
        let report = try await second.run()
        XCTAssertEqual(report.downloaded, 0)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("nota.txt"), encoding: .utf8), "mi edición, más larga")
        XCTAssertEqual(second.baseline["nota.txt"], first.baseline["nota.txt"], "The baseline does not pretend the download happened")

        // The next run sees both sides changed and keeps both.
        let third = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: second.baseline)
        let after = try await third.run()
        XCTAssertEqual(after.conflicts, 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: local.path)
        let copy = try XCTUnwrap(names.first { $0.contains("conflicto") })
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent(copy), encoding: .utf8), "mi edición, más larga")
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("nota.txt"), encoding: .utf8), "v2 de la nube")
    }

    // MARK: - A removed mirror stops

    func testARemovedMirrorStopsItsRunningSync() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        for i in 0..<40 { try write("f\(i)", to: local.appendingPathComponent("f\(i).txt")) }
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .milliseconds(15)
        let queue = TransferQueue(storeURL: root.appendingPathComponent("queue.json")); queue.retryDelay = 0.001
        queue.client = { _ in CloudAPI(account: .demo, demo: demo) }
        let manager = MirrorManager(storeURL: root.appendingPathComponent("mirrors.json"))
        manager.watching = false; manager.queue = queue
        manager.accountLookup = { _ in .demo }
        let folderID = try demo.add(name: "Destino", parent: "root", folder: true)
        let folder = try XCTUnwrap(demo.list("root").first { $0.id == folderID })
        try manager.add(local: local, account: .demo, folder: folder, path: [], mode: .twoWay)
        let id = try XCTUnwrap(manager.mirrors.first?.id)
        try await wait(until: { (try? demo.list(folderID).count) ?? 0 >= 2 }, "The run has started uploading")
        XCTAssertFalse(manager.shouldStopRun(id))

        manager.remove(id)
        XCTAssertTrue(manager.shouldStopRun(id), "A mirror that is gone stops at the next step")
        try await Task.sleep(for: .milliseconds(150))
        let settled = try demo.list(folderID).count
        try await assertStays({ (try? demo.list(folderID).count) == settled }, for: .milliseconds(300), "Nothing more goes up")
        XCTAssertLessThan(settled, 40)
    }

    // MARK: - The queue's sweep and a cloud pair

    func testTheQueuesSweepLeavesACloudPairsStagingFolderAlone() throws {
        let root = try temporaryRoot()
        let queue = TransferQueue(storeURL: root.appendingPathComponent("queue.json"))
        queue.scratchRoot = root.appendingPathComponent("scratch")
        let pair = queue.scratchRoot.appendingPathComponent(TransferQueue.pairScratchPrefix + UUID().uuidString)
        let leftover = queue.scratchRoot.appendingPathComponent(UUID().uuidString)
        try write("en tránsito", to: pair.appendingPathComponent("staged"))
        try write("de un cierre inesperado", to: leftover.appendingPathComponent("staged"))
        queue.cleanScratch(); TransferQueue.waitForScratchCleanup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: pair.appendingPathComponent("staged").path), "A pair in the middle of a copy keeps its bytes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path), "A job's leftover still goes")
    }

    // MARK: - A failing verification waits

    func testAFailedVerificationWaitsBeforeTryingAgain() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("Carpeta")
        try write("a", to: local.appendingPathComponent("a.txt"))
        let demo = try DemoStore(directory: root.appendingPathComponent("cloud")); demo.latency = .milliseconds(1)
        let queue = TransferQueue(storeURL: root.appendingPathComponent("queue.json")); queue.retryDelay = 0.001
        queue.client = { _ in CloudAPI(account: .demo, demo: demo) }
        let manager = MirrorManager(storeURL: root.appendingPathComponent("mirrors.json"))
        manager.watching = false; manager.queue = queue
        queue.didFinish = { manager.handleFinished($0) }
        let folderID = try demo.add(name: "Destino", parent: "root", folder: true)
        try manager.add(local: local, account: .demo, folder: try XCTUnwrap(demo.list("root").first { $0.id == folderID }), path: [])
        let id = manager.mirrors[0].id
        manager.setOptions(MirrorOptions(verifyEvery: 86_400), for: id)
        try await wait(until: { manager.mirrors[0].lastSync != nil && manager.mirrors[0].activeTransferID == nil })

        // The account is signed out: the pass cannot run.
        queue.client = { _ in throw CloudError.message("Sesión caducada") }
        let now = Date()
        manager.tick(now: now)
        try await wait(until: { manager.mirrors[0].lastVerification?.hasPrefix("No se pudo verificar") == true && !manager.verifying.contains(id) })
        XCTAssertNil(manager.mirrors[0].lastVerified, "Nothing was verified")
        let next = try XCTUnwrap(manager.nextScheduled(now: now))
        XCTAssertEqual(next, now.addingTimeInterval(MirrorManager.verificationRetry), "An hour later, not a second")

        // Signed in again and due: it runs, and the failure is forgotten.
        queue.client = { _ in CloudAPI(account: .demo, demo: demo) }
        manager.tick(now: next)
        try await wait(until: { manager.mirrors[0].lastVerified != nil })
        XCTAssertNil(manager.verificationFailures[id])
        withExtendedLifetime(queue) {}
    }
}
