import XCTest
import Darwin
import iCloudyCommandWire
@testable import iCloudy

/// The command-line companion's protocol, and the app's side of it end to end over a real loopback socket, with the
/// test playing the companion.
@MainActor
final class CLIBridgeTests: XCTestCase {
    func testARequestRoundTripsThroughItsURLAndRefusesWhatIsMalformed() throws {
        let request = CLIRequest(command: "ls", arguments: ["Trabajo:/Fotos/año 2024", "x&y=z"], port: 50_123,
                                 nonce: "0123456789abcdef0123456789abcdef").signed(with: "tok")
        guard case .cli(let parsed) = try URLCommand.parse(request.url) else { return XCTFail("Not a CLI request") }
        XCTAssertEqual(parsed, request)
        let base = ["v": "2", "cmd": "ls", "port": "50123", "nonce": "0123456789abcdef"]
        XCTAssertNoThrow(try CLIRequest(fields: base))
        var bad = base; bad["cmd"] = "rm"; XCTAssertThrowsError(try CLIRequest(fields: bad), "Only known commands")
        bad = base; bad["port"] = "80"; XCTAssertThrowsError(try CLIRequest(fields: bad), "No privileged ports")
        bad = base; bad["nonce"] = "short"; XCTAssertThrowsError(try CLIRequest(fields: bad))
        bad = base; bad["v"] = "3"; XCTAssertThrowsError(try CLIRequest(fields: bad))
        bad = base; bad["args"] = "!!"; XCTAssertThrowsError(try CLIRequest(fields: bad))
        bad = base; bad["sig"] = "abc"; XCTAssertThrowsError(try CLIRequest(fields: bad))
        bad = base; bad["ts"] = "-5"; XCTAssertThrowsError(try CLIRequest(fields: bad))
    }

    func testRequestsAreSignedAndTheTokenNeverTravels() throws {
        let token = String(repeating: "ab", count: 32)
        let then = Date(timeIntervalSince1970: 1_000_000)
        let signed = CLIRequest(command: "ls", arguments: ["Trabajo:/a"], port: 50_000, nonce: nonce).signed(with: token, at: then)
        XCTAssertFalse(signed.url.absoluteString.contains(token), "The token is not in the link, so not in ps either")
        XCTAssertTrue(signed.isSigned(with: token))
        XCTAssertFalse(signed.isSigned(with: String(repeating: "cd", count: 32)))
        XCTAssertFalse(CLIRequest(command: "ls", arguments: ["Trabajo:/a"], port: 50_000, nonce: nonce).isSigned(with: token), "Unsigned")
        var forged = signed; forged.arguments = ["Trabajo:/b"]; XCTAssertFalse(forged.isSigned(with: token), "Arguments are covered")
        forged = signed; forged.command = "get"; XCTAssertFalse(forged.isSigned(with: token), "The command is covered")
        forged = signed; forged.port = 50_001; XCTAssertFalse(forged.isSigned(with: token), "Where to answer is covered")
        forged = signed; forged.nonce = String(nonce.reversed()); XCTAssertFalse(forged.isSigned(with: token), "The nonce is covered")
        forged = signed; forged.timestamp = 1_000_001; XCTAssertFalse(forged.isSigned(with: token), "The time is covered")
        let one = CLIRequest(command: "search", arguments: ["a,b"], port: 50_000, nonce: nonce).signed(with: token, at: then)
        forged = one; forged.arguments = ["a", "b"]; XCTAssertFalse(forged.isSigned(with: token), "No argument passes for two")
        guard case .cli(let parsed) = try URLCommand.parse(signed.url) else { return XCTFail("Not a CLI request") }
        XCTAssertTrue(parsed.isSigned(with: token), "The signature survives the link")
        XCTAssertTrue(signed.isFresh(at: then.addingTimeInterval(59))); XCTAssertTrue(signed.isFresh(at: then.addingTimeInterval(-59)))
        XCTAssertFalse(signed.isFresh(at: then.addingTimeInterval(61))); XCTAssertFalse(signed.isFresh(at: then.addingTimeInterval(-61)))
        XCTAssertEqual(Data(hex: "00ff10"), Data([0, 255, 16]))
        XCTAssertNil(Data(hex: "0g")); XCTAssertNil(Data(hex: "abc")); XCTAssertNil(Data(hex: "+f"))
    }

    func testAnOldCompanionIsToldToUpdateInsteadOfLeftWaiting() async throws {
        let old = try XCTUnwrap(URL(string: "icloudy://cli?v=1&cmd=ls&port=50123&nonce=\(nonce)&token=secreto"))
        XCTAssertEqual(try URLCommand.parse(old), .cliOutdated(port: 50_123, nonce: nonce))
        let tokenInLink = try XCTUnwrap(URL(string: "icloudy://cli?v=2&cmd=ls&port=50123&nonce=\(nonce)&token=secreto"))
        XCTAssertEqual(try URLCommand.parse(tokenInLink), .cliOutdated(port: 50_123, nonce: nonce), "A token in the link is never accepted")
        let companion = try Companion()
        async let frames = companion.exchange()
        await CLIBridge().refuseOutdated(port: companion.port, nonce: nonce)
        let outdatedFrames = try await frames
        let answer = message(outdatedFrames)
        XCTAssertEqual(answer?.ok, false); XCTAssertEqual(answer?.nonce, nonce)
        XCTAssertTrue(answer?.error?.contains("Contents/Helpers/icloudy") == true, answer?.error ?? "")
    }

    func testFramesAndPlaces() throws {
        let message = CLIMessage(nonce: "n", ok: true, lines: ["a"], size: 3)
        for frame in [CLIFrame.message(message), .data(Data("abc".utf8)), .end] {
            let bytes = frame.encoded()
            let (type, length) = try CLIFrame.header(bytes.prefix(5))
            XCTAssertEqual(try CLIFrame.decode(type: type, payload: bytes.dropFirst(5).prefix(length)), frame)
        }
        XCTAssertThrowsError(try CLIFrame.header(Data([0x44, 0xFF, 0xFF, 0xFF, 0xFF])), "No frame is that long")
        XCTAssertEqual(CLIPlace("webdav:nas#ana:/Fotos/a.jpg"), CLIPlace(account: "webdav:nas#ana", path: "/Fotos/a.jpg"), "Ids with colons")
        XCTAssertEqual(CLIPlace("Trabajo:Fotos"), CLIPlace(account: "Trabajo", path: "Fotos"))
        XCTAssertEqual(CLIPlace("Trabajo"), CLIPlace(account: "Trabajo", path: ""))
        XCTAssertNil(CLIPlace(":/x"))
        XCTAssertTrue(CLIBridge.same("abc", "abc")); XCTAssertFalse(CLIBridge.same("abc", "abd")); XCTAssertFalse(CLIBridge.same("abc", "ab"))
    }

    // MARK: - End to end

    /// The companion's side: a listener on 127.0.0.1, the frames it reads and, for put, the bytes it sends.
    final class Companion: @unchecked Sendable {
        let listener: Int32
        let port: UInt16
        init() throws {
            listener = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let fd = listener
            guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0,
                  Darwin.listen(fd, 1) == 0 else { throw TestTimeout(description: "listen") }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
            port = UInt16(bigEndian: address.sin_port)
        }
        deinit { close(listener) }
        private func read(_ fd: Int32, _ count: Int) throws -> Data {
            var data = Data(count: count), done = 0
            while done < count {
                let got = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + done, count - done, 0) }
                guard got > 0 else { throw TestTimeout(description: "closed") }
                done += got
            }
            return data
        }
        /// Accepts the app's connection and reads frames until the app closes it, sending `upload` when asked.
        func exchange(upload: Data? = nil) async throws -> [CLIFrame] {
            let fd = listener
            return try await Task.detached {
                var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&poller, 1, 15_000) > 0 else { throw TestTimeout(description: "no connection") }
                let client = Darwin.accept(fd, nil, nil)
                defer { close(client) }
                var frames: [CLIFrame] = []
                while true {
                    guard let head = try? self.read(client, 5) else { return frames }
                    let (type, length) = try CLIFrame.header(head)
                    let frame = try CLIFrame.decode(type: type, payload: length > 0 ? try self.read(client, length) : Data())
                    frames.append(frame)
                    if case .message(let message) = frame, message.awaitingUpload == true, let upload {
                        let payload = CLIFrame.data(upload).encoded() + CLIFrame.end.encoded()
                        _ = payload.withUnsafeBytes { send(client, $0.baseAddress!, payload.count, 0) }
                    }
                }
            }.value
        }
    }

    private func demoModel() throws -> AppModel {
        let model = AppModel()
        model.enableDemo()
        model.demo?.latency = .milliseconds(1)
        return model
    }
    private let nonce = "00112233445566778899aabbccddeeff"
    /// The nonce of the last request `run` sent; each one is new, as the companion's are.
    private var sent = ""
    private func freshNonce() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    /// Sends a request as the companion would: signed with `token` (at `date`, by default now), or unsigned without one.
    private func run(_ bridge: CLIBridge, _ model: AppModel, _ command: String, _ arguments: [String] = [], token: String?, at date: Date = Date(),
                     upload: Data? = nil) async throws -> [CLIFrame] {
        let companion = try Companion()
        async let frames = companion.exchange(upload: upload)
        sent = freshNonce()
        let request = CLIRequest(command: command, arguments: arguments, port: companion.port, nonce: sent)
        await bridge.handle(token.map { request.signed(with: $0, at: date) } ?? request, model: model)
        return try await frames
    }
    private func message(_ frames: [CLIFrame], _ index: Int = 0) -> CLIMessage? {
        guard frames.indices.contains(index), case .message(let message) = frames[index] else { return nil }
        return message
    }

    func testPairingIsAskedForAndOnlyThePairedCompanionIsAnswered() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        var clock = Date()
        bridge.now = { clock }
        try Vault.delete(key: CLIBridge.tokenKey)
        var asked = 0
        bridge.approve = { _ in asked += 1; return false }
        let refused = try await run(bridge, model, "pair", token: nil)
        XCTAssertEqual(message(refused)?.ok, false)
        XCTAssertNil(try Vault.read(String.self, key: CLIBridge.tokenKey))

        clock += CLIBridge.pairingCooldown
        bridge.approve = { _ in asked += 1; return true }
        let paired = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(paired)?.token)
        XCTAssertEqual(message(paired)?.nonce, sent, "The answer proves which request it belongs to")
        XCTAssertEqual(asked, 2, "The person is asked every time")
        XCTAssertEqual(try Vault.read(String.self, key: CLIBridge.tokenKey), token, "The token is kept in the Keychain")
        XCTAssertNil(Prefs.defaults.string(forKey: CLIBridge.legacyTokenKey), "…and not in the preferences")

        let stranger = try await run(bridge, model, "ls", ["demo:local:/Proyectos"], token: "otro")
        XCTAssertEqual(message(stranger)?.ok, false)
        XCTAssertTrue(message(stranger)?.error?.contains("icloudy pair") == true, "Without the token nothing is listed")

        let listed = try await run(bridge, model, "ls", ["Demo local:/Proyectos"], token: token)
        XCTAssertEqual(message(listed)?.ok, true)
        XCTAssertTrue(message(listed)?.lines?.contains { $0.hasSuffix("\tNotas.txt") } == true, "\(message(listed)?.lines ?? [])")
        let accounts = try await run(bridge, model, "accounts", token: token)
        XCTAssertTrue(message(accounts)?.lines?.first?.hasPrefix("demo:local\t") == true)
    }

    func testGetStreamsTheCheckedBytesAndPutQueuesAnUpload() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        bridge.inbox = try temporaryRoot()
        bridge.approve = { _ in true }
        let pairing = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(pairing)?.token)

        let frames = try await run(bridge, model, "get", ["Demo local:/Proyectos/Notas.txt"], token: token)
        let header = try XCTUnwrap(message(frames))
        XCTAssertEqual(header.name, "Notas.txt")
        let bytes = frames.reduce(into: Data()) { if case .data(let chunk) = $1 { $0 += chunk } }
        XCTAssertEqual(Int64(bytes.count), header.size)
        XCTAssertEqual(frames.last, .end)
        let folder = try await model.automationList(.demo, path: "Proyectos")
        let notes = try XCTUnwrap(folder.first { $0.name == "Notas.txt" })
        XCTAssertEqual(Int64(bytes.count), notes.size)

        let payload = Data("subido desde la terminal".utf8)
        let put = try await run(bridge, model, "put", ["Demo local:/Proyectos", "terminal.txt", String(payload.count)], token: token, upload: payload)
        XCTAssertEqual(message(put)?.awaitingUpload, true)
        XCTAssertEqual(message(put, 1)?.ok, true, "\(message(put, 1)?.error ?? "")")
        let job = try XCTUnwrap(model.queue.items.last)
        XCTAssertEqual(job.name, "terminal.txt")
        XCTAssertEqual(try Data(contentsOf: job.localURL), payload)

        let tooMuch = try await run(bridge, model, "put", ["Demo local:/Proyectos", "b.txt", "2"], token: token, upload: payload)
        XCTAssertEqual(message(tooMuch, 1)?.ok, false, "More bytes than announced are refused")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: bridge.inbox.path).count, 1, "Only the queued upload is left in the inbox")
    }

    func testAnUploadMustFitTheLimitAndTheDisk() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        bridge.inbox = try temporaryRoot().appendingPathComponent("Pasteboard", isDirectory: true)
        bridge.approve = { _ in true }
        bridge.freeSpace = { _ in 3_000_000_000 }
        let pairing = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(pairing)?.token)
        func leftovers() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: bridge.inbox.path).count) ?? 0 }

        let huge = try await run(bridge, model, "put", ["Demo local:/Proyectos", "enorme.bin", String(CLIBridge.uploadLimit + 1)], token: token)
        XCTAssertEqual(message(huge)?.ok, false, "Over the hard limit")
        XCTAssertNil(message(huge)?.awaitingUpload, "Refused before a byte is asked for")
        let noRoom = try await run(bridge, model, "put", ["Demo local:/Proyectos", "grande.bin", "2500000000"], token: token)
        XCTAssertEqual(message(noRoom)?.ok, false, "Would leave less than the margin free: \(message(noRoom)?.error ?? "")")
        XCTAssertEqual(leftovers(), 0)

        let short = try await run(bridge, model, "put", ["Demo local:/Proyectos", "corto.txt", "100"], token: token, upload: Data("solo esto".utf8))
        XCTAssertEqual(message(short, 1)?.ok, false, "Fewer bytes than announced")
        XCTAssertEqual(leftovers(), 0, "A failed upload leaves nothing behind")
    }

    func testAStaleOrRepeatedRequestIsRefused() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        bridge.approve = { _ in true }
        let pairing = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(pairing)?.token)
        let stale = try await run(bridge, model, "accounts", token: token, at: Date().addingTimeInterval(-CLIRequest.freshness - 5))
        XCTAssertEqual(message(stale)?.ok, false)
        XCTAssertTrue(message(stale)?.error?.contains("hora") == true, message(stale)?.error ?? "")

        // The very same link, opened twice: the second is a replay.
        let companion = try Companion()
        let request = CLIRequest(command: "accounts", arguments: [], port: companion.port, nonce: freshNonce()).signed(with: token)
        async let first = companion.exchange()
        await bridge.handle(request, model: model)
        let firstFrames = try await first
        XCTAssertEqual(message(firstFrames)?.ok, true)
        async let second = companion.exchange()
        await bridge.handle(request, model: model)
        let secondFrames = try await second
        let replay = message(secondFrames)
        XCTAssertEqual(replay?.ok, false); XCTAssertNil(replay?.lines)
    }

    func testPairingCannotBeSpammed() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        var clock = Date()
        bridge.now = { clock }
        var asked = 0
        var answer: CheckedContinuation<Bool, Never>?
        bridge.approve = { _ in asked += 1; return await withCheckedContinuation { answer = $0 } }
        let ignored = { await bridge.handle(CLIRequest(command: "pair", arguments: [], port: 1, nonce: self.freshNonce()), model: model) }

        let companion = try Companion()
        async let frames = companion.exchange()
        let pending = Task { await bridge.handle(CLIRequest(command: "pair", arguments: [], port: companion.port, nonce: self.freshNonce()), model: model) }
        for _ in 0..<2_000 where answer == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(asked, 1)
        await ignored(); await ignored()
        XCTAssertEqual(asked, 1, "One question on screen at a time")
        answer?.resume(returning: false)
        await pending.value
        let refusedFrames = try await frames
        XCTAssertEqual(message(refusedFrames)?.ok, false)

        clock += CLIBridge.pairingCooldown - 1
        await ignored()
        XCTAssertEqual(asked, 1, "A refusal is followed by a pause")
        clock += 1
        bridge.approve = { _ in asked += 1; return true }
        let paired = try await run(bridge, model, "pair", token: nil)
        XCTAssertEqual(asked, 2); XCTAssertNotNil(message(paired)?.token)
    }

    func testAnOldTokenMovesFromThePreferencesToTheKeychain() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        try Vault.delete(key: CLIBridge.tokenKey)
        Prefs.defaults.set("antiguo", forKey: CLIBridge.legacyTokenKey)
        let answer = try await run(bridge, model, "accounts", token: "antiguo")
        XCTAssertEqual(message(answer)?.ok, true, "A companion paired before the update keeps working")
        XCTAssertNil(Prefs.defaults.string(forKey: CLIBridge.legacyTokenKey))
        XCTAssertEqual(try Vault.read(String.self, key: CLIBridge.tokenKey), "antiguo")
        let again = try await run(bridge, model, "accounts", token: "antiguo")
        XCTAssertEqual(message(again)?.ok, true, "Read from the Keychain from then on")
    }

    func testJobsAreTheMirrors() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        bridge.approve = { _ in true }
        let pairing = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(pairing)?.token)
        let list = try await run(bridge, model, "jobs", token: token)
        XCTAssertEqual(message(list)?.lines, [])
        let missing = try await run(bridge, model, "jobs", ["run", "Fotos"], token: token)
        XCTAssertEqual(message(missing)?.ok, false)
    }

    func testSavedJobsAreListedFirstAndRunByName() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        bridge.approve = { _ in true }
        let pairing = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(pairing)?.token)
        let file = try temporaryRoot().appendingPathComponent("informe.txt")
        try Data("x".utf8).write(to: file)
        let job = SavedJob(name: "Informe", sources: [.local(file, bookmark: nil)],
                           destination: .remote(accountID: Account.demo.id, itemID: "root", name: "Demo", isFolder: true, location: "Demo"))
        try model.jobs.add(job)
        let list = try await run(bridge, model, "jobs", token: token)
        XCTAssertEqual(message(list)?.lines?.first?.split(separator: "\t").dropFirst().first, "Informe")
        let ran = try await run(bridge, model, "jobs", ["run", "informe"], token: token)
        XCTAssertEqual(message(ran)?.ok, true, message(ran)?.lines?.joined() ?? "")
        XCTAssertNotNil(model.jobs.job(job.id)?.lastBatchID)
        XCTAssertTrue(model.queue.items.contains { $0.batchID == model.jobs.job(job.id)?.lastBatchID })
    }

    func testAJobThatDeletesAtTheDestinationNeedsYes() async throws {
        let model = try demoModel()
        let bridge = CLIBridge()
        bridge.approve = { _ in true }
        let pairing = try await run(bridge, model, "pair", token: nil)
        let token = try XCTUnwrap(message(pairing)?.token)
        let folder = try temporaryRoot().appendingPathComponent("Copia", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
        let job = SavedJob(name: "Espejo", sources: [.local(folder, bookmark: nil)],
                           destination: .remote(accountID: Account.demo.id, itemID: "root", name: "Demo", isFolder: true, location: "Demo"),
                           options: JobOptions(deleteExtraneous: true))
        try model.jobs.add(job)
        let refused = try await run(bridge, model, "jobs", ["run", "Espejo"], token: token)
        XCTAssertEqual(message(refused)?.ok, false)
        XCTAssertTrue(message(refused)?.error?.contains("--yes") == true, message(refused)?.error ?? "")
        XCTAssertNil(model.jobs.job(job.id)?.lastBatchID, "Nothing was queued")
        let confirmed = try await run(bridge, model, "jobs", ["run", "Espejo", "--yes"], token: token)
        XCTAssertEqual(message(confirmed)?.ok, true, message(confirmed)?.error ?? "")
        XCTAssertNotNil(model.jobs.job(job.id)?.lastBatchID)
    }
}
