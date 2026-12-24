import XCTest
import CommonCrypto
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

    // MARK: - A forged SSH packet length

    func testAnSSHPacketThatEndsBeforeItsOwnHeadIsRefused() throws {
        let key = Data(repeating: 7, count: 16), iv = Data(repeating: 9, count: 16)
        // The first block of the AES-CTR keystream is the counter block encrypted: enough to forge a head.
        var keystream = Data(count: 16); var moved = 0
        let status = keystream.withUnsafeMutableBytes { out in
            key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), k.baseAddress, 16, nil, v.baseAddress, 16, out.baseAddress, 16, &moved)
            } }
        }
        XCTAssertEqual(status, Int32(kCCSuccess))
        func head(length: UInt32) -> Data {
            var plain = Data([UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)]) + Data(count: 12)
            for index in plain.indices { plain[index] ^= keystream[index] }
            return plain
        }
        func cipher() throws -> SSHPacketCipher { try .build(cipher: "aes128-ctr", mac: "hmac-sha2-256", key: key, iv: iv, macKey: Data(count: 32)) }
        XCTAssertEqual(try cipher().headLength, 16)
        // 5...11 passed the old check and left a negative number of bytes to read, which crashed the app.
        for length: UInt32 in [5, 7, 11] {
            XCTAssertThrowsError(try cipher().packetLength(head: head(length: length)), "length \(length)")
        }
        XCTAssertEqual(try cipher().packetLength(head: head(length: 12)).length, 12)
        XCTAssertEqual(try cipher().packetLength(head: head(length: 28)).length, 28)
    }

    // MARK: - A synced folder and its cloud are one file

    func testFoldersAnotherAppSyncsAreRecognisedByTheirPath() {
        XCTAssertEqual(SyncClientFolders.client(ofPath: "/Users/ana/Dropbox/Fotos/a.jpg"), "Dropbox")
        XCTAssertEqual(SyncClientFolders.client(ofPath: "/Users/ana/Library/CloudStorage/GoogleDrive-ana@example.com/Mi unidad/a.jpg"), "Google Drive")
        XCTAssertEqual(SyncClientFolders.client(ofPath: "/Users/ana/Library/CloudStorage/OneDrive-Personal/a.jpg"), "OneDrive")
        XCTAssertEqual(SyncClientFolders.client(ofPath: "/Users/ana/Library/Mobile Documents/com~apple~CloudDocs/a.jpg"), "iCloud Drive")
        XCTAssertEqual(SyncClientFolders.client(ofPath: "/Users/ana/OneDrive - Empresa/a.jpg"), "OneDrive")
        XCTAssertNil(SyncClientFolders.client(ofPath: "/Users/ana/Documents/Dropbox/a.jpg"))
        XCTAssertNil(SyncClientFolders.client(ofPath: "/Users/ana/Boxeo/a.jpg"))
        XCTAssertNil(SyncClientFolders.client(ofPath: "/Volumes/Disco/Dropbox/a.jpg"))
    }

    func testACopyInASyncedFolderIsNeverMarkedAgainstItsCloud() {
        func local(_ path: String, root: Int) -> DuplicateCandidate {
            DuplicateCandidate(id: "\(root)|" + path, rootIndex: root, entry: InventoryEntry(url: URL(fileURLWithPath: path), isFolder: false, size: 9, modified: nil),
                               parent: nil, path: (path as NSString).lastPathComponent, hashesLocally: true)
        }
        let file = CloudFile(id: "id:a", name: "a.jpg", mime: "image/jpeg", size: 9, modified: nil, webURL: nil, isFolder: false,
                             checksum: ContentHash(algorithm: .sha256, value: "aa"))
        let cloud = DuplicateCandidate(id: "0|cloud", rootIndex: 0, entry: InventoryEntry(file: file), parent: nil, path: "a.jpg", hashesLocally: false)
        let synced = local("/Users/ana/Dropbox/a.jpg", root: 1), plain = local("/Users/ana/Documents/a.jpg", root: 2)
        let digests: [String: [ContentHash.Algorithm: String]] = [synced.id: [.sha256: "aa"], plain.id: [.sha256: "aa"]]

        let risky = DuplicateGrouping.group([cloud, synced], digests: digests)
        XCTAssertEqual(risky.groups.filter(\.isConfirmed).count, 1)
        XCTAssertTrue(DuplicateGrouping.macCopiesSelection(risky.groups).isEmpty, "Deleting it would delete the cloud's copy too")
        XCTAssertTrue(DuplicateGrouping.suggestedSelection(risky.groups).isEmpty)
        // A copy outside any synced folder is still offered.
        let safe = DuplicateGrouping.group([cloud, plain], digests: digests)
        XCTAssertEqual(DuplicateGrouping.macCopiesSelection(safe.groups), [plain.id])
    }

    // MARK: - The update notice only points at the project's own releases

    func testAFeedLinkOutsideTheProjectsReleasesIsRefused() {
        func ok(_ text: String) -> Bool { UpdateChecker.isOwnRelease(URL(string: text)!) }
        XCTAssertTrue(ok("https://github.com/ruvelro/iCloudy/releases/download/v1.0.0/iCloudy-1.0.0.dmg"))
        XCTAssertTrue(ok("https://github.com/ruvelro/iCloudy/releases/tag/v1.0.0"))
        for hostile in ["https://example.com/iCloudy.dmg", "https://github.com/otro/iCloudy/releases/download/v1/iCloudy.dmg",
                        "https://github.com.evil.example/ruvelro/iCloudy/releases/x.dmg", "https://github.com@evil.example/ruvelro/iCloudy/releases/x.dmg",
                        "https://github.com/ruvelro/iCloudy/releases/../../../otro/repo/releases/download/x.dmg",
                        "https://github.com/ruvelro/iCloudy/releases/%2e%2e/%2e%2e/otro/x.dmg", "https://github.com/ruvelro/iCloudy/releasesX/x.dmg",
                        "https://github.com:8443/ruvelro/iCloudy/releases/x.dmg"] {
            XCTAssertFalse(ok(hostile), hostile)
        }
    }

    // MARK: - Two-way sync: first matches and interrupted runs

    func testAFirstSyncDoesNotTakeTwoVersionsOfTheSameSizeForOneFile() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        try write("versión A", to: local.appendingPathComponent("nota.txt"))
        try write("lo mismo.", to: local.appendingPathComponent("igual.txt"))
        // Saved here last week; the cloud's copies are from today.
        for name in ["nota.txt", "igual.txt"] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7 * 86400)], ofItemAtPath: local.appendingPathComponent(name).path)
        }
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        demo.listsChecksums = true
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        // Same length, other bytes; and one that really is the same file, uploaded at another time.
        _ = try demo.add(name: "nota.txt", parent: remoteRoot, content: Data("versión B".utf8))
        _ = try demo.add(name: "igual.txt", parent: remoteRoot, content: Data("lo mismo.".utf8))
        let engine = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:])
        engine.conflictPolicy = .ask
        let report = try await engine.run()
        XCTAssertEqual(report.unresolved, 1, "Two versions: a conflict, not one file")
        XCTAssertEqual(engine.unresolvedConflicts, ["nota.txt"])
        XCTAssertNotNil(engine.baseline["igual.txt"], "The same bytes are adopted, whatever the dates")
        XCTAssertEqual(report.uploaded + report.downloaded, 0)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("nota.txt"), encoding: .utf8), "versión A")
    }

    func testARunThatBreaksHalfWayStillRecordsTheDatesOfWhatItUploaded() async throws {
        let root = try temporaryRoot()
        let local = root.appendingPathComponent("local")
        try write("uno", to: local.appendingPathComponent("a.txt"))
        try write("dos", to: local.appendingPathComponent("b.txt"))
        let demo = try DemoStore(directory: root.appendingPathComponent("demo")); demo.latency = .zero
        let api = CloudAPI(account: .demo, demo: demo)
        let remoteRoot = try demo.add(name: "Sync", parent: "root", folder: true)
        let first = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: [:])
        // The run stops after its first upload, the way a dropped connection stops it.
        var steps = 0
        first.persist = { _ in steps += 1; if steps == 1 { throw URLError(.networkConnectionLost) } }
        do { _ = try await first.run(); XCTFail("The run must break") } catch {}
        let uploaded = first.baseline.values.filter { !$0.isFolder }
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertNotNil(uploaded.first?.remoteModified, "Its date in the cloud is known, so the next run does not take it for an edit")

        let second = TwoWaySyncEngine(api: api, localRoot: local, remoteRoot: remoteRoot, baseline: first.baseline)
        let report = try await second.run()
        XCTAssertEqual(report.uploaded, 1, "Only the file that never went up")
        XCTAssertEqual(report.downloaded + report.conflicts, 0)
    }
}
