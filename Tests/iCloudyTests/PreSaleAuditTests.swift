import XCTest
@testable import iCloudy

/// What the audit before the first signed build found, one test each.
@MainActor
final class PreSaleAuditTests: XCTestCase {
    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // MARK: - A name from the cloud is not a path on this disk

    func testCloudNamesThatAreNotFileNamesAreNotSynced() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("a/b/local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        _ = try demo.add(name: "../../fuera.txt", parent: remoteRoot, content: Data("x".utf8))
        _ = try demo.add(name: "Informe 1/2.pdf", parent: remoteRoot, content: Data("x".utf8))
        _ = try demo.add(name: "..", parent: remoteRoot, folder: true)
        _ = try demo.add(name: "bien.txt", parent: remoteRoot, content: Data("ok".utf8))
        let engine = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:])
        let report = try await engine.run()
        XCTAssertEqual(report.downloaded, 1)
        XCTAssertEqual(report.unsafeNames, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: local.path), ["bien.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("a/fuera.txt").path))
        let left = try await api.list(parent: remoteRoot)
        XCTAssertEqual(left.count, 4, "Nothing was deleted or renamed in the cloud")
    }

    func testTwoCloudItemsWithOneNameAreLeftAloneAndTheLocalCopyStays() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        try write("mío", to: local.appendingPathComponent("nota.txt"))
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        let first = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:])
        _ = try await first.run()
        // Drive lets a second file take the same name in the same folder.
        _ = try demo.add(name: "nota.txt", parent: remoteRoot, content: Data("otro, más largo".utf8))
        let second = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: first.baseline)
        let report = try await second.run()
        XCTAssertEqual(report.unsafeNames, 1)
        XCTAssertEqual(report.downloaded + report.uploaded + report.deletedLocal + report.deletedRemote + report.conflicts, 0)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("nota.txt"), encoding: .utf8), "mío")
        let left = try await api.list(parent: remoteRoot)
        XCTAssertEqual(left.count, 2)
    }

    // MARK: - A save that was never uploaded outlives the app

    func testASavedEditThatWasNotUploadedComesBackAfterARestart() async throws {
        let root = try temporaryRoot()
        let file = CloudFile(id: "F", name: "informe.txt", mime: "text/plain", size: 2, modified: Date(timeIntervalSince1970: 100), webURL: nil, isFolder: false)
        let first = ExternalEditor(); first.root = root
        let changed = try first.begin(file: file, accountID: "cuenta", parentID: "carpeta", destination: "Docs")
        try write("v1", to: changed.localURL)
        try await first.ready(changed.id)
        let untouched = try first.begin(file: CloudFile(id: "G", name: "otro.txt", mime: "text/plain", size: 2, modified: nil, webURL: nil, isFolder: false),
                                        accountID: "cuenta", parentID: "carpeta", destination: "Docs")
        try write("v1", to: untouched.localURL)
        try await first.ready(untouched.id)
        // Saved in the other app, and then iCloudy goes away without uploading it.
        try write("v2, lo que no se puede perder", to: changed.localURL)
        await first.check(changed.id)
        XCTAssertEqual(first.unsaved.map(\.id), [changed.id])

        let second = ExternalEditor(); second.root = root
        await second.recoverLeftovers(protecting: [])
        XCTAssertEqual(second.sessions.count, 1)
        let back = try XCTUnwrap(second.sessions.first)
        XCTAssertEqual(back.state, .changed)
        XCTAssertEqual(back.file.id, "F"); XCTAssertEqual(back.parentID, "carpeta")
        XCTAssertEqual(try String(contentsOf: back.localURL, encoding: .utf8), "v2, lo que no se puede perder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: untouched.localURL.path), "A copy with nothing new is removed")
        // Discarded by the person, nothing is left behind.
        second.close(back.id)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    // MARK: - A small folder is no less lost

    func testEmptyingASmallFolderStopsAndAsksLikeALargeOne() throws {
        func file(_ n: Int) -> CloudFile {
            CloudFile(id: "f\(n)", name: "f\(n).txt", mime: "text/plain", size: 1, modified: Date(timeIntervalSince1970: 100), webURL: nil, isFolder: false)
        }
        let stamp = FileStamp(size: 1, modified: Date(timeIntervalSince1970: 100))
        var remote: [String: CloudFile] = [:], baseline: [String: SyncEntry] = [:], local: [String: FileStamp] = [:]
        for n in 0..<8 {
            remote["f\(n).txt"] = file(n); local["f\(n).txt"] = stamp
            baseline["f\(n).txt"] = SyncEntry(local: stamp, remoteID: "f\(n)", remoteSize: 1, remoteModified: Date(timeIntervalSince1970: 100), isFolder: false)
        }
        // The local folder shows up empty: an unmounted volume's mount point, or a folder made again by hand.
        XCTAssertThrowsError(try TwoWayPlanner.plan(local: [:], remote: remote, baseline: baseline)) { XCTAssertTrue($0 is MassDeletionRefused) }
        XCTAssertThrowsError(try TwoWayPlanner.plan(local: local, remote: [:], baseline: baseline)) { XCTAssertTrue($0 is MassDeletionRefused) }
        XCTAssertEqual(try TwoWayPlanner.plan(local: [:], remote: remote, baseline: baseline, allowMassDeletion: true).count, 8)
        // Deleting some of them, or the only one there is, goes through as before.
        local["f0.txt"] = nil; local["f1.txt"] = nil; local["f2.txt"] = nil
        XCTAssertEqual(try TwoWayPlanner.plan(local: local, remote: remote, baseline: baseline).count, 3)
        XCTAssertEqual(try TwoWayPlanner.plan(local: [:], remote: ["f0.txt": file(0)], baseline: ["f0.txt": baseline["f0.txt"]!]).count, 1)
        XCTAssertThrowsError(try ExactMirrorPlanner.checkMassDeletion(4, of: 4, side: "x", allowed: false))
        XCTAssertNoThrow(try ExactMirrorPlanner.checkMassDeletion(4, of: 9, side: "x", allowed: false))
    }
}
