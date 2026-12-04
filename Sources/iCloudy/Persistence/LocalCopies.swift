import Foundation
import AppKit
import SwiftUI

/// A remote file that also exists on this Mac, and where it came from.
struct LocalCopy: Codable, Equatable, Identifiable {
    enum Origin: String, Codable { case download, upload, preview, mirror }
    let accountID: String
    var fileID: String
    var name: String
    /// Absolute path of the local file, plus the bookmark needed to reach it again under the sandbox.
    var path: String
    var bookmark: Data?
    var size: Int64
    /// Remote modification date when the copy was made, so a stale copy can be told from a current one.
    var remoteModified: Date?
    var savedAt: Date
    var origin: Origin
    var bookmarkRelativePath: String?
    var id: String { LocalCopyIndex.key(accountID: accountID, fileID: fileID) }
    var url: URL { URL(fileURLWithPath: path) }
}

extension LocalCopy {
    enum CodingKeys: String, CodingKey { case accountID, fileID, name, path, bookmark, size, remoteModified, savedAt, origin, bookmarkRelativePath }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try values.decode(String.self, forKey: .accountID)
        fileID = try values.decode(String.self, forKey: .fileID)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try values.decode(String.self, forKey: .path)
        bookmark = try values.decodeIfPresent(Data.self, forKey: .bookmark)
        size = try values.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        remoteModified = try values.decodeIfPresent(Date.self, forKey: .remoteModified)
        savedAt = try values.decodeIfPresent(Date.self, forKey: .savedAt) ?? .distantPast
        bookmarkRelativePath = try values.decodeIfPresent(String.self, forKey: .bookmarkRelativePath)
        origin = try values.decodeIfPresent(String.self, forKey: .origin).flatMap(Origin.init(rawValue:)) ?? .download
    }
}

/// Where a file lives right now, from iCloudy's point of view.
enum LocalCopyStatus: Equatable {
    /// Only in the provider. Nothing of it is on this Mac.
    case cloudOnly
    /// A copy exists on this Mac and the cloud has not changed since it was made.
    case downloaded(LocalCopy)
    /// A copy exists, but the provider reports a newer version: the local file is behind.
    case outdated(LocalCopy)
    case unavailable(LocalCopy)

    var copy: LocalCopy? {
        switch self { case .cloudOnly: return nil; case .downloaded(let copy), .outdated(let copy), .unavailable(let copy): return copy }
    }
    var symbol: String {
        switch self {
        case .unavailable: return "externaldrive.badge.questionmark"
        case .cloudOnly: return "icloud"
        case .downloaded: return "checkmark.circle.fill"
        case .outdated: return "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90.icloud.fill"
        }
    }
    var label: String {
        switch self {
        case .unavailable: return L("Copia local sin acceso: revisa el permiso o conecta el volumen")
        case .cloudOnly: return L("Solo en la nube")
        case .downloaded: return L("Descargado en este Mac")
        case .outdated: return L("Copia local desactualizada")
        }
    }
}

/// Remembers which remote files also exist on this Mac. Entries are created when iCloudy itself puts a file on disk
/// (a download, the source of an upload, or an explicitly saved preview), never by scanning the user's folders.
@MainActor
@Observable
final class LocalCopyIndex {
    private(set) var copies: [String: LocalCopy] = [:]
    private(set) var unavailable: Set<String> = []
    let storeURL: URL
    private var verifying = false
    /// Delay before a coalesced write reaches disk. Every file of a transfer records a copy, and writing the whole
    /// index for each one turned a ten-thousand-file upload into ten thousand growing writes on the main actor.
    var flushDelay: Duration = .seconds(2)
    private var dirty = false
    private var flushTask: Task<Void, Never>?
    /// Why the stored index could not be read, said once when the app starts.
    @ObservationIgnored private(set) var loadError: String?
    /// A background write that failed. Also kept in the diagnostics log.
    @ObservationIgnored var saveFailed: ((String) -> Void)?
    /// Past this many entries, the index looks for copies whose file is gone, once and again each time it grows half
    /// as much again. Nothing else ever removes an entry whose folder is not on screen.
    var pruneThreshold = 2_000
    /// The ceiling once those are gone: past it the oldest entries are forgotten. Their files are left alone.
    var maxEntries = 20_000
    @ObservationIgnored private var prunedAt = 0
    @ObservationIgnored private var pruning: Task<Void, Never>?

    init(storeURL: URL = LocalStore.directory.appendingPathComponent("local-copies.json")) {
        self.storeURL = storeURL
        do { copies = try Snapshot.read(from: storeURL) }
        catch {
            // Starting empty is fine; writing that empty index over bytes a later version might read is not.
            let kept = try? LocalStore.setAside(storeURL)
            loadError = L("No se pudo leer qué archivos tienes en el Mac: \(error.localizedDescription) Las marcas verdes empiezan vacías.")
                + (kept.map { " " + L("El archivo original se conserva en \($0.path).") } ?? "")
            Diagnostics.record(DiagnosticRecord(.error, stage: DiagnosticStage.store, error: error, message: "local-copies.json unreadable; set aside"))
        }
        pruneIfNeeded()
    }
    nonisolated static func key(accountID: String, fileID: String) -> String { accountID + "\u{1F}" + fileID }

    func status(for file: CloudFile, accountID: String) -> LocalCopyStatus {
        // Folders are never marked: iCloudy cannot tell whether everything inside is still present and current.
        guard !file.isFolder, let copy = copies[Self.key(accountID: accountID, fileID: file.id)] else { return .cloudOnly }
        if unavailable.contains(copy.id) { return .unavailable(copy) }
        if let remote = file.modified, let saved = copy.remoteModified, remote > saved.addingTimeInterval(1) { return .outdated(copy) }
        return .downloaded(copy)
    }
    func record(_ original: LocalCopy) {
        var copy = original
        if copy.bookmarkRelativePath == nil, let bookmark = copy.bookmark {
            var stale = false
            if let root = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) {
                let base = root.resolvingSymlinksInPath().path
                let path = copy.url.resolvingSymlinksInPath().path
                if path.hasPrefix(base + "/") { copy.bookmarkRelativePath = String(path.dropFirst(base.count + 1)) }
            }
        }
        copies[copy.id] = copy; unavailable.remove(copy.id)
        persist(coalesce: true)
        pruneIfNeeded()
    }
    func forget(accountID: String, fileID: String) {
        copies[Self.key(accountID: accountID, fileID: fileID)] = nil
        persist()
    }
    func removeAccount(_ accountID: String) {
        copies = copies.filter { $0.value.accountID != accountID }
        persist()
    }
    /// Forgets every local copy. The files themselves are left alone: this only clears what iCloudy remembers.
    func clear() {
        copies = [:]; unavailable = []
        persist()
    }
    var totalBytes: Int64 { copies.values.reduce(0) { $0 + $1.size } }

    /// Drops entries whose file the user has since moved or deleted. Runs off the main actor and only for the files
    /// currently on screen, so browsing never pays for the whole index.
    func verify(_ files: [CloudFile], accountID: String) {
        guard !verifying else { return }
        let candidates = files.compactMap { copies[Self.key(accountID: accountID, fileID: $0.id)] }
        guard !candidates.isEmpty else { return }
        verifying = true
        Task { [weak self] in
            let checked = (try? await blockingIO { candidates.map { ($0, Self.resolve($0)) } }) ?? []
            guard let self else { return }
            self.verifying = false
            for (original, result) in checked where self.copies[original.id] == original {
                switch result {
                case .available(let updated): self.copies[original.id] = updated; self.unavailable.remove(original.id)
                case .missing: self.copies[original.id] = nil; self.unavailable.remove(original.id)
                case .unavailable: self.unavailable.insert(original.id)
                }
            }
            self.persist()
        }
    }
    /// Forgets the copies whose file is gone, in the background, when the index has grown past what it held at the
    /// last pass; then, if still above `maxEntries`, the oldest. An entry changed meanwhile is left as it is.
    func pruneIfNeeded() {
        guard pruning == nil, copies.count > max(pruneThreshold, prunedAt + prunedAt / 2) else { return }
        let candidates = Array(copies.values)
        pruning = Task { [weak self] in
            let gone = (try? await blockingIO { candidates.filter { if case .missing = Self.resolve($0) { return true } else { return false } } }) ?? []
            guard let self else { return }
            for copy in gone where copies[copy.id] == copy { copies[copy.id] = nil; unavailable.remove(copy.id) }
            if copies.count > maxEntries {
                for copy in copies.values.sorted(by: { $0.savedAt < $1.savedAt }).prefix(copies.count - maxEntries) {
                    copies[copy.id] = nil; unavailable.remove(copy.id)
                }
            }
            prunedAt = copies.count
            pruning = nil
            persist()
        }
    }
    /// Waits for a pass of `pruneIfNeeded` under way. For tests.
    func settlePruning() async { await pruning?.value }
    enum Resolution { case available(LocalCopy), missing, unavailable }
    nonisolated static func resolve(_ copy: LocalCopy) -> Resolution {
        var updated = copy
        var scopedURL: URL?
        var scoped = false
        defer { if scoped { scopedURL?.stopAccessingSecurityScopedResource() } }
        if let bookmark = copy.bookmark {
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) else { return .unavailable }
            scopedURL = resolved; scoped = resolved.startAccessingSecurityScopedResource()
            guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]) else { return .unavailable }
            if values.isRegularFile == true { updated.path = resolved.path }
            else if let relative = copy.bookmarkRelativePath, !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") {
                updated.path = resolved.appendingPathComponent(relative).path
            }
            // Old folder bookmarks do not contain the child's relative path. Preserve the record if the
            // folder moved instead of claiming the inaccessible child was deleted.
            if stale, let renewed = try? resolved.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) { updated.bookmark = renewed }
        }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: updated.path)
            return .available(updated)
        } catch {
            let error = error as NSError
            guard copy.bookmark == nil, !updated.path.hasPrefix("/Volumes/"),
                  error.domain == NSCocoaErrorDomain, error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError else { return .unavailable }
            // A missing mount or inaccessible parent is not evidence that this file was deleted.
            guard (try? FileManager.default.contentsOfDirectory(atPath: updated.url.deletingLastPathComponent().path)) != nil else { return .unavailable }
            return .missing
        }
    }
    func remap(_ change: RemoteIdentityChange, accountID: String) {
        var updated: [String: LocalCopy] = [:]
        for var copy in copies.values {
            if copy.accountID == accountID {
                copy.fileID = change.id(copy.fileID)
                if copy.fileID == change.newID { copy.name = change.name }
            }
            updated[copy.id] = copy
        }
        copies = updated; persist()
    }
    /// Opens the Finder on the local file, resolving the bookmark first so the sandbox grants access.
    func reveal(_ copy: LocalCopy) -> Bool {
        var scope: URL?
        var accessed = false
        defer { if accessed { scope?.stopAccessingSecurityScopedResource() } }
        if let bookmark = copy.bookmark {
            var stale = false
            scope = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            accessed = scope?.startAccessingSecurityScopedResource() ?? false
        }
        guard case .available(let updated) = Self.resolve(copy) else { return false }
        record(updated)
        NSWorkspace.shared.activateFileViewerSelecting([updated.url])
        return true
    }

    /// Writes now, or soon. A coalesced write is scheduled; anything the user would notice losing writes at once.
    private func persist(coalesce: Bool = false) {
        guard coalesce else { flushTask?.cancel(); flushTask = nil; dirty = false; write(); return }
        dirty = true
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            guard let delay = self?.flushDelay else { return }
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.flushTask = nil
            self.flush()
        }
    }
    /// Writes whatever is pending. Called before the process exits, so a transfer that just finished is not forgotten.
    func flush() {
        guard dirty else { return }
        dirty = false
        write()
    }
    private func write() {
        Snapshot.write(copies, to: storeURL) { [weak self] error in
            Diagnostics.record(DiagnosticRecord(.error, stage: DiagnosticStage.store, error: error, message: "local-copies.json not written"))
            self?.saveFailed?(L("No se pudo guardar qué archivos tienes en el Mac: \(error.localizedDescription)"))
        }
    }
}

/// What the index looks like on disk.
///
/// Bookmarks live in a table of their own because every file of a folder upload is given the same one, and a copy
/// per entry turned the index of a large transfer into tens of megabytes that were read and rewritten in full.
private struct Snapshot: Codable {
    var copies: [Entry] = []
    var bookmarks: [String: Data] = [:]

    struct Entry: Codable {
        var accountID: String, fileID: String, name: String, path: String
        var bookmarkID: String?
        var bookmarkRelativePath: String?
        /// Written by versions that kept a bookmark inside every entry. Still read, never written again.
        var bookmark: Data?
        var size: Int64, remoteModified: Date?, savedAt: Date, origin: String
    }
    private static func digest(_ data: Data) -> String {
        String(data.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
    }
    /// Empty when there is no file. Throws when there is one and neither shape reads it.
    static func read(from url: URL) throws -> [String: LocalCopy] {
        // A file written before bookmarks were shared is a plain array; both shapes are accepted.
        let current = Result { try LocalStore.read(StoreEnvelope<Snapshot>.self, from: url) }
        if case .success(let envelope) = current {
            guard let snapshot = envelope?.items, !snapshot.copies.isEmpty else { return [:] }
            let restored = snapshot.copies.map { entry in
                LocalCopy(accountID: entry.accountID, fileID: entry.fileID, name: entry.name, path: entry.path,
                          bookmark: entry.bookmark ?? entry.bookmarkID.flatMap { snapshot.bookmarks[$0] },
                          size: entry.size, remoteModified: entry.remoteModified, savedAt: entry.savedAt,
                          origin: LocalCopy.Origin(rawValue: entry.origin) ?? .download, bookmarkRelativePath: entry.bookmarkRelativePath)
            }
            return Dictionary(restored.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        }
        guard let legacy = try? LocalStore.read([LocalCopy].self, from: url) else { _ = try current.get(); return [:] }
        return Dictionary(legacy.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
    }
    static func write(_ copies: [String: LocalCopy], to url: URL, failed: @escaping @MainActor @Sendable (Error) -> Void) {
        var snapshot = Snapshot()
        for copy in copies.values {
            var id: String?
            if let bookmark = copy.bookmark {
                let key = digest(bookmark)
                snapshot.bookmarks[key] = bookmark
                id = key
            }
            snapshot.copies.append(Entry(accountID: copy.accountID, fileID: copy.fileID, name: copy.name,
                                         path: copy.path, bookmarkID: id, bookmarkRelativePath: copy.bookmarkRelativePath, bookmark: nil, size: copy.size,
                                         remoteModified: copy.remoteModified, savedAt: copy.savedAt,
                                         origin: copy.origin.rawValue))
        }
        StoreWriter.shared.later(StoreEnvelope(snapshot), to: url, failed: failed)
    }
}

/// The badge shown next to a file: filled when the file is on this Mac, hollow when it only lives in the cloud.
struct LocalCopyBadge: View {
    let status: LocalCopyStatus
    var size: CGFloat = 13
    var body: some View {
        Image(systemName: status.symbol)
            .font(.system(size: size))
            .foregroundStyle(tint)
            .help(help)
            .accessibilityLabel(status.label)
    }
    private var tint: Color {
        switch status {
        case .cloudOnly: return .secondary
        case .downloaded: return .green
        case .outdated: return .orange
        case .unavailable: return .orange
        }
    }
    private var help: String {
        guard let copy = status.copy else { return L("Solo en la nube. iCloudy no ha descargado este archivo.") }
        switch status {
        case .unavailable: return L("Copia local sin acceso: revisa el permiso o conecta el volumen")
        case .outdated: return L("Copia local desactualizada en \(copy.path). La versión de la nube es más reciente.")
        default: return L("Descargado en este Mac: \(copy.path)")
        }
    }
}
