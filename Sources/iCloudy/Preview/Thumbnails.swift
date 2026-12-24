import AppKit
import SwiftUI
import CryptoKit

/// Thumbnails for the grid: asked of the provider once, kept in memory for the run and on disk across runs.
///
/// A key names the account, the item and its modification date, so an edited file draws its new picture and the old
/// one is simply never asked for again. A provider that has no thumbnail for an item is not asked twice in a run.
/// Only a few requests go out at once: a folder of five hundred photos must not open five hundred connections.
@MainActor
final class ThumbnailStore {
    /// Points, as the grid draws them; the provider is asked for twice that, for Retina screens.
    static let side = 64
    /// The disk cache's ceiling. Past it the least recently drawn thumbnails go first.
    nonisolated static let diskLimit: Int64 = 500 * 1024 * 1024
    nonisolated static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("iCloudy/Thumbnails", isDirectory: true)
    }

    /// What a key is made of. Cheap to hash, so a cell can ask for its key on every pass without a SHA-256 each time.
    struct Identity: Hashable, Sendable {
        let account: String, file: String, modified: Date?, size: Int64?
        init(_ file: CloudFile, account: Account) { self.account = account.id; self.file = file.id; modified = file.modified; size = file.size }
    }

    var client: ((Account) throws -> CloudAPI)?
    private let memory = NSCache<NSString, NSImage>()
    private var missing: Set<String> = []
    private var keys: [Identity: String] = [:]
    private let limiter = AsyncLimiter(width: 4)
    /// New files written since the disk cache was last trimmed; nil until the first write of a run, which trims too.
    private var writesSincePrune: Int?

    init() { memory.countLimit = 600 }

    static func isEnabled() -> Bool { Prefs.bool(Prefs.thumbnails, default: true) }

    nonisolated static func key(_ file: CloudFile, account: Account) -> String {
        let stamp = file.modified.map { String(Int($0.timeIntervalSince1970)) } ?? "-"
        let raw = [account.id, file.id, stamp, String(file.size ?? -1)].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The key, hashed once per version of a file: a grid redraws its cells far more often than files change.
    func key(_ file: CloudFile, account: Account) -> String {
        let identity = Identity(file, account: account)
        if let key = keys[identity] { return key }
        if keys.count > 20_000 { keys.removeAll(keepingCapacity: true) }
        let key = Self.key(file, account: account)
        keys[identity] = key
        return key
    }

    func wants(_ file: CloudFile, account: Account?) -> Bool {
        guard let account, Self.isEnabled(), account.capabilities.thumbnails, ThumbnailRequest.isCandidate(file) else { return false }
        return !missing.contains(key(file, account: account))
    }

    /// What is already in memory, so a cell scrolled back into view draws at once instead of after a hop.
    func cached(_ file: CloudFile, account: Account) -> NSImage? { memory.object(forKey: key(file, account: account) as NSString) }

    /// Runs in the caller's task, which is the cell's `.task(id:)`: a cell scrolled away cancels its own request,
    /// and one still waiting for a free slot leaves the queue instead of being sent later for nobody.
    func image(for file: CloudFile, account: Account) async -> NSImage? {
        guard wants(file, account: account) else { return nil }
        let key = key(file, account: account)
        if let image = memory.object(forKey: key as NSString) { return image }
        let url = Self.directory.appendingPathComponent(key + ".jpg")
        if let data = try? await blockingIO({ try Self.readTouching(url) }), let image = NSImage(data: data) {
            memory.setObject(image, forKey: key as NSString)
            return image
        }
        let client = client
        let fetched: Data?? = await limiter.run {
            guard !Task.isCancelled, let api = try? client?(account) else { return nil }
            return try? await api.thumbnail(of: file, side: Self.side * 2)
        }
        guard let data = fetched ?? nil, let image = NSImage(data: data) else {
            // Cancelled, in the queue or on the way, is no sign the provider has no thumbnail: it may be asked again.
            if fetched != nil, !Task.isCancelled { missing.insert(key) }
            return nil
        }
        // What arrived is kept even if the cell has gone meanwhile: it was paid for, and the cell may come back.
        memory.setObject(image, forKey: key as NSString)
        _ = try? await blockingIO {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        noteWrite()
        return image
    }

    func clearMemory() { memory.removeAllObjects(); missing = []; keys = [:] }

    /// Trims the disk cache on the first write of a run and every hundred after it, away from the main actor.
    private func noteWrite() {
        let count = (writesSincePrune ?? 99) + 1
        guard count >= 100 else { writesSincePrune = count; return }
        writesSincePrune = 0
        Task.detached(priority: .utility) { Self.prune(Self.directory, limit: Self.diskLimit) }
    }

    /// Reads a cached thumbnail and marks it as just used, so the trim keeps what is still being looked at.
    nonisolated static func readTouching(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    /// Deletes the least recently used files until the folder holds at most `limit` bytes. Returns the bytes left.
    @discardableResult
    nonisolated static func prune(_ directory: URL, limit: Int64) -> Int64 {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return 0 }
        var files: [(url: URL, date: Date, size: Int64)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            files.append((url, values.contentModificationDate ?? .distantPast, Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)))
        }
        var total = files.reduce(0) { $0 + $1.size }
        guard total > limit else { return total }
        for file in files.sorted(by: { $0.date < $1.date }) where total > limit {
            if (try? FileManager.default.removeItem(at: file.url)) != nil { total -= file.size }
        }
        return total
    }
}

/// Runs at most `width` operations at once; the rest wait their turn in order. A waiter whose task is cancelled
/// leaves the queue at once and gets nil, instead of taking a slot later for work nobody wants any more.
@MainActor
final class AsyncLimiter {
    private let width: Int
    private var running = 0
    private var waiting: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextID = 0
    init(width: Int) { self.width = width }

    /// How many callers are queued for a slot.
    var waitingCount: Int { waiting.count }

    @discardableResult
    func run<T>(_ operation: () async -> T) async -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        return await operation()
    }

    private func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if running < width { running += 1; return true }
        let id = nextID
        nextID += 1
        // The handler may run on any thread, so it hops back here; by then the continuation below is queued, since
        // this method keeps the main actor until it suspends inside it.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in self.drop(id) }
        }
    }

    private func drop(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
    }

    /// Hands the slot straight to the next waiter, or frees it.
    private func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().continuation.resume(returning: true) }
    }
}

/// A file's thumbnail where there is one, its icon otherwise and while the thumbnail is on its way.
struct ThumbnailIcon: View {
    let file: CloudFile
    let account: Account?
    let store: ThumbnailStore
    var size: CGFloat = 42
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: CGFloat(ThumbnailStore.side), maxHeight: CGFloat(ThumbnailStore.side))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)
                    .accessibilityHidden(true)
            } else {
                FileIcon(file: file, size: size)
            }
        }
        .frame(height: CGFloat(ThumbnailStore.side))
        .task(id: account.map { ThumbnailStore.Identity(file, account: $0) }) {
            guard let account, store.wants(file, account: account) else { image = nil; return }
            image = store.cached(file, account: account)
            if image == nil { image = await store.image(for: file, account: account) }
        }
    }
}
