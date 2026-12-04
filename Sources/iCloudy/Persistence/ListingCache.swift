import Foundation
import CryptoKit

/// Last known listing of each remote folder. A folder opens instantly from here while the provider is asked again in
/// the background; when the network is down the user still sees what was there. Metadata only, never contents.
@MainActor
final class ListingCache {
    let directory: URL
    /// Listings above this size are not cached: they are rare and would make the JSON slow to decode on the main actor.
    var maxItems = 5000
    var enabled = true {
        didSet { if !enabled { clear() } }
    }
    var maxTotalItems = 20_000
    var maxListings = 256
    var maxBytes = 10 * 1024 * 1024
    var maxAge: TimeInterval = 7 * 86400
    private var dates: [String: Date] = [:]
    private var memory: [String: [CloudFile]] = [:]
    /// The encoded size of each listing in memory, as it was written or read: pruning adds these up instead of
    /// encoding every listing again each time one is added.
    private var sizes: [String: Int] = [:]
    /// Disk work happens one piece at a time, in the order it was asked for. Two quick refreshes of the same folder
    /// used to race, and the older listing could be the one that stayed on disk.
    private var lastWrite: Task<Void, Never>?
    private func enqueue(_ work: @escaping @Sendable () -> Void) {
        let previous = lastWrite
        lastWrite = Task.detached(priority: .utility) { await previous?.value; work() }
    }
    /// Lets tests wait for the disk to catch up.
    func settle() async { await lastWrite?.value }

    init(directory: URL = LocalStore.directory.appendingPathComponent("Listings", isDirectory: true)) {
        self.directory = directory
    }
    private static func digest(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32).description }
    private func accountDirectory(_ accountID: String) -> URL { directory.appendingPathComponent(Self.digest(accountID), isDirectory: true) }
    private func fileURL(_ accountID: String, _ parent: String) -> URL { accountDirectory(accountID).appendingPathComponent(Self.digest(parent) + ".json") }
    private func key(_ accountID: String, _ parent: String) -> String { accountID + "\u{1F}" + parent }

    /// Memory first, then the disk, read here and now. For callers that cannot wait; `load` reads the disk elsewhere.
    func cached(accountID: String, parent: String) -> [CloudFile]? {
        // Decrypted names of an encrypted vault never touch the disk.
        guard enabled, !CryptomatorVaults.isVaultAccount(accountID) else { return nil }
        if let files = cachedInMemory(accountID: accountID, parent: parent) { return files }
        let key = key(accountID, parent)
        forget(key)
        guard let read = Self.readDisk(fileURL(accountID, parent), maxAge: maxAge, maxBytes: maxBytes, maxItems: min(maxItems, maxTotalItems)) else { return nil }
        adopt(read, key: key)
        return read.files
    }
    /// Only what this run already holds: never touches the disk.
    func cachedInMemory(accountID: String, parent: String) -> [CloudFile]? {
        guard enabled, !CryptomatorVaults.isVaultAccount(accountID) else { return nil }
        let key = key(accountID, parent)
        guard let files = memory[key], let date = dates[key], Date().timeIntervalSince(date) <= maxAge else { return nil }
        return files
    }
    /// The same as `cached`, with the file read and decoded off the main thread: up to `maxBytes` of JSON.
    func load(accountID: String, parent: String) async -> [CloudFile]? {
        guard enabled, !CryptomatorVaults.isVaultAccount(accountID) else { return nil }
        if let files = cachedInMemory(accountID: accountID, parent: parent) { return files }
        let url = fileURL(accountID, parent), age = maxAge, bytes = maxBytes, items = min(maxItems, maxTotalItems)
        guard let read = try? await blockingIO({ Self.readDisk(url, maxAge: age, maxBytes: bytes, maxItems: items) }) else { return nil }
        // A listing stored while the disk was being read is newer than the file.
        if let files = cachedInMemory(accountID: accountID, parent: parent) { return files }
        guard enabled else { return nil }
        adopt(read, key: key(accountID, parent))
        return read.files
    }
    /// What one cached file holds, if it is young, small and short enough to use.
    private struct DiskListing: Sendable { let files: [CloudFile], date: Date, size: Int }
    nonisolated private static func readDisk(_ url: URL, maxAge: TimeInterval, maxBytes: Int, maxItems: Int) -> DiskListing? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = values.contentModificationDate, Date().timeIntervalSince(date) <= maxAge,
              let size = values.fileSize, size <= maxBytes,
              let files = try? LocalStore.read([CloudFile].self, from: url), files.count <= maxItems else { return nil }
        return DiskListing(files: files, date: date, size: size)
    }
    private func adopt(_ read: DiskListing, key: String) {
        memory[key] = read.files; dates[key] = read.date; sizes[key] = read.size
        pruneMemory()
    }
    private func forget(_ key: String) { memory[key] = nil; dates[key] = nil; sizes[key] = nil }
    /// Bytes the listings in memory take, as encoded. For tests.
    var memoryBytes: Int { memory.keys.reduce(0) { $0 + (sizes[$1] ?? 0) } }
    func store(_ files: [CloudFile], accountID: String, parent: String) {
        guard enabled, !CryptomatorVaults.isVaultAccount(accountID) else { return }
        guard files.count <= min(maxItems, maxTotalItems),
              let encoded = try? JSONEncoder().encode(files), encoded.count <= maxBytes else { invalidate(accountID: accountID, parent: parent); return }
        memory[key(accountID, parent)] = files
        dates[key(accountID, parent)] = Date()
        sizes[key(accountID, parent)] = encoded.count
        pruneMemory()
        let url = fileURL(accountID, parent)
        let directory = directory, items = maxTotalItems, bytes = maxBytes, age = maxAge, listings = maxListings
        enqueue {
            try? LocalStore.save(files, to: url)
            Self.pruneDisk(directory, items: items, bytes: bytes, age: age, listings: listings)
        }
    }
    func invalidate(accountID: String, parent: String) {
        forget(key(accountID, parent))
        let url = fileURL(accountID, parent)
        enqueue { try? FileManager.default.removeItem(at: url) }
    }
    /// Disconnecting an account must leave no trace of its file names on disk.
    func removeAll(accountID: String) {
        for key in memory.keys where key.hasPrefix(accountID + "\u{1F}") { forget(key) }
        let directory = accountDirectory(accountID)
        enqueue { try? FileManager.default.removeItem(at: directory) }
    }
    func clear() {
        memory.removeAll(); dates.removeAll(); sizes.removeAll()
        let directory = directory
        enqueue { try? FileManager.default.removeItem(at: directory) }
    }
    private func pruneMemory() {
        var items = 0, bytes = 0
        for (position, key) in dates.keys.sorted(by: { dates[$0]! > dates[$1]! }).enumerated() {
            guard let files = memory[key] else { dates[key] = nil; sizes[key] = nil; continue }
            items += files.count; bytes += sizes[key] ?? maxBytes
            if position >= maxListings || items > maxTotalItems || bytes > maxBytes || Date().timeIntervalSince(dates[key]!) > maxAge {
                forget(key)
            }
        }
    }
    nonisolated private static func pruneDisk(_ directory: URL, items limit: Int, bytes budget: Int, age: TimeInterval, listings: Int) {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isSymbolicLinkKey]) else { return }
        var entries: [(URL, Date, Int)] = []
        for case let url as URL in walker where url.pathExtension == "json" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isSymbolicLinkKey]), values.isSymbolicLink != true else { continue }
            entries.append((url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0))
        }
        var items = 0, bytes = 0
        for (position, entry) in entries.sorted(by: { $0.1 > $1.1 }).enumerated() {
            let (url, date, size) = entry
            if position >= listings || Date().timeIntervalSince(date) > age || size > budget || bytes + size > budget {
                try? FileManager.default.removeItem(at: url); continue
            }
            guard let files = try? LocalStore.read([CloudFile].self, from: url), items + files.count <= limit else {
                try? FileManager.default.removeItem(at: url); continue
            }
            items += files.count; bytes += size
        }
    }

}
