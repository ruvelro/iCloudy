import Foundation
import AVFoundation
import UniformTypeIdentifiers

/// Plays a cloud file while it arrives. AVPlayer asks an `AVURLAsset` on a scheme of its own (`icloudy-stream:`)
/// for what it needs, and this delegate answers: the type, the length and that any range can be read, then each
/// stretch of bytes through ranged reads (`CloudAPI.read(file:range:)`) kept in a small cache of blocks that reads a
/// little ahead. Nothing is written to disk. Closing the preview, or the player giving up on a request (a seek),
/// cancels the reads it was waiting for.
final class MediaStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "icloudy-stream"
    typealias Reader = @Sendable (Range<Int64>) async throws -> Data
    /// Where the player's requests are answered from. AVFoundation calls the delegate on it.
    let queue = DispatchQueue(label: "dev.icloudy.media-stream")
    let length: Int64
    let contentType: String
    let url: URL
    let cache: StreamCache
    private let lock = NSLock()
    private var serving: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var invalidated = false

    init(name: String, length: Int64, blockSize: Int64 = 1 << 20, capacity: Int = 24, readAhead: Int = 2, read: @escaping Reader) {
        self.length = length
        contentType = Self.contentType(forName: name)
        let ext = (name as NSString).pathExtension.lowercased()
        url = URL(string: Self.scheme + "://media/" + UUID().uuidString + (ext.isEmpty ? "" : "." + ext))!
        cache = StreamCache(length: length, blockSize: blockSize, capacity: capacity, readAhead: readAhead, read: read)
    }

    /// The uniform type AVFoundation expects in `contentType`, from the name's extension.
    static func contentType(forName name: String) -> String {
        let ext = (name as NSString).pathExtension
        return (ext.isEmpty ? nil : UTType(filenameExtension: ext))?.identifier ?? UTType.data.identifier
    }

    /// The bytes one data request wants: from where it has got to (`current`) to the end of what it asked, or of
    /// the file when it asked for everything that follows. Clamped to the file.
    static func wanted(requestedOffset: Int64, requestedLength: Int, current: Int64, toEnd: Bool, length: Int64) -> Range<Int64> {
        let start = min(max(current, requestedOffset, 0), length)
        let end = toEnd ? length : min(length, requestedOffset + Int64(max(0, requestedLength)))
        return start..<max(start, end)
    }

    /// One stretch of a block that answers part of a request.
    struct Span: Equatable {
        let block: Int64
        /// Within the block.
        let range: Range<Int>
    }
    /// How `wanted` falls on blocks of `blockSize`, in order.
    static func spans(_ wanted: Range<Int64>, blockSize: Int64) -> [Span] {
        guard !wanted.isEmpty, blockSize > 0 else { return [] }
        var spans: [Span] = []
        var offset = wanted.lowerBound
        while offset < wanted.upperBound {
            let block = offset / blockSize
            let blockStart = block * blockSize
            let end = min(wanted.upperBound, blockStart + blockSize)
            spans.append(Span(block: block, range: Int(offset - blockStart)..<Int(end - blockStart)))
            offset = end
        }
        return spans
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.scheme, lock.withLock({ !invalidated }) else { return false }
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = contentType
            information.contentLength = length
            information.isByteRangeAccessSupported = true
        }
        guard let data = loadingRequest.dataRequest else { loadingRequest.finishLoading(); return true }
        let wanted = Self.wanted(requestedOffset: data.requestedOffset, requestedLength: data.requestedLength, current: data.currentOffset,
                                 toEnd: data.requestsAllDataToEndOfResource, length: length)
        let key = ObjectIdentifier(loadingRequest)
        let request = Pending(loadingRequest)
        let cache = cache, blockSize = cache.blockSize
        let task = Task { [weak self] in
            do {
                for span in Self.spans(wanted, blockSize: blockSize) {
                    try Task.checkCancellation()
                    let block = try await cache.block(span.block)
                    try Task.checkCancellation()
                    // The last block of the file may be shorter than the span asked of it.
                    let upper = min(span.range.upperBound, block.count)
                    guard span.range.lowerBound < upper else { throw CloudError.message(L("El archivo terminó antes de lo anunciado.")) }
                    request.value.dataRequest?.respond(with: block.subdata(in: span.range.lowerBound..<upper))
                }
                request.value.finishLoading()
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { request.value.finishLoading(with: error) }
            }
            self?.done(key)
        }
        lock.withLock { serving[key] = task }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        lock.withLock { serving.removeValue(forKey: ObjectIdentifier(loadingRequest)) }?.cancel()
    }

    private func done(_ key: ObjectIdentifier) { lock.withLock { _ = serving.removeValue(forKey: key) } }

    /// Requests being answered now. For the tests.
    var pending: Int { lock.withLock { serving.count } }

    /// Stops everything: the requests being answered and every read in flight. Called when the preview closes.
    func invalidate() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            invalidated = true
            defer { serving = [:] }
            return Array(serving.values)
        }
        for task in tasks { task.cancel() }
        let cache = cache
        Task { await cache.invalidate() }
    }

    /// AVFoundation's requests are not `Sendable`; each is answered by one task, in order.
    private struct Pending: @unchecked Sendable {
        let value: AVAssetResourceLoadingRequest
        init(_ value: AVAssetResourceLoadingRequest) { self.value = value }
    }
}

/// The blocks of one stream: read once, kept for a while (the player often asks the same stretch twice), and the
/// next ones read ahead of the player. A read nobody waits for any more is cancelled.
actor StreamCache {
    nonisolated let length: Int64
    nonisolated let blockSize: Int64
    let capacity: Int
    let readAhead: Int
    private let read: MediaStream.Reader
    private var blocks: [Int64: Data] = [:]
    /// Least recently used first.
    private var recent: [Int64] = []
    private var loading: [Int64: Loading] = [:]
    private var closed = false
    private struct Loading {
        let task: Task<Data, Error>
        var waiters: Set<UUID> = []
    }

    init(length: Int64, blockSize: Int64, capacity: Int, readAhead: Int, read: @escaping MediaStream.Reader) {
        self.length = length; self.blockSize = blockSize; self.capacity = max(1, capacity); self.readAhead = max(0, readAhead); self.read = read
    }

    var blockCount: Int64 { blockSize > 0 ? (length + blockSize - 1) / blockSize : 0 }
    /// What is held and what is on its way. For the tests.
    var held: [Int64] { blocks.keys.sorted() }
    var inFlight: [Int64] { loading.keys.sorted() }

    /// The bytes of block `index`, from the cache or read now; the blocks after it are asked for in the background.
    func block(_ index: Int64) async throws -> Data {
        guard !closed else { throw CancellationError() }
        guard index >= 0, index < blockCount else { throw CloudError.message(L("Se pidió un fragmento fuera del archivo.")) }
        if let data = blocks[index] { touch(index); prefetch(after: index); return data }
        let task = loading[index]?.task ?? begin(index)
        prefetch(after: index)
        let waiter = UUID()
        loading[index]?.waiters.insert(waiter)
        do {
            let data = try await withTaskCancellationHandler { try await task.value } onCancel: {
                Task { await self.abandon(index, waiter: waiter) }
            }
            loading[index]?.waiters.remove(waiter)
            return data
        } catch {
            loading[index]?.waiters.remove(waiter)
            throw error
        }
    }

    /// Cancels every read and forgets every block.
    func invalidate() {
        closed = true
        for entry in loading.values { entry.task.cancel() }
        loading = [:]; blocks = [:]; recent = []
    }

    private func begin(_ index: Int64) -> Task<Data, Error> {
        let range = (index * blockSize)..<min(length, (index + 1) * blockSize)
        let read = read
        let task = Task {
            do {
                let data = try await read(range)
                try Task.checkCancellation()
                guard data.count == range.count else { throw CloudError.message(L("El servidor devolvió un fragmento incompleto.")) }
                self.store(index, data)
                return data
            } catch {
                self.forget(index)
                throw error
            }
        }
        loading[index] = Loading(task: task)
        return task
    }

    private func store(_ index: Int64, _ data: Data) {
        loading[index] = nil
        guard !closed else { return }
        blocks[index] = data
        touch(index)
        while recent.count > capacity { blocks[recent.removeFirst()] = nil }
    }
    private func forget(_ index: Int64) { loading[index] = nil }
    private func touch(_ index: Int64) {
        recent.removeAll { $0 == index }
        recent.append(index)
    }

    /// A waiter gave up (the player seeked away or closed): its read is cancelled once nobody else waits for it.
    private func abandon(_ index: Int64, waiter: UUID) {
        guard var entry = loading[index] else { return }
        entry.waiters.remove(waiter)
        if entry.waiters.isEmpty { entry.task.cancel(); loading[index] = nil }
        else { loading[index] = entry }
    }

    private func prefetch(after index: Int64) {
        guard !closed, readAhead > 0 else { return }
        for next in (index + 1)..<min(blockCount, index + 1 + Int64(readAhead)) where blocks[next] == nil && loading[next] == nil {
            _ = begin(next)
        }
    }
}
