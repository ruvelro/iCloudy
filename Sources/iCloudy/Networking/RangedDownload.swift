import Foundation

/// The pieces of a ranged GET that do not depend on a provider: the headers asked with, how an answer is read back,
/// and what to keep as the version a resumed request must still be talking about.
enum RangedDownload {
    /// What an answer to a request for the bytes from `offset` on means for the bytes already kept.
    enum Disposition: Equatable {
        /// 206 starting exactly at `offset`: the body continues the partial.
        case append
        /// 200: the server ignored the range, or `If-Range` found another version. The body is the whole file.
        case restart
        /// 206 starting anywhere else, which cannot be stitched to what is kept.
        case misplaced
        /// Not content: an error, a refusal or a redirect left unfollowed. The body explains why.
        case refusal
    }

    static func disposition(status: Int, contentRange: String?, offset: Int64) -> Disposition {
        switch status {
        case 206: return range(contentRange)?.start == offset ? .append : .misplaced
        case 200..<300: return .restart
        default: return .refusal
        }
    }

    /// `Content-Range: bytes 100-199/1000`, with `*` for an unknown length.
    static func range(_ header: String?) -> (start: Int64, end: Int64, total: Int64?)? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), header.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/", maxSplits: 1)
        let bounds = parts.first?.split(separator: "-", maxSplits: 1) ?? []
        guard bounds.count == 2, let start = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(bounds[1].trimmingCharacters(in: .whitespaces)), start >= 0, end >= start else { return nil }
        let total = parts.count == 2 ? Int64(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        return (start, end, total)
    }

    /// The validator `If-Range` can carry: a strong ETag, or else the Last-Modified date. A weak ETag is not allowed
    /// there (RFC 9110 §13.1.5), and a server would answer every resumed request with the whole file.
    static func validator(of response: HTTPURLResponse?) -> String? {
        if let etag = response?.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces), !etag.isEmpty, !etag.hasPrefix("W/") { return etag }
        if let modified = response?.value(forHTTPHeaderField: "Last-Modified")?.trimmingCharacters(in: .whitespaces), !modified.isEmpty { return modified }
        return nil
    }

    /// Asks for the bytes from `offset` to `last` (to the end when nil). From zero to the end it is a plain GET.
    static func apply(_ request: inout URLRequest, from offset: Int64, through last: Int64?, ifRange: String?) {
        guard offset > 0 || last != nil else { return }
        request.setValue("bytes=\(offset)-" + (last.map(String.init) ?? ""), forHTTPHeaderField: "Range")
        if let ifRange { request.setValue(ifRange, forHTTPHeaderField: "If-Range") }
    }

    /// Statuses after which the same request is worth sending again, from where the bytes stopped.
    /// The same ones a block of a chunked upload is sent again after (`ResumableSessionUpload`).
    static func isTransient(status: Int) -> Bool { [408, 429, 500, 502, 503, 504].contains(status) }
    static func isTransient(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .dnsLookupFailed].contains(code)
    }

    /// How many times in a row a download may fail without a single new byte before it gives up. A failure after
    /// bytes arrived starts the count again, so a long download over a poor link keeps going while it advances.
    static let attempts = 4
    /// And how many requests one download may make at most, however much each advanced.
    static let requestLimit = 64
}

/// Receives one ranged GET as it arrives, into the partial file or into memory. A download task would throw away
/// whatever came before a dropped connection; this keeps every byte, so the next request asks only for the rest.
final class RangeReceiver: RedirectGuard, URLSessionDataDelegate, @unchecked Sendable {
    enum Sink { case file(FileHandle), memory(limit: Int) }
    private let lock = NSLock()
    private let sink: Sink
    private let inMemory: Bool
    private let offset: Int64
    private let maxBytes: Int64?
    private let report: (Int64, Int64) -> Void
    /// Read where the receiver is made, inside the job that asked for the bytes; nil outside the queue.
    private let throttle = TaskThrottle(TransferThrottle.active?.download)
    private var continuation: CheckedContinuation<Void, Error>?
    private var state = State()
    private struct State {
        var response: HTTPURLResponse?
        var disposition = RangedDownload.Disposition.refusal
        var start: Int64 = 0
        var received: Int64 = 0
        var expected: Int64 = 0
        var body = Data()
        var exceeded = false
        var filled = false
        var failure: Error?
    }

    /// `offset` is where the request asked the bytes to start. `report` gets the bytes held so far and the total.
    init(sink: Sink, offset: Int64, maxBytes: Int64? = nil, report: @escaping (Int64, Int64) -> Void = { _, _ in }) {
        self.sink = sink; self.offset = offset; self.maxBytes = maxBytes; self.report = report
        if case .memory = sink { inMemory = true } else { inMemory = false }
    }

    var response: HTTPURLResponse? { lock.withLock { state.response } }
    var disposition: RangedDownload.Disposition { lock.withLock { state.disposition } }
    /// Where the bytes this answer carried begin in the file: `offset` for a 206, zero for a 200.
    var start: Int64 { lock.withLock { state.start } }
    var received: Int64 { lock.withLock { state.received } }
    /// The bytes now held: everything before `start` plus what arrived.
    var held: Int64 { lock.withLock { state.start + state.received } }
    /// The answer's body when it was not content, bounded, so the provider's explanation survives.
    var refusalBody: Data { lock.withLock { state.body } }
    var exceededLimit: Bool { lock.withLock { state.exceeded } }
    /// The memory sink got all it asked for and stopped the transfer itself.
    var filled: Bool { lock.withLock { state.filled } }
    /// A write to the partial that failed (a full disk); the transfer was stopped for it.
    var writeFailure: Error? { lock.withLock { state.failure } }
    var memory: Data { lock.withLock { state.body } }

    /// Runs `request` to the end, or until the receiver stops it. Cancelling the calling task cancels the transfer.
    func run(_ request: URLRequest, on session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        let disposition = RangedDownload.disposition(status: http.statusCode, contentRange: http.value(forHTTPHeaderField: "Content-Range"), offset: offset)
        let start: Int64 = disposition == .append ? offset : 0
        let announced = RangedDownload.range(http.value(forHTTPHeaderField: "Content-Range"))?.total
            ?? (http.expectedContentLength >= 0 ? start + http.expectedContentLength : 0)
        lock.withLock { state.response = http; state.disposition = disposition; state.start = start; state.expected = announced }
        switch disposition {
        case .misplaced:
            completionHandler(.cancel); return
        case .append, .restart:
            if let maxBytes, announced > maxBytes { lock.withLock { state.exceeded = true }; completionHandler(.cancel); return }
            if case .file(let handle) = sink {
                // Whatever lies past where this answer starts is not part of it: a 200 starts the file again.
                do { try handle.truncate(atOffset: UInt64(start)); try handle.seek(toOffset: UInt64(start)) }
                catch { lock.withLock { state.failure = error }; completionHandler(.cancel); return }
            }
            if inMemory, disposition == .restart, offset > 0 {
                // Into memory, a whole file instead of a slice of it would be read for nothing.
                completionHandler(.cancel); return
            }
        case .refusal: break
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (disposition, held, expected) = lock.withLock { (state.disposition, state.start + state.received, state.expected) }
        guard disposition == .append || disposition == .restart else {
            lock.withLock { if state.body.count < 64 * 1024 { state.body.append(data.prefix(64 * 1024 - state.body.count)) } }
            return
        }
        let arrived = held + Int64(data.count)
        if let maxBytes, arrived > maxBytes { lock.withLock { state.exceeded = true }; dataTask.cancel(); return }
        switch sink {
        case .file(let handle):
            do { try handle.write(contentsOf: data) }
            catch { lock.withLock { state.failure = error }; dataTask.cancel(); return }
            lock.withLock { state.received += Int64(data.count) }
        case .memory(let limit):
            let full = lock.withLock { () -> Bool in
                state.body.append(data.prefix(limit - state.body.count))
                state.received = Int64(state.body.count)
                state.filled = state.body.count >= limit
                return state.filled
            }
            if full { dataTask.cancel(); return }
        }
        report(arrived, max(expected, arrived))
        throttle?.pass(Int64(data.count), of: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        // A transfer the receiver stopped on purpose ended as it should; the caller reads why from the flags.
        let stopped = lock.withLock { state.filled || state.exceeded || state.failure != nil || state.disposition == .misplaced
            || (inMemory && state.disposition == .restart && offset > 0) }
        if let error, !stopped { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}

extension CloudSession {
    /// Downloads `file` with ranged GETs that survive a failure. Into a queue partial (`ResumableDownload`) the bytes
    /// already there from an earlier attempt are kept and the first request asks only for the rest; anywhere else
    /// the download goes to a hidden sibling that is moved into place when complete. Either way a dropped
    /// connection, a 5xx, a 408 or a 429 is followed by a request for `Range: bytes=<held>-`, with `If-Range` set to
    /// the version the bytes came from when the server named one. A 206 is appended, a 200 (the range ignored, or
    /// the validator no longer matching) replaces everything, and a 206 that starts elsewhere or a 416 start over
    /// from zero. Checking size and checksum stays with `CloudAPI`, over the whole assembled file.
    func downloadResuming(_ file: CloudFile, to destination: URL, maxBytes: Int64?, progress: @escaping (Int64, Int64) -> Void,
                          request make: (_ offset: Int64, _ validator: String?) async throws -> URLRequest) async throws {
        let keep = ResumableDownload.isPartial(destination)
        let target = keep ? destination : destination.deletingLastPathComponent().appendingPathComponent(".icloudy-" + UUID().uuidString + ".part")
        var offset: Int64 = 0
        if keep { offset = try await blockingIO { try ResumableDownload.prepare(destination, for: file) } }
        else {
            let path = target.path
            try await blockingIO {
                guard FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CloudError.message(L("No se pudo preparar la descarga."))
                }
            }
        }
        var complete = false
        defer { if !keep && !complete { try? FileManager.default.removeItem(at: target) } }
        var validator = keep && offset > 0 ? ResumableDownload.validator(of: destination) : nil
        let total = file.size
        var failures = 0, requests = 0
        var authorization: String?, answered = false
        while true {
            try Task.checkCancellation()
            // What the listing says is the whole file is already here: only the check is left.
            if let total, offset > 0, offset == total { break }
            requests += 1
            guard requests <= RangedDownload.requestLimit else { throw CloudError.message(L("El servidor no termina de enviar el archivo.")) }
            var request = try await make(offset, offset > 0 ? validator : nil)
            // The answer to a 401 is for the next request only: a renewed token is in the cache by now, and a Digest
            // header is computed afresh for every request.
            if let header = authorization { request.setValue(header, forHTTPHeaderField: "Authorization"); authorization = nil }
            Diagnostics.stamp(&request, account: account)
            let handle = try FileHandle(forWritingTo: target)
            let base = offset
            let receiver = RangeReceiver(sink: .file(handle), offset: offset, maxBytes: maxBytes) { bytes, expected in
                Task { @MainActor in progress(bytes, total ?? expected) }
            }
            var failure: Error?
            do { try await receiver.run(request, on: session) } catch { failure = error }
            try? handle.close()
            if receiver.exceededLimit { throw CloudError.message(L("La vista previa supera el límite de descarga autorizado.")) }
            try Task.checkCancellation()
            if let error = receiver.writeFailure { throw error }
            let response = receiver.response
            switch receiver.disposition {
            case .append, .restart:
                // Content again: a token that expires an hour into a long download is renewed again, not taken as revoked.
                answered = false
                offset = receiver.held
                if let found = RangedDownload.validator(of: response), found != validator {
                    validator = found
                    if keep { let url = destination; try? await blockingIO { ResumableDownload.setValidator(found, of: url) } }
                }
            case .misplaced:
                // Bytes from somewhere else cannot be stitched on: the next request asks for the whole file.
                try await truncate(target); offset = 0; validator = nil
                failures += 1
                guard failures < RangedDownload.attempts else { throw CloudError.message(L("El servidor devolvió un avance no válido.")) }
                continue
            case .refusal: break
            }
            if let failure {
                // A dropped connection keeps what arrived; the next request carries on from there.
                guard RangedDownload.isTransient(failure) else { throw failure }
                failures = offset > base ? 1 : failures + 1
                guard failures < RangedDownload.attempts else { throw failure }
                let delay = blockRetryDelay(failures - 1, nil)
                Diagnostics.retrying(account, method: request.httpMethod ?? "GET", url: request.url, status: nil, attempt: failures, delay: delay)
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            guard let http = response else { throw CloudError.message(L("Respuesta HTTP no válida.")) }
            switch http.statusCode {
            case 200..<300:
                // A 206 that stopped short of the listed size (a server that caps ranges) is asked for the rest.
                if http.statusCode == 206, let total, offset < total {
                    failures = offset > base ? 0 : failures + 1
                    guard failures < RangedDownload.attempts else { throw CloudError.message(L("El servidor devolvió un avance no válido.")) }
                    continue
                }
                complete = true
            case 401:
                guard !answered else {
                    if tokenProvider == nil { expireSession(); throw CloudError.sessionExpired(nil) }
                    try HTTP.validate(http, data: receiver.refusalBody)
                    throw CloudError.message(L("Respuesta HTTP no válida."))
                }
                answered = true
                if let url = request.url, let header = try await answer(http, method: request.httpMethod ?? "GET", url: url) { authorization = header }
                else if tokenProvider == nil { authorization = account.cloud.authorizationScheme + " " + (try await token(force: true)) }
                else { try HTTP.validate(http, data: receiver.refusalBody) }
                continue
            case 412 where offset > 0, 416 where offset > 0:
                // The version the bytes came from is gone, or they already reach past the end: from zero again.
                try await truncate(target); offset = 0; validator = nil
                failures += 1
                guard failures < RangedDownload.attempts else {
                    try HTTP.validate(http, data: receiver.refusalBody)
                    throw CloudError.message(L("Respuesta HTTP no válida."))
                }
                continue
            default:
                if RangedDownload.isTransient(status: http.statusCode) {
                    failures = offset > base ? 1 : failures + 1
                    if failures < RangedDownload.attempts {
                        let delay = blockRetryDelay(failures - 1, http)
                        Diagnostics.retrying(account, method: request.httpMethod ?? "GET", url: request.url, status: http.statusCode, attempt: failures, delay: delay)
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                }
                try HTTP.validate(http, data: receiver.refusalBody)
                throw CloudError.message(L("Respuesta HTTP no válida."))
            }
            if complete { break }
        }
        complete = true
        progress(offset, max(total ?? offset, offset))
        guard !keep else { return }
        let ready = target
        try await blockingIO { try FileManager.default.moveItem(at: ready, to: destination) }
    }

    /// Bytes `range` of a file, read into memory with one ranged GET per try. A dropped connection or a transient
    /// refusal is asked again for what is still missing; a server that answers with the whole file instead of a
    /// slice beyond its first byte is refused, because reading it all to keep a piece is what streaming avoids.
    func readRange(_ range: Range<Int64>, request make: (_ offset: Int64, _ last: Int64) async throws -> URLRequest) async throws -> Data {
        guard !range.isEmpty else { return Data() }
        var data = Data()
        var failures = 0
        var authorization: String?, answered = false
        while Int64(data.count) < Int64(range.count) {
            try Task.checkCancellation()
            let offset = range.lowerBound + Int64(data.count)
            var request = try await make(offset, range.upperBound - 1)
            // The answer to a 401 is for the next request only: a renewed token is in the cache by now, and a Digest
            // header is computed afresh for every request.
            if let header = authorization { request.setValue(header, forHTTPHeaderField: "Authorization"); authorization = nil }
            Diagnostics.stamp(&request, account: account)
            let receiver = RangeReceiver(sink: .memory(limit: Int(range.upperBound - offset)), offset: offset)
            var failure: Error?
            do { try await receiver.run(request, on: session) } catch { failure = error }
            try Task.checkCancellation()
            let before = data.count
            switch receiver.disposition {
            case .append: data.append(receiver.memory); answered = false
            case .restart:
                guard offset == 0 else { throw CloudError.message(L("Este servidor no permite leer un archivo por partes.")) }
                data.append(receiver.memory)
            case .misplaced: throw CloudError.message(L("El servidor devolvió un avance no válido."))
            case .refusal: break
            }
            if let failure {
                guard RangedDownload.isTransient(failure) else { throw failure }
                failures = data.count > before ? 1 : failures + 1
                guard failures < RangedDownload.attempts else { throw failure }
                try await Task.sleep(for: .seconds(blockRetryDelay(failures - 1, nil)))
                continue
            }
            guard let http = receiver.response else { throw CloudError.message(L("Respuesta HTTP no válida.")) }
            switch http.statusCode {
            case 200..<300:
                // The end of the file came before the end of the range: what there is, is all there is.
                if data.count == before || receiver.disposition == .restart { return data }
            case 401:
                guard !answered else {
                    if tokenProvider == nil { expireSession(); throw CloudError.sessionExpired(nil) }
                    try HTTP.validate(http, data: receiver.refusalBody)
                    throw CloudError.message(L("Respuesta HTTP no válida."))
                }
                answered = true
                if let url = request.url, let header = try await answer(http, method: request.httpMethod ?? "GET", url: url) { authorization = header }
                else if tokenProvider == nil { authorization = account.cloud.authorizationScheme + " " + (try await token(force: true)) }
                else { try HTTP.validate(http, data: receiver.refusalBody) }
            case 416: return data
            default:
                failures += 1
                guard RangedDownload.isTransient(status: http.statusCode), failures < RangedDownload.attempts else {
                    try HTTP.validate(http, data: receiver.refusalBody)
                    throw CloudError.message(L("Respuesta HTTP no válida."))
                }
                try await Task.sleep(for: .seconds(blockRetryDelay(failures - 1, http)))
            }
        }
        return data
    }

    private func truncate(_ url: URL) async throws {
        try await blockingIO {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
        }
    }
}
