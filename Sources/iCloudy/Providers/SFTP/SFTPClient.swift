import Foundation

/// SFTP version 3, the one every server speaks, over the channel `SSHTransport` opens. Requests carry an id and
/// answers can come back in any order, which is what lets reads and writes be pipelined instead of waiting a round
/// trip per block: with the 16 requests kept in flight here a download runs at the link's speed rather than at the
/// latency's.
actor SFTPClient {
    private let transport: SSHTransport
    private var nextID: UInt32 = 0
    private var started = false
    /// Extensions the server announced with its version; `posix-rename@openssh.com` and `statvfs@openssh.com` matter.
    private(set) var extensions: [String: String] = [:]
    /// Answers that arrived while another request was being waited for.
    private var parked: [UInt32: (type: UInt8, body: Data)] = [:]

    /// The account this session belongs to, for the diagnostic log, and the last request sent, which names a failure.
    private let diagnosticsAccount: String?
    private var lastVerb = ""

    init(transport: SSHTransport, account: String? = nil) { self.transport = transport; self.diagnosticsAccount = account }
    var hostKey: Data? { get async { await transport.hostKey } }

    enum Packet {
        static let initialize: UInt8 = 1, version: UInt8 = 2, open: UInt8 = 3, close: UInt8 = 4, read: UInt8 = 5, write: UInt8 = 6
        static let lstat: UInt8 = 7, fstat: UInt8 = 8, setstat: UInt8 = 9, opendir: UInt8 = 11, readdir: UInt8 = 12
        static let remove: UInt8 = 13, mkdir: UInt8 = 14, rmdir: UInt8 = 15, realpath: UInt8 = 16, stat: UInt8 = 17, rename: UInt8 = 18
        static let status: UInt8 = 101, handle: UInt8 = 102, data: UInt8 = 103, name: UInt8 = 104, attrs: UInt8 = 105
        static let extended: UInt8 = 200, extendedReply: UInt8 = 201
    }
    struct Attributes {
        var size: UInt64?
        var permissions: UInt32?
        var modified: Date?
        var isDirectory: Bool { permissions.map { $0 & 0o170000 == 0o040000 } ?? false }
        var isSymbolicLink: Bool { permissions.map { $0 & 0o170000 == 0o120000 } ?? false }
        init(size: UInt64? = nil, permissions: UInt32? = nil, modified: Date? = nil) {
            self.size = size; self.permissions = permissions; self.modified = modified
        }
        init(reading reader: inout SSHReader) throws {
            let flags = try reader.uint32()
            if flags & 0x1 != 0 { size = try reader.uint64() }
            if flags & 0x2 != 0 { _ = try reader.uint32(); _ = try reader.uint32() }
            if flags & 0x4 != 0 { permissions = try reader.uint32() }
            if flags & 0x8 != 0 { _ = try reader.uint32(); modified = Date(timeIntervalSince1970: TimeInterval(try reader.uint32())) }
            if flags & 0x8000_0000 != 0 {
                for _ in 0..<(try reader.uint32()) { _ = try reader.string(); _ = try reader.string() }
            }
        }
    }
    struct Entry { let name: String; let attributes: Attributes }

    /// What the server said no to, in its own words when it gave any, and in ours otherwise.
    struct Refusal: LocalizedError {
        let code: UInt32
        let message: String
        var errorDescription: String? {
            switch code {
            case 1: return L("Fin del archivo.")
            case 2: return L("El servidor SFTP no encuentra ese elemento.") + detail
            case 3: return L("El servidor SFTP no da permiso para esa operación.") + detail
            case 8: return L("El servidor SFTP no admite esa operación.") + detail
            default: return message.isEmpty ? L("El servidor SFTP rechazó la operación (código \(code)).") : L("El servidor SFTP rechazó la operación: ") + message
            }
        }
        private var detail: String { message.isEmpty ? "" : " (" + message + ")" }
        var isNotFound: Bool { code == 2 }
        var isEOF: Bool { code == 1 }
    }

    // MARK: - Session

    func start() async throws {
        guard !started else { return }
        try await transport.connect()
        var writer = SSHWriter()
        writer.byte(Packet.initialize); writer.uint32(3)
        try await sendRaw(writer.data)
        var (type, reader) = try await receiveRaw()
        guard type == Packet.version else { throw CloudError.message(L("El servidor SFTP no respondió a la negociación de versión.")) }
        let version = try reader.uint32()
        guard version >= 3 else { throw CloudError.message(L("El servidor habla SFTP versión \(version); iCloudy necesita la 3 o superior.")) }
        while !reader.isAtEnd { extensions[try reader.text()] = try reader.text() }
        started = true
    }
    func close() async {
        await transport.close()
        started = false; parked.removeAll()
    }
    /// One request at a time from the outside, in arrival order, the same rule `FTPSession` follows: the actor is
    /// reentrant at every `await`, and two listings sharing the channel would read each other's answers.
    private var lastOperation: Task<Void, Never>?
    private func exclusive<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = lastOperation
        let operation = Task<T, Error> {
            await previous?.value
            try Task.checkCancellation()
            return try await work()
        }
        lastOperation = Task { _ = try? await operation.value }
        return try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
    }
    /// Whether the server announced an extension. The work handed to `exclusive` runs outside the actor and asks here.
    private func supports(_ name: String) -> Bool { extensions[name] != nil }
    /// Reconnects once when the connection went away between operations; a failure inside an operation drops the
    /// session, because answers may still be in flight for requests nobody is waiting for any more.
    private func withSession<T>(_ work: () async throws -> T) async throws -> T {
        try await start()
        do { return try await work() }
        catch let error as Refusal {
            Diagnostics.sftp(lastVerb, host: transport.host, account: diagnosticsAccount, status: Int(error.code), error: error)
            throw error
        }
        catch is CancellationError { await close(); throw CancellationError() }
        catch {
            Diagnostics.sftp(lastVerb, host: transport.host, account: diagnosticsAccount, error: error)
            await close()
            throw error
        }
    }

    // MARK: - Framing

    private func sendRaw(_ body: Data) async throws {
        var writer = SSHWriter()
        writer.uint32(UInt32(body.count)); writer.raw(body)
        try await transport.write(writer.data)
    }
    private func receiveRaw() async throws -> (UInt8, SSHReader) {
        var head = SSHReader(try await transport.read(atLeast: 4))
        let length = Int(try head.uint32())
        guard length >= 1, length <= 1 << 26 else { throw SSHReader.Malformed() }
        var reader = SSHReader(try await transport.read(atLeast: length))
        return (try reader.byte(), reader)
    }
    /// Sends one request and returns its id.
    private func request(_ type: UInt8, _ fill: (inout SSHWriter) -> Void) async throws -> UInt32 {
        nextID &+= 1
        let id = nextID
        lastVerb = Diagnostics.sftpVerb(type)
        // Blocks of a transfer are left out even at the detailed level: thousands of them would bury everything else.
        if ![Packet.read, Packet.write, Packet.readdir].contains(type) {
            Diagnostics.sftp(lastVerb, host: transport.host, account: diagnosticsAccount)
        }
        var writer = SSHWriter()
        writer.byte(type); writer.uint32(id)
        fill(&writer)
        try await sendRaw(writer.data)
        return id
    }
    /// The answer to `id`, parking anything that arrives for another request in the meantime.
    private func response(_ id: UInt32) async throws -> (type: UInt8, reader: SSHReader) {
        if let parked = parked.removeValue(forKey: id) { return (parked.type, SSHReader(parked.body)) }
        while true {
            try Task.checkCancellation()
            var (type, reader) = try await receiveRaw()
            let arrived = try reader.uint32()
            if arrived == id { return (type, reader) }
            parked[arrived] = (type, reader.rest())
            // A pathological server could answer with ids nobody asked for; the parking lot must not grow forever.
            guard parked.count < 4096 else { throw SSHReader.Malformed() }
        }
    }
    /// Reads a STATUS answer and throws unless it is OK.
    private func status(_ id: UInt32) async throws {
        var answer = try await response(id)
        guard answer.type == Packet.status else { throw SSHReader.Malformed() }
        let code = try answer.reader.uint32()
        let message = (try? answer.reader.text()) ?? ""
        guard code == 0 else { throw Refusal(code: code, message: message) }
    }
    private func handle(_ id: UInt32) async throws -> Data {
        var answer = try await response(id)
        if answer.type == Packet.handle { return try answer.reader.string() }
        guard answer.type == Packet.status else { throw SSHReader.Malformed() }
        throw Refusal(code: try answer.reader.uint32(), message: (try? answer.reader.text()) ?? "")
    }
    private func closeHandle(_ handle: Data) async throws {
        try await status(try await request(Packet.close) { $0.string(handle) })
    }

    // MARK: - Paths and listings

    func realpath(_ path: String) async throws -> String {
        try await exclusive { try await self.withSession {
            var answer = try await self.response(try await self.request(Packet.realpath) { $0.string(path) })
            guard answer.type == Packet.name, try answer.reader.uint32() >= 1 else { throw CloudError.message(L("El servidor SFTP no resolvió la ruta «\(path)».")) }
            return try answer.reader.text()
        } }
    }
    func stat(_ path: String) async throws -> Attributes {
        try await exclusive { try await self.withSession {
            var answer = try await self.response(try await self.request(Packet.stat) { $0.string(path) })
            if answer.type == Packet.attrs { return try Attributes(reading: &answer.reader) }
            guard answer.type == Packet.status else { throw SSHReader.Malformed() }
            throw Refusal(code: try answer.reader.uint32(), message: (try? answer.reader.text()) ?? "")
        } }
    }
    func list(_ path: String) async throws -> [Entry] {
        try await exclusive { try await self.withSession {
            let handle = try await self.handle(try await self.request(Packet.opendir) { $0.string(path) })
            var entries: [Entry] = []
            do { try await self.readEntries(handle, into: &entries) }
            catch {
                // The handle is closed before the error goes up; whether that close succeeds no longer matters.
                try? await self.closeHandle(handle)
                throw error
            }
            try await self.closeHandle(handle)
            return entries
        } }
    }
    private func readEntries(_ handle: Data, into entries: inout [Entry]) async throws {
            while true {
                try Task.checkCancellation()
                var answer = try await self.response(try await self.request(Packet.readdir) { $0.string(handle) })
                if answer.type == Packet.status {
                    let code = try answer.reader.uint32()
                    if code == 1 { break }
                    throw Refusal(code: code, message: (try? answer.reader.text()) ?? "")
                }
                guard answer.type == Packet.name else { throw SSHReader.Malformed() }
                for _ in 0..<(try answer.reader.uint32()) {
                    let name = try answer.reader.text()
                    _ = try answer.reader.string()
                    let attributes = try Attributes(reading: &answer.reader)
                    if name != ".", name != ".." { entries.append(Entry(name: name, attributes: attributes)) }
                }
            }
    }
    func mkdir(_ path: String) async throws {
        try await exclusive { try await self.withSession {
            try await self.status(try await self.request(Packet.mkdir) { $0.string(path); $0.uint32(0) })
        } }
    }
    /// SETSTAT with the permissions attribute alone: the size, the owner and the dates are left as they are.
    func setPermissions(_ path: String, mode: UInt32) async throws {
        try await exclusive { try await self.withSession {
            try await self.status(try await self.request(Packet.setstat) { $0.string(path); $0.uint32(0x4); $0.uint32(mode & 0o7777) })
        } }
    }
    func remove(_ path: String) async throws {
        try await exclusive { try await self.withSession { try await self.status(try await self.request(Packet.remove) { $0.string(path) }) } }
    }
    func rmdir(_ path: String) async throws {
        try await exclusive { try await self.withSession { try await self.status(try await self.request(Packet.rmdir) { $0.string(path) }) } }
    }
    /// The plain RENAME of version 3 refuses to replace an existing target; OpenSSH's extension behaves like rename(2).
    /// Both are refused for a target that exists on the servers that matter, which is what the callers check first.
    func rename(_ from: String, to: String) async throws {
        try await exclusive { try await self.withSession {
            if await self.supports("posix-rename@openssh.com") {
                try await self.status(try await self.request(Packet.extended) { $0.string("posix-rename@openssh.com"); $0.string(from); $0.string(to) })
            } else {
                try await self.status(try await self.request(Packet.rename) { $0.string(from); $0.string(to) })
            }
        } }
    }
    /// Puts a finished upload in place of `path`. OpenSSH's posix-rename replaces the target in one step, as
    /// rename(2) does; plain RENAME refuses an existing target, so on servers without the extension the old file is
    /// removed first, which leaves a short moment with neither.
    func replace(_ path: String, with temporary: String) async throws {
        try await exclusive { try await self.withSession {
            if await self.supports("posix-rename@openssh.com") {
                try await self.status(try await self.request(Packet.extended) { $0.string("posix-rename@openssh.com"); $0.string(temporary); $0.string(path) })
                return
            }
            var answer = try await self.response(try await self.request(Packet.stat) { $0.string(path) })
            if answer.type == Packet.attrs {
                try await self.status(try await self.request(Packet.remove) { $0.string(path) })
            } else if answer.type == Packet.status, try answer.reader.uint32() != 2 {
                throw SSHReader.Malformed()
            }
            try await self.status(try await self.request(Packet.rename) { $0.string(temporary); $0.string(path) })
        } }
    }
    /// Whether the server copies files by itself: OpenSSH's `copy-data`, announced by its sftp-server since 9.0.
    func copiesOnServer() async throws -> Bool {
        try await exclusive { try await self.withSession { await self.supports("copy-data") } }
    }
    /// Copies `source` into a new file at `target` without the bytes crossing the network: both are opened and the
    /// server is asked to copy from one handle to the other, from offset 0 to the end (length 0). The target is
    /// opened with EXCL, so an existing file is refused rather than overwritten, and a failed copy removes it again.
    func copy(_ source: String, to target: String) async throws {
        try await exclusive { try await self.withSession {
            let reader = try await self.handle(try await self.request(Packet.open) { $0.string(source); $0.uint32(0x1); $0.uint32(0) })
            let writer: Data
            // WRITE | CREAT | EXCL
            do { writer = try await self.handle(try await self.request(Packet.open) { $0.string(target); $0.uint32(0x2 | 0x8 | 0x20); $0.uint32(0) }) }
            catch { try? await self.closeHandle(reader); throw error }
            do {
                try await self.status(try await self.request(Packet.extended) {
                    $0.string("copy-data"); $0.string(reader); $0.uint64(0); $0.uint64(0); $0.string(writer); $0.uint64(0)
                })
            } catch {
                try? await self.closeHandle(reader); try? await self.closeHandle(writer)
                try? await self.status(try await self.request(Packet.remove) { $0.string(target) })
                throw error
            }
            try await self.closeHandle(reader)
            try await self.closeHandle(writer)
        } }
    }
    /// Free and total bytes of the file system under `path`, when the server implements OpenSSH's extension.
    func statvfs(_ path: String) async throws -> (total: Int64, free: Int64)? {
        try await exclusive { try await self.withSession {
            guard await self.supports("statvfs@openssh.com") else { return nil }
            var answer = try await self.response(try await self.request(Packet.extended) { $0.string("statvfs@openssh.com"); $0.string(path) })
            guard answer.type == Packet.extendedReply else { return nil }
            _ = try answer.reader.uint64()                      // f_bsize
            let fragment = try answer.reader.uint64()           // f_frsize
            let blocks = try answer.reader.uint64()             // f_blocks
            _ = try answer.reader.uint64()                      // f_bfree
            let available = try answer.reader.uint64()          // f_bavail
            guard fragment > 0, blocks > 0 else { return nil }
            return (Int64(clamping: blocks * fragment), Int64(clamping: available * fragment))
        } }
    }

    // MARK: - Transfers

    static let blockSize = 32 * 1024
    static let inFlight = 16

    /// Downloads with `inFlight` reads outstanding; the answers are consumed in the order they were asked for, so
    /// the file is written front to back whatever order the server chose.
    /// With `start`, the bytes before it are already in `destination` and the read carries on from there; with
    /// `keepPartial`, what arrived before a failure stays in `destination` for the next attempt to continue.
    func download(_ path: String, to destination: URL, from start: Int64 = 0, keepPartial: Bool = false, maxBytes: Int64?,
                  progress: @Sendable @escaping (Int64) -> Void) async throws {
        try await exclusive { try await self.withSession {
            let handle = try await self.handle(try await self.request(Packet.open) { $0.string(path); $0.uint32(1); $0.uint32(0) })
            do { try await self.readFile(handle, to: destination, from: start, keepPartial: keepPartial, maxBytes: maxBytes, progress: progress) }
            catch { try? await self.closeHandle(handle); throw error }
            try await self.closeHandle(handle)
        } }
    }
    /// Up to `length` bytes from `offset`, fewer when the file ends first, with the same pipelined reads as a
    /// download. For the media player, which asks for one stretch at a time.
    func read(_ path: String, at offset: Int64, length: Int) async throws -> Data {
        try await exclusive { try await self.withSession {
            let handle = try await self.handle(try await self.request(Packet.open) { $0.string(path); $0.uint32(1); $0.uint32(0) })
            do {
                let data = try await self.readStretch(handle, at: offset, length: length)
                try await self.closeHandle(handle)
                return data
            } catch { try? await self.closeHandle(handle); throw error }
        } }
    }
    private func readStretch(_ handle: Data, at start: Int64, length: Int) async throws -> Data {
        var data = Data()
        var next = UInt64(max(0, start))
        let end = next + UInt64(length)
        var outstanding: [UInt32] = []
        var finished = false
        while true {
            // Keep `inFlight` reads out until the stretch has been asked for whole.
            while !finished, outstanding.count < Self.inFlight, next < end {
                let size = UInt32(min(UInt64(Self.blockSize), end - next))
                let at = next
                outstanding.append(try await request(Packet.read) { $0.string(handle); $0.uint64(at); $0.uint32(size) })
                next += UInt64(size)
            }
            guard !outstanding.isEmpty else { break }
            try Task.checkCancellation()
            var answer = try await self.response(outstanding.removeFirst())
            if answer.type == Packet.status {
                let code = try answer.reader.uint32()
                guard code == 1 else { throw Refusal(code: code, message: (try? answer.reader.text()) ?? "") }
                finished = true
                continue
            }
            guard answer.type == Packet.data else { throw SSHReader.Malformed() }
            let chunk = try answer.reader.string()
            if chunk.isEmpty || finished { finished = true; continue }
            data.append(chunk)
            // A short read before the end: the requests already out point past the gap, so they are drained and the
            // rest is asked for again from where this one stopped.
            let reached = UInt64(max(0, start)) + UInt64(data.count)
            if reached < next, chunk.count < Self.blockSize {
                for id in outstanding { _ = try? await self.response(id) }
                outstanding.removeAll()
                next = reached
            }
        }
        return data
    }
    private func readFile(_ handle: Data, to destination: URL, from start: Int64, keepPartial: Bool, maxBytes: Int64?,
                          progress: @Sendable @escaping (Int64) -> Void) async throws {
            if start == 0 || !FileManager.default.fileExists(atPath: destination.path) {
                FileManager.default.createFile(atPath: destination.path, contents: nil)
            }
            let file = try FileHandle(forWritingTo: destination)
            var complete = false
            defer {
                try? file.close()
                if !complete, !keepPartial { try? FileManager.default.removeItem(at: destination) }
            }
            // Whatever lies past the resumed offset was never confirmed in order, so it is cut and fetched again.
            try file.truncate(atOffset: UInt64(max(0, start)))
            try file.seek(toOffset: UInt64(max(0, start)))
            var written: Int64 = max(0, start)
            var offset = UInt64(max(0, start))
            if start > 0 { progress(written) }
            var outstanding: [UInt32] = []
            var finished = false
            for _ in 0..<Self.inFlight { outstanding.append(try await askRead(handle, at: offset)); offset += UInt64(Self.blockSize) }
            while !outstanding.isEmpty {
                try Task.checkCancellation()
                var answer = try await self.response(outstanding.removeFirst())
                if answer.type == Packet.status {
                    let code = try answer.reader.uint32()
                    guard code == 1 else { throw Refusal(code: code, message: (try? answer.reader.text()) ?? "") }
                    finished = true
                    continue
                }
                guard answer.type == Packet.data else { throw SSHReader.Malformed() }
                let chunk = try answer.reader.string()
                if chunk.isEmpty { finished = true; continue }
                try DownloadBudget.check(written + Int64(chunk.count), maximum: maxBytes)
                try await TransferThrottle.download(chunk.count)
                try file.write(contentsOf: chunk)
                written += Int64(chunk.count)
                progress(written)
                // A short read that is not the end means the server gave less than asked; the next request already
                // points past it, so the gap is fetched again from where this one stopped.
                if chunk.count < Self.blockSize, !finished {
                    offset = UInt64(written)
                    for id in outstanding { _ = try? await self.response(id) }
                    outstanding.removeAll()
                }
                if !finished { outstanding.append(try await askRead(handle, at: offset)); offset += UInt64(Self.blockSize) }
            }
            complete = true
    }
    /// Asks for the block at `offset`; the answer is collected later, by the id this returns.
    private func askRead(_ handle: Data, at offset: UInt64) async throws -> UInt32 {
        try await request(Packet.read) { $0.string(handle); $0.uint64(offset); $0.uint32(UInt32(Self.blockSize)) }
    }
    /// Uploads with `inFlight` writes outstanding. From the start, the file is created or truncated first. With
    /// `start` and `length`, only that stretch of the source is written, at the same offset, into a file that already
    /// holds what came before: that is how an interrupted upload carries on. When this returns, every byte of the
    /// stretch has been confirmed by the server.
    func upload(_ source: URL, to path: String, from start: Int64 = 0, length: Int64? = nil, progress: @Sendable @escaping (Int64) -> Void) async throws {
        try await exclusive { try await self.withSession {
            let stamp = try UploadSourceStamp(source)
            // CREAT | TRUNC | WRITE from the start; WRITE | CREAT when continuing.
            let flags: UInt32 = start == 0 ? 0x2 | 0x8 | 0x10 : 0x2 | 0x8
            let handle = try await self.handle(try await self.request(Packet.open) { $0.string(path); $0.uint32(flags); $0.uint32(0) })
            do { try await self.writeFile(handle, from: source, start: start, length: length, stamp: stamp, progress: progress) }
            catch { try? await self.closeHandle(handle); throw error }
            try await self.closeHandle(handle)
        } }
    }
    private func writeFile(_ handle: Data, from source: URL, start: Int64, length: Int64?, stamp: UploadSourceStamp,
                           progress: @Sendable @escaping (Int64) -> Void) async throws {
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(max(0, start)))
            var offset = UInt64(max(0, start))
            let end = length.map { UInt64(max(0, start + $0)) } ?? UInt64.max
            var outstanding: [UInt32] = []
            while offset < end {
                try Task.checkCancellation()
                try stamp.validate(source)
                let chunk = try file.read(upToCount: Int(min(UInt64(Self.blockSize), end - offset))) ?? Data()
                if chunk.isEmpty { break }
                try await TransferThrottle.upload(chunk.count)
                let at = offset
                outstanding.append(try await self.request(Packet.write) { $0.string(handle); $0.uint64(at); $0.string(chunk) })
                offset += UInt64(chunk.count)
                if outstanding.count >= Self.inFlight {
                    try await self.status(outstanding.removeFirst())
                    progress(Int64(offset) - Int64(outstanding.count * Self.blockSize))
                }
            }
            for id in outstanding { try await self.status(id) }
            try stamp.validate(source)
            progress(Int64(offset))
    }
}
