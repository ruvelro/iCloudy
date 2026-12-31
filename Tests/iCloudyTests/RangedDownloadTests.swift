import XCTest
import CryptoKit
@testable import iCloudy

/// A stub that can stop a body halfway, as a dropped connection does: what it delivered before failing is what a
/// resumed request must not ask for again. Requests carry the running test in `StubProtocol.scopeHeader`.
final class DroppingProtocol: URLProtocol {
    struct Answer {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
        /// Deliver this many bytes of the body, then fail with `networkConnectionLost`.
        var dropAfter: Int?
    }
    typealias Handler = (URLRequest) throws -> Answer
    private static let lock = NSLock()
    private static var handlers: [Int: Handler] = [:]
    static var handler: Handler? {
        get { lock.withLock { handlers[TestIsolation.scope] } }
        set { let scope = TestIsolation.scope; lock.withLock { handlers[scope] = newValue } }
    }
    static func session() -> URLSession {
        let configuration = StubProtocol.configuration()
        configuration.protocolClasses = [DroppingProtocol.self]
        return URLSession(configuration: configuration)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var request = self.request
        let scope = request.value(forHTTPHeaderField: StubProtocol.scopeHeader).flatMap(Int.init) ?? TestIsolation.scope
        request.setValue(nil, forHTTPHeaderField: StubProtocol.scopeHeader)
        guard let handler = Self.lock.withLock({ Self.handlers[scope] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        do {
            let answer = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!,
                                cacheStoragePolicy: .notAllowed)
            if let drop = answer.dropAfter {
                if drop > 0 { client?.urlProtocol(self, didLoad: answer.body.prefix(drop)) }
                // URLSession drops bytes still on their way to the delegate when the failure follows at once; a real
                // connection fails some time after its last bytes arrived.
                Thread.sleep(forTimeInterval: 0.05)
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            } else {
                if !answer.body.isEmpty { client?.urlProtocol(self, didLoad: answer.body) }
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

/// A server for one file that honours `Range` and `If-Range` like a real one, and can be told to misbehave.
final class RangeServer: @unchecked Sendable {
    let payload: Data
    var etag = "\"v1\""
    var ignoresRange = false
    /// Answers handed out before the normal ones, first to last.
    var script: [(URLRequest) -> DroppingProtocol.Answer?] = []
    private(set) var requests: [URLRequest] = []
    init(_ payload: Data) { self.payload = payload }

    func answer(_ request: URLRequest) -> DroppingProtocol.Answer {
        requests.append(request)
        if !script.isEmpty, let scripted = script.removeFirst()(request) { return scripted }
        return normal(request)
    }
    func normal(_ request: URLRequest, dropAfter: Int? = nil) -> DroppingProtocol.Answer {
        let headers = ["ETag": etag, "Content-Type": "application/octet-stream"]
        if !ignoresRange, let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes="),
           request.value(forHTTPHeaderField: "If-Range").map({ $0 == etag }) ?? true {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(bounds[0]) ?? 0
            let last = bounds.count > 1 ? Int(bounds[1]) ?? payload.count - 1 : payload.count - 1
            guard start < payload.count else { return .init(status: 416, headers: ["Content-Range": "bytes */\(payload.count)"]) }
            let end = min(last, payload.count - 1)
            var ranged = headers; ranged["Content-Range"] = "bytes \(start)-\(end)/\(payload.count)"
            return .init(status: 206, headers: ranged, body: payload.subdata(in: start..<(end + 1)), dropAfter: dropAfter)
        }
        return .init(status: 200, headers: headers, body: payload, dropAfter: dropAfter)
    }
}

@MainActor
final class RangedDownloadTests: XCTestCase {
    private let payload = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 / 251) })
    private func client(_ cloud: Cloud = .google) -> CloudAPI {
        let api = CloudAPI(account: stubbedAccount(cloud), session: DroppingProtocol.session(), tokenProvider: { "token" })
        api.provider.blockRetryDelay = { _, _ in 0 }
        return api
    }
    private func serve(_ server: RangeServer) { DroppingProtocol.handler = { server.answer($0) } }
    private func file(_ data: Data, modified: Date = Date(timeIntervalSince1970: 1_790_000_000)) -> CloudFile {
        CloudFile(id: "f1", name: "pelicula.mp4", mime: "video/mp4", size: Int64(data.count), modified: modified, webURL: nil, isFolder: false,
                  checksum: ContentHash(algorithm: .md5, value: UploadHasher.hex(Insecure.MD5.hash(data: data))))
    }
    private func target() throws -> URL { try temporaryRoot().appendingPathComponent("pelicula.mp4") }

    // MARK: - Pure pieces

    func testContentRangeAndDispositionAreReadAsTheRFCSays() {
        XCTAssertEqual(RangedDownload.range("bytes 100-199/1000")?.start, 100)
        XCTAssertEqual(RangedDownload.range("bytes 100-199/1000")?.total, 1000)
        XCTAssertNil(RangedDownload.range("bytes 100-199/*")?.total)
        XCTAssertNil(RangedDownload.range("items 1-2/3"))
        XCTAssertEqual(RangedDownload.disposition(status: 206, contentRange: "bytes 10-19/20", offset: 10), .append)
        XCTAssertEqual(RangedDownload.disposition(status: 206, contentRange: "bytes 0-19/20", offset: 10), .misplaced)
        XCTAssertEqual(RangedDownload.disposition(status: 200, contentRange: nil, offset: 10), .restart)
        XCTAssertEqual(RangedDownload.disposition(status: 503, contentRange: nil, offset: 10), .refusal)
        let strong = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"a\"", "Last-Modified": "x"])
        let weak = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "W/\"a\"", "Last-Modified": "Tue, 01 Dec 2026 10:00:00 GMT"])
        XCTAssertEqual(RangedDownload.validator(of: strong), "\"a\"")
        XCTAssertEqual(RangedDownload.validator(of: weak), "Tue, 01 Dec 2026 10:00:00 GMT", "A weak ETag cannot go in If-Range")
        var request = URLRequest(url: URL(string: "https://x")!)
        RangedDownload.apply(&request, from: 0, through: nil, ifRange: "\"a\"")
        XCTAssertNil(request.value(forHTTPHeaderField: "Range"), "From the start to the end is a plain GET")
        XCTAssertNil(request.value(forHTTPHeaderField: "If-Range"))
        RangedDownload.apply(&request, from: 5, through: 9, ifRange: "\"a\"")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=5-9")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"a\"")
    }

    func testTheProvidersThatReadByRangesDeclareIt() {
        let ranged: Set<Cloud> = [.google, .microsoft, .dropbox, .box, .s3, .azure, .webdav, .pcloud, .sftp]
        XCTAssertEqual(Set(Cloud.allCases.filter { $0.capabilities.resumesDownloads }), ranged)
        XCTAssertEqual(Set(Cloud.allCases.filter { $0.capabilities.streamsMedia }), ranged)
        XCTAssertFalse(Account.demo.capabilities.streamsMedia)
    }

    // MARK: - Resuming within one download

    func testADroppedConnectionIsResumedWith206AndTheChecksumHoldsOverTheWholeFile() async throws {
        let server = RangeServer(payload)
        server.script = [{ [unowned server] in server.normal($0, dropAfter: 70_000) }]
        serve(server)
        let destination = try target()
        let result = try await client().download(file: file(payload), to: destination)
        XCTAssertEqual(result, .verified, "The md5 is computed over the assembled file")
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertNil(server.requests[0].value(forHTTPHeaderField: "Range"))
        XCTAssertEqual(server.requests[1].value(forHTTPHeaderField: "Range"), "bytes=70000-", "Only the rest is asked for")
        XCTAssertEqual(server.requests[1].value(forHTTPHeaderField: "If-Range"), "\"v1\"", "Pinned to the version the bytes came from")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["pelicula.mp4"], "No hidden partial is left beside it")
    }

    func testAServerThatIgnoresTheRangeStartsTheFileAgainInsteadOfAppending() async throws {
        let server = RangeServer(payload)
        server.ignoresRange = true
        server.script = [{ [unowned server] in server.normal($0, dropAfter: 50_000) }]
        serve(server)
        let destination = try target()
        let result = try await client().download(file: file(payload), to: destination)
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(try Data(contentsOf: destination), payload, "The 200 replaced the first bytes rather than following them")
        XCTAssertEqual(server.requests[1].value(forHTTPHeaderField: "Range"), "bytes=50000-")
    }

    func testAVersionChangedBetweenAttemptsIsFetchedWholeThroughIfRange() async throws {
        // A queue partial from an earlier attempt, of the listing's same version, holding the bytes of an older ETag.
        let destination = try temporaryRoot().appendingPathComponent(ResumableDownload.partialName(job: UUID(), key: "./pelicula.mp4"))
        let listed = file(payload)
        XCTAssertEqual(try ResumableDownload.prepare(destination, for: listed), 0)
        let handle = try FileHandle(forWritingTo: destination)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(repeating: 0xEE, count: 40_000)); try handle.close()
        ResumableDownload.setValidator("\"v0\"", of: destination)
        let server = RangeServer(payload)
        serve(server)
        let result = try await client().download(file: listed, to: destination)
        XCTAssertEqual(result, .verified)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(server.requests[0].value(forHTTPHeaderField: "Range"), "bytes=40000-")
        XCTAssertEqual(server.requests[0].value(forHTTPHeaderField: "If-Range"), "\"v0\"")
        XCTAssertEqual(try Data(contentsOf: destination), payload, "The server's 200 replaced the stale bytes")
        XCTAssertEqual(ResumableDownload.validator(of: destination), "\"v1\"", "The partial now remembers the new version")
    }

    func testA206ThatStartsElsewhereIsNotStitchedOn() async throws {
        let server = RangeServer(payload)
        server.script = [
            { [unowned server] in server.normal($0, dropAfter: 30_000) },
            { [payload] _ in .init(status: 206, headers: ["Content-Range": "bytes 0-99/\(payload.count)"], body: payload.prefix(100)) }
        ]
        serve(server)
        let destination = try target()
        _ = try await client().download(file: file(payload), to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertNil(server.requests[2].value(forHTTPHeaderField: "Range"), "After a misplaced range, the whole file again")
    }

    func testTransientRefusalsAreRetriedAndTheLimitIsKept() async throws {
        let server = RangeServer(payload)
        server.script = [
            { _ in .init(status: 503) },
            { _ in .init(status: 429, headers: ["Retry-After": "0"]) },
            { [unowned server] in server.normal($0, dropAfter: 1_000) }
        ]
        serve(server)
        let destination = try target()
        _ = try await client().download(file: file(payload), to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(server.requests.count, 4)
        XCTAssertEqual(server.requests[3].value(forHTTPHeaderField: "Range"), "bytes=1000-")

        let failing = RangeServer(payload)
        failing.script = Array(repeating: { _ in .init(status: 500) }, count: 20)
        serve(failing)
        do {
            _ = try await client().download(file: file(payload), to: try target())
            XCTFail("A server that keeps failing is given up on")
        } catch { XCTAssertEqual((error as? ServiceError)?.status, 500, "\(error)") }
        XCTAssertEqual(failing.requests.count, RangedDownload.attempts)
    }

    func testAFailedDownloadOutsideTheQueueLeavesNothingBehind() async throws {
        let server = RangeServer(payload)
        server.script = Array(repeating: { [unowned server] in server.normal($0, dropAfter: 0) }, count: 20)
        serve(server)
        let destination = try target()
        do { _ = try await client().download(file: file(payload), to: destination); XCTFail("Every attempt drops") }
        catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), [])
    }

    // MARK: - The queue

    func testAPausedOrFailedDownloadResumesFromItsPartialAfterARelaunch() async throws {
        let root = try temporaryRoot()
        let output = root.appendingPathComponent("salida", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = root.appendingPathComponent("queue.json")
        let server = RangeServer(payload)
        // The first run gets 80 000 bytes, then a refusal that the queue does not retry on its own.
        server.script = [{ [unowned server] in server.normal($0, dropAfter: 80_000) }] + Array(repeating: { _ in .init(status: 403) }, count: 10)
        serve(server)
        let api = client()
        let first = TransferQueue(storeURL: store); first.retryDelay = 0.001
        first.client = { _ in api }
        let job = Transfer(name: "pelicula.mp4", destination: output.path, accountID: "test", direction: .download, localURL: output, file: file(payload))
        try first.add([job])
        try await wait(until: { !first.isWorking && first.items.allSatisfy(\.finished) }, "The first run ends")
        XCTAssertEqual(first.items.first?.state, .failed)
        let partial = output.appendingPathComponent(ResumableDownload.partialName(job: job.id, key: "."))
        XCTAssertEqual(try Data(contentsOf: partial), payload.prefix(80_000), "The bytes that arrived are kept for the next attempt")
        first.flush()

        // A new queue over the same file, as after quitting and opening the app again.
        server.script = []
        let requestsBefore = server.requests.count
        let second = TransferQueue(storeURL: store); second.retryDelay = 0.001
        second.client = { _ in api }
        second.retry(job.id)
        try await wait(until: { !second.isWorking && second.items.allSatisfy(\.finished) }, "The retry ends")
        let done = try XCTUnwrap(second.items.first)
        XCTAssertEqual(done.state, .completed, done.detail)
        XCTAssertEqual(done.verifiedFiles, 1)
        XCTAssertEqual(server.requests[requestsBefore].value(forHTTPHeaderField: "Range"), "bytes=80000-")
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("pelicula.mp4")), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertNil(ResumableDownload.read(output.appendingPathComponent("pelicula.mp4")), "The bookkeeping does not travel with the file")
    }

    func testClearingAFailedDownloadRemovesItsPartial() async throws {
        let root = try temporaryRoot()
        let output = root.appendingPathComponent("salida", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let server = RangeServer(payload)
        server.script = [{ [unowned server] in server.normal($0, dropAfter: 10_000) }] + Array(repeating: { _ in .init(status: 403) }, count: 10)
        serve(server)
        let api = client()
        let queue = TransferQueue(storeURL: root.appendingPathComponent("queue.json")); queue.retryDelay = 0.001
        queue.client = { _ in api }
        let job = Transfer(name: "pelicula.mp4", destination: output.path, accountID: "test", direction: .download, localURL: output, file: file(payload))
        try queue.add([job])
        try await wait(until: { !queue.isWorking && queue.items.allSatisfy(\.finished) }, "The run ends")
        let partial = output.appendingPathComponent(ResumableDownload.partialName(job: job.id, key: "."))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        queue.clearFailed()
        try await wait(until: { !FileManager.default.fileExists(atPath: partial.path) }, "«Limpiar» takes the partial too")
    }

    // MARK: - Ranged reads

    func testReadsAskForTheirRangeAndRefuseAWholeFileInstead() async throws {
        let server = RangeServer(payload)
        serve(server)
        let api = client()
        let slice = try await api.read(file: file(payload), range: 1_000..<5_000)
        XCTAssertEqual(slice, payload.subdata(in: 1_000..<5_000))
        XCTAssertEqual(server.requests.last?.value(forHTTPHeaderField: "Range"), "bytes=1000-4999")
        let tail = try await api.read(file: file(payload), range: 199_990..<300_000)
        XCTAssertEqual(tail, payload.suffix(10), "Clamped to the end of the file")

        server.ignoresRange = true
        let head = try await api.read(file: file(payload), range: 0..<100)
        XCTAssertEqual(head, payload.prefix(100), "From the first byte, the start of a whole answer is the slice")
        do { _ = try await api.read(file: file(payload), range: 100..<200); XCTFail("A whole file is not read to keep a slice") }
        catch { XCTAssertTrue(error.localizedDescription.contains("por partes"), error.localizedDescription) }
    }

    func testADroppedReadAsksOnlyForWhatIsMissing() async throws {
        let server = RangeServer(payload)
        server.script = [{ [unowned server] in server.normal($0, dropAfter: 300) }]
        serve(server)
        let slice = try await client().read(file: file(payload), range: 0..<1_000)
        XCTAssertEqual(slice, payload.prefix(1_000))
        XCTAssertEqual(server.requests.last?.value(forHTTPHeaderField: "Range"), "bytes=300-999")
    }

    func testAProviderWithoutRangedReadsSaysSo() async throws {
        let api = makeStubbedClient(.ftp, server: "ftp://example.com")
        do { _ = try await api.read(file: file(payload), range: 0..<10); XCTFail("FTP does not stream") }
        catch { XCTAssertTrue(error.localizedDescription.contains("por partes"), error.localizedDescription) }
    }
}

/// The resource loader's arithmetic and its cache, without AVPlayer.
final class MediaStreamTests: XCTestCase {
    func testDataRequestsMapToTheRightBytesAndBlocks() {
        XCTAssertEqual(MediaStream.wanted(requestedOffset: 0, requestedLength: 2, current: 0, toEnd: false, length: 100), 0..<2)
        XCTAssertEqual(MediaStream.wanted(requestedOffset: 10, requestedLength: 50, current: 30, toEnd: false, length: 100), 30..<60,
                       "What was already answered is not asked again")
        XCTAssertEqual(MediaStream.wanted(requestedOffset: 90, requestedLength: 50, current: 90, toEnd: false, length: 100), 90..<100)
        XCTAssertEqual(MediaStream.wanted(requestedOffset: 40, requestedLength: 1, current: 40, toEnd: true, length: 100), 40..<100)
        XCTAssertTrue(MediaStream.wanted(requestedOffset: 120, requestedLength: 5, current: 120, toEnd: false, length: 100).isEmpty)

        XCTAssertEqual(MediaStream.spans(5..<25, blockSize: 10), [
            .init(block: 0, range: 5..<10), .init(block: 1, range: 0..<10), .init(block: 2, range: 0..<5)
        ])
        XCTAssertEqual(MediaStream.spans(10..<20, blockSize: 10), [.init(block: 1, range: 0..<10)])
        XCTAssertEqual(MediaStream.spans(3..<3, blockSize: 10), [])
    }

    func testTheContentTypeIsTheUniformTypeOfTheName() {
        XCTAssertEqual(MediaStream.contentType(forName: "clip.mp4"), "public.mpeg-4")
        XCTAssertEqual(MediaStream.contentType(forName: "song.MP3"), "public.mp3")
        XCTAssertEqual(MediaStream.contentType(forName: "sin-extension"), "public.data")
        let stream = MediaStream(name: "clip.mov", length: 10) { _ in Data() }
        XCTAssertEqual(stream.url.scheme, MediaStream.scheme)
        XCTAssertEqual(stream.url.pathExtension, "mov")
    }

    /// Records each read; a read can be held until released, to watch cancellation.
    private final class Reads: @unchecked Sendable {
        let lock = NSLock()
        var ranges: [Range<Int64>] = []
        var cancelled: [Range<Int64>] = []
        var hold = false
        func record(_ range: Range<Int64>) { lock.withLock { ranges.append(range) } }
    }

    func testBlocksAreReadOnceAndTheNextOnesAhead() async throws {
        let reads = Reads()
        let cache = StreamCache(length: 25, blockSize: 10, capacity: 8, readAhead: 1) { range in
            reads.record(range)
            return Data(repeating: UInt8(range.lowerBound), count: range.count)
        }
        let first = try await cache.block(0)
        XCTAssertEqual(first, Data(repeating: 0, count: 10))
        let again = try await cache.block(0)
        XCTAssertEqual(again, first)
        let last = try await cache.block(2)
        XCTAssertEqual(last.count, 5, "The last block ends with the file")
        let asked = reads.lock.withLock { reads.ranges }
        XCTAssertEqual(asked.filter { $0 == 0..<10 }.count, 1, "A cached block is not read again")
        XCTAssertTrue(asked.contains(10..<20), "The block after the one asked for is read ahead")
        let outside = expectation(description: "out of range")
        do { _ = try await cache.block(3) } catch { outside.fulfill() }
        await fulfillment(of: [outside], timeout: 1)
    }

    func testTheCacheKeepsOnlyItsCapacity() async throws {
        let cache = StreamCache(length: 100, blockSize: 10, capacity: 2, readAhead: 0) { range in Data(count: range.count) }
        for index in 0..<5 { _ = try await cache.block(Int64(index)) }
        let held = await cache.held
        XCTAssertEqual(held, [3, 4], "The least recently used blocks go first")
    }

    func testAReadNobodyWaitsForIsCancelled() async throws {
        let started = expectation(description: "read started")
        let cancelled = expectation(description: "read cancelled")
        let cache = StreamCache(length: 100, blockSize: 10, capacity: 4, readAhead: 0) { range in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.fulfill(); throw error }
            return Data(count: range.count)
        }
        let waiter = Task { try await cache.block(0) }
        await fulfillment(of: [started], timeout: 5)
        waiter.cancel()
        await fulfillment(of: [cancelled], timeout: 5)
        let inFlight = await cache.inFlight
        XCTAssertEqual(inFlight, [])
    }

    func testInvalidatingTheStreamCancelsEveryRead() async throws {
        let started = expectation(description: "read started")
        let cancelled = expectation(description: "read cancelled")
        let stream = MediaStream(name: "a.mp4", length: 100, blockSize: 10, readAhead: 0) { range in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.fulfill(); throw error }
            return Data(count: range.count)
        }
        let cache = stream.cache
        let waiter = Task { try? await cache.block(0) }
        await fulfillment(of: [started], timeout: 5)
        stream.invalidate()
        await fulfillment(of: [cancelled], timeout: 5)
        _ = await waiter.value
        do { _ = try await cache.block(1); XCTFail("A closed stream reads nothing more") } catch {}
    }
}
