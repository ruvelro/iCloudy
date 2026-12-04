import XCTest
@testable import iCloudy

/// Work the app did more of than it needed: thumbnails nobody would see, a queue file that kept every finished tree,
/// listings encoded again to be weighed, an index of copies that only grew.
@MainActor
final class HotPathTests: XCTestCase {

    // MARK: - Thumbnails

    func testACancelledWaiterLeavesTheLimitersQueueAndNeverRuns() async throws {
        let limiter = AsyncLimiter(width: 1)
        var release: CheckedContinuation<Void, Never>?
        var ran: [String] = []
        let first = Task { @MainActor in
            await limiter.run { ran.append("primero"); await withCheckedContinuation { release = $0 } }
        }
        try await wait(until: { release != nil })
        let second = Task { @MainActor in await limiter.run { ran.append("segundo") } }
        let third = Task { @MainActor in await limiter.run { ran.append("tercero"); return 3 } }
        try await wait(until: { limiter.waitingCount == 2 })
        second.cancel()
        try await wait(until: { limiter.waitingCount == 1 }, "El cancelado sale de la cola sin esperar su turno")
        let skipped: Void? = await second.value
        XCTAssertNil(skipped)
        release?.resume()
        _ = await first.value
        let value = await third.value
        XCTAssertEqual(value, 3, "El siguiente en la cola sigue recibiendo su turno")
        XCTAssertEqual(ran, ["primero", "tercero"], "Lo que ya nadie quiere no se llega a pedir")
        XCTAssertEqual(limiter.waitingCount, 0)
    }

    func testAnAlreadyCancelledCallerDoesNotTakeASlot() async {
        let limiter = AsyncLimiter(width: 1)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await limiter.run { 1 }
        }
        let value = await task.value
        XCTAssertNil(value)
        let next = await limiter.run { 2 }
        XCTAssertEqual(next, 2, "El hueco sigue libre")
    }

    func testTheThumbnailCacheDropsTheLeastRecentlyUsedPastItsLimit() throws {
        let root = try temporaryRoot()
        let now = Date()
        for (index, name) in ["viejo", "medio", "nuevo"].enumerated() {
            let url = root.appendingPathComponent(name + ".jpg")
            try Data(repeating: 1, count: 10_000).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(index - 3) * 3600)], ofItemAtPath: url.path)
        }
        // Reading one marks it as just used, so it outlives the ones nobody looked at.
        _ = try ThumbnailStore.readTouching(root.appendingPathComponent("viejo.jpg"))
        let size = { (name: String) in Int64((try? root.appendingPathComponent(name).resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) }
        let limit = size("viejo.jpg") + size("nuevo.jpg")
        let left = ThumbnailStore.prune(root, limit: limit)
        XCTAssertLessThanOrEqual(left, limit)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertEqual(names, ["viejo.jpg", "nuevo.jpg"], "Se va el menos usado, no el más antiguo en crearse")
        XCTAssertEqual(ThumbnailStore.prune(root, limit: .max), left, "Por debajo del límite no se toca nada")
    }

    func testAThumbnailKeyIsWorkedOutOncePerVersionOfAFile() {
        let store = ThumbnailStore()
        let account = Account(id: "a", cloud: .google, name: "A", email: "a", clientID: "", clientSecret: nil)
        let file = CloudFile(id: "f", name: "a.jpg", mime: "image/jpeg", size: 10, modified: Date(timeIntervalSince1970: 100), webURL: nil, isFolder: false)
        XCTAssertEqual(store.key(file, account: account), ThumbnailStore.key(file, account: account))
        let edited = CloudFile(id: "f", name: "a.jpg", mime: "image/jpeg", size: 11, modified: Date(timeIntervalSince1970: 200), webURL: nil, isFolder: false)
        XCTAssertNotEqual(store.key(edited, account: account), store.key(file, account: account))
        XCTAssertNotEqual(ThumbnailStore.Identity(edited, account: account), ThumbnailStore.Identity(file, account: account))
    }

    // MARK: - The queue's file

    private func job(_ name: String, state: TransferState = .completed, batch: UUID = UUID()) -> Transfer {
        var job = Transfer(batchID: batch, name: name, destination: "", accountID: "a", direction: .upload, localURL: URL(fileURLWithPath: "/tmp/" + name))
        job.state = state
        job.completedPaths = [".", "./a.txt"]
        job.names = [".": name, "./a.txt": "a.txt"]
        job.folders = [".": "root"]
        job.report = ["./a.txt": FileRecord(path: name + "/a.txt", outcome: .verified, bytes: 3)]
        job.verifiedFiles = 1
        return job
    }

    func testFinishedJobsKeepTheirDetailOnlyWhileTheyAreRecent() throws {
        let url = try temporaryRoot().appendingPathComponent("transfers.json")
        let count = TransferQueue.detailedLimit + 5
        var jobs = (0..<count).map { job("hecha \($0)") }
        var mirror = job("reflejo")
        mirror.mirrorEntries = ["./a.txt": CloudFile(id: "r", name: "a.txt", mime: "text/plain", size: 3, modified: nil, webURL: nil, isFolder: false)]
        jobs.append(mirror)
        let failed = job("fallida", state: .failed)
        jobs.insert(failed, at: 0)
        try LocalStore.save(jobs, to: url)

        let queue = TransferQueue(storeURL: url)
        let old = try XCTUnwrap(queue.items.first { $0.name == "hecha 0" })
        XCTAssertTrue(old.report.isEmpty && old.completedPaths.isEmpty && old.names.isEmpty && old.folders.isEmpty, "Lo antiguo se aligera")
        XCTAssertEqual(old.verifiedFiles, 1, "Los contadores se quedan")
        let recent = try XCTUnwrap(queue.items.first { $0.name == "hecha \(count - 1)" })
        XCTAssertEqual(recent.report.count, 1, "Lo reciente conserva su informe")
        XCTAssertEqual(recent.completedPaths, [".", "./a.txt"])
        let keptMirror = try XCTUnwrap(queue.items.first { $0.name == "reflejo" })
        XCTAssertEqual(keptMirror.mirrorEntries?.isEmpty, true, "El árbol del reflejo se va, pero sigue marcado como reflejo")
        XCTAssertEqual(keptMirror.report.count, 1)
        let keptFailure = try XCTUnwrap(queue.items.first { $0.name == "fallida" })
        XCTAssertEqual(keptFailure.completedPaths, [".", "./a.txt"], "Una fallida conserva lo que su reintento necesita")
        XCTAssertEqual(keptFailure.report.count, 1)

        // The report of a lightened job still says something, and exports.
        let report = TransferReport(jobs: [old])
        XCTAssertEqual(report.lines.count, 1)
        XCTAssertEqual(report.lines.first?.record.outcome, .verified)
        XCTAssertTrue(report.csv().contains("hecha 0"))
    }

    func testARecentJobCanStillBeRetriedAndVerified() throws {
        let url = try temporaryRoot().appendingPathComponent("transfers.json")
        let batch = UUID()
        var recent = job("reciente", batch: batch)
        recent.report["./b.txt"] = FileRecord(path: "reciente/b.txt", outcome: .failed, reason: "x")
        try LocalStore.save([recent], to: url)
        let queue = TransferQueue(storeURL: url)
        XCTAssertEqual(queue.recoverable(batch).map(\.name), ["reciente"], "«Reintentar solo lo pendiente» la sigue viendo")
        XCTAssertEqual(queue.items.first?.names["./a.txt"], "a.txt", "«Verificar lo copiado» sigue sabiendo dónde está cada archivo")
    }

    func testAddingAJobDoesNotWaitForTheDiskButReachesIt() throws {
        let url = try temporaryRoot().appendingPathComponent("transfers.json")
        let queue = TransferQueue(storeURL: url)
        var paused = Transfer(name: "nueva", destination: "", accountID: "a", direction: .upload, localURL: URL(fileURLWithPath: "/tmp/nueva"))
        paused.state = .paused
        try queue.add([paused])
        StoreWriter.shared.flush()
        XCTAssertEqual(try LocalStore.read(StoreEnvelope<[Transfer]>.self, from: url)?.items.map(\.name), ["nueva"])
    }

    // MARK: - Listings

    func testTheListingCacheWeighsListingsAsTheyArriveAndStaysWithinItsBudget() async throws {
        let root = try temporaryRoot()
        let cache = ListingCache(directory: root)
        let files = (0..<50).map { CloudFile(id: "\($0)", name: "archivo \($0).txt", mime: "text/plain", size: 1, modified: nil, webURL: nil, isFolder: false) }
        let one = try JSONEncoder().encode(files).count
        cache.store(files, accountID: "a", parent: "1")
        cache.store(files, accountID: "a", parent: "2")
        XCTAssertEqual(cache.memoryBytes, 2 * one)
        cache.invalidate(accountID: "a", parent: "1")
        XCTAssertEqual(cache.memoryBytes, one)
        cache.maxBytes = one * 2 + one / 2
        for parent in 3..<6 { cache.store(files, accountID: "a", parent: "\(parent)") }
        XCTAssertLessThanOrEqual(cache.memoryBytes, cache.maxBytes)
        XCTAssertNotNil(cache.cachedInMemory(accountID: "a", parent: "5"), "Se queda lo más reciente")
        await cache.settle()

        let restarted = ListingCache(directory: root)
        XCTAssertNil(restarted.cachedInMemory(accountID: "a", parent: "5"))
        let loaded = await restarted.load(accountID: "a", parent: "5")
        XCTAssertEqual(loaded?.count, 50, "Se lee del disco fuera del hilo principal")
        XCTAssertEqual(restarted.memoryBytes, one)
        XCTAssertNotNil(restarted.cachedInMemory(accountID: "a", parent: "5"))
    }

    // MARK: - Local copies

    func testAnUnreadableIndexOfLocalCopiesIsSetAsideNotOverwritten() throws {
        let root = try temporaryRoot()
        let url = root.appendingPathComponent("local-copies.json")
        let garbage = Data("{ esto no es".utf8)
        try garbage.write(to: url)
        let index = LocalCopyIndex(storeURL: url)
        XCTAssertTrue(index.copies.isEmpty)
        XCTAssertNotNil(index.loadError)
        let kept = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("local-copies.json.corrupt-") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(kept[0])), garbage, "Los bytes originales se conservan")

        index.record(LocalCopy(accountID: "a", fileID: "f", name: "f", path: root.appendingPathComponent("f").path, bookmark: nil,
                               size: 1, remoteModified: nil, savedAt: Date(), origin: .download))
        index.flush(); StoreWriter.shared.flush()
        XCTAssertEqual(LocalCopyIndex(storeURL: url).copies.count, 1, "Lo nuevo se escribe en su sitio")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(kept[0])), garbage)
    }

    func testAMissingIndexIsNoError() throws {
        let index = LocalCopyIndex(storeURL: try temporaryRoot().appendingPathComponent("local-copies.json"))
        XCTAssertNil(index.loadError)
    }

    func testAGrowingIndexForgetsCopiesWhoseFileIsGone() async throws {
        let root = try temporaryRoot()
        let index = LocalCopyIndex(storeURL: root.appendingPathComponent("local-copies.json"))
        index.pruneThreshold = 2
        let present = root.appendingPathComponent("sigue.txt")
        try Data("x".utf8).write(to: present)
        func copy(_ id: String, _ url: URL) -> LocalCopy {
            LocalCopy(accountID: "a", fileID: id, name: id, path: url.path, bookmark: nil, size: 1, remoteModified: nil, savedAt: Date(), origin: .download)
        }
        index.record(copy("sigue", present))
        index.record(copy("borrado", root.appendingPathComponent("borrado.txt")))
        XCTAssertEqual(index.copies.count, 2, "Por debajo del umbral no se revisa nada")
        index.record(copy("otro", root.appendingPathComponent("otro.txt")))
        await index.settlePruning()
        XCTAssertEqual(Set(index.copies.values.map(\.fileID)), ["sigue"])
    }

    func testTheIndexOfCopiesHasACeiling() async throws {
        let root = try temporaryRoot()
        let index = LocalCopyIndex(storeURL: root.appendingPathComponent("local-copies.json"))
        index.pruneThreshold = 2; index.maxEntries = 2
        for id in 0..<3 {
            let url = root.appendingPathComponent("\(id).txt")
            try Data("x".utf8).write(to: url)
            index.record(LocalCopy(accountID: "a", fileID: "\(id)", name: "\(id)", path: url.path, bookmark: nil, size: 1,
                                   remoteModified: nil, savedAt: Date(timeIntervalSince1970: Double(id)), origin: .download))
        }
        await index.settlePruning()
        XCTAssertEqual(Set(index.copies.keys.map { $0.split(separator: "\u{1F}").last.map(String.init) ?? "" }), ["1", "2"], "Se olvida la más antigua")
    }

    // MARK: - Names

    func testTheComputerNameIsNeverEmpty() {
        XCTAssertFalse(ComputerName.current.isEmpty)
    }
}
