import Foundation
import Combine
import CoreServices

/// Size and modification date of a local file the last time it was uploaded by a mirror.
struct FileStamp: Codable, Equatable {
    let size: Int64
    let modified: Date
}

/// A local folder tied to a remote one. In its original, one-way form the contents are pushed into the cloud and
/// deletions and renames are not mirrored: a removed local file stays in the cloud, a renamed one is uploaded under
/// its new name. In two-way form (`TwoWaySync`) changes travel both ways, against a baseline that records what both
/// sides looked like when they last agreed. In download form (`DownloadMirror`) the local folder is kept as a copy of
/// the remote one, against a baseline of what each file looked like when it was last downloaded.
struct FolderMirror: Identifiable, Codable {
    enum Mode: String, Codable {
        case upload, twoWay, download
        /// Two cloud folders kept in step with each other (`CloudPairEngine`). Experimental.
        case cloudPair
    }
    var id = UUID()
    var mode: Mode = .upload
    /// Two-way and download: what both sides looked like after the last sync, per relative path.
    var baseline: [String: SyncEntry] = [:]
    var lastReport: SyncReport?
    let accountID: String
    var remoteFolderID: String
    /// Human-readable remote location, e.g. "user@example.com / Proyectos / Fotos".
    let remoteName: String
    let localURL: URL
    var bookmark: Data?
    var stamps: [String: FileStamp] = [:]
    /// Stamps taken when the running sync was planned; promoted to `stamps` once that transfer completes.
    var pendingStamps: [String: FileStamp]?
    var lastSync: Date?
    var activeTransferID: UUID?
    var lastError: String?
    var remoteEntries: [String: CloudFile] = [:]
    /// What this mirror never uploads, downloads or deletes. Records written before exclusions existed get the
    /// built-in defaults.
    var exclusions = SyncExclusions()
    /// Paused by the person: nothing is planned or transferred until they resume, across relaunches too.
    var paused = false
    /// Relative paths FSEvents reported while paused, for the sidebar's count. The run on resume compares the whole
    /// folder anyway, so this is never what decides what travels and losing it would lose nothing.
    var changesWhilePaused: Set<String> = []
    /// Conflict policy and the other settings of this mirror.
    var options = MirrorOptions()
    /// Two-way, with the policy set to ask: what the person decided for each conflict, used by the next run.
    var conflictDecisions: [String: ConflictPolicy] = [:]
    /// Two-way, with the policy set to ask: conflicts the last run left alone waiting for a decision.
    var unresolvedConflicts: [String] = []
    /// Download only, while its job runs: the relative path of each tree key the job walks, and what the remote side
    /// of each one looked like when it was planned. The baseline takes them as the job completes them.
    var pendingKeys: [String: String]?
    var pendingRemote: [String: SyncEntry]?
    /// When the last verification pass ran, and what it found.
    var lastVerified: Date?
    var lastVerification: String?
    /// When the schedule last started a run, so a run that found nothing to do is not started again at once.
    var lastScheduledRun: Date?
    /// Pair of clouds only: the second folder. `accountID`, `remoteFolderID` and `peerName` are the first one;
    /// `remoteName` is the second one's location, and `localURL` the scratch folder its copies go through.
    var peerAccountID: String?
    var peerFolderID: String?
    var peerName: String?
}

extension FolderMirror {
    enum CodingKeys: String, CodingKey { case id, mode, baseline, lastReport, accountID, remoteFolderID, remoteName, localURL, bookmark, stamps, pendingStamps, lastSync, activeTransferID, lastError, remoteEntries, exclusions, paused, changesWhilePaused, options, conflictDecisions, unresolvedConflicts, pendingKeys, pendingRemote, lastVerified, lastVerification, lastScheduledRun, peerAccountID, peerFolderID, peerName }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        mode = try values.decodeIfPresent(Mode.self, forKey: .mode) ?? .upload
        baseline = try values.decodeIfPresent([String: SyncEntry].self, forKey: .baseline) ?? [:]
        lastReport = try values.decodeIfPresent(SyncReport.self, forKey: .lastReport)
        accountID = try values.decode(String.self, forKey: .accountID)
        remoteFolderID = try values.decode(String.self, forKey: .remoteFolderID)
        remoteName = try values.decodeIfPresent(String.self, forKey: .remoteName) ?? ""
        localURL = try values.decode(URL.self, forKey: .localURL)
        bookmark = try values.decodeIfPresent(Data.self, forKey: .bookmark)
        stamps = try values.decodeIfPresent([String: FileStamp].self, forKey: .stamps) ?? [:]
        pendingStamps = try values.decodeIfPresent([String: FileStamp].self, forKey: .pendingStamps)
        lastSync = try values.decodeIfPresent(Date.self, forKey: .lastSync)
        activeTransferID = try values.decodeIfPresent(UUID.self, forKey: .activeTransferID)
        lastError = try values.decodeIfPresent(String.self, forKey: .lastError)
        remoteEntries = try values.decodeIfPresent([String: CloudFile].self, forKey: .remoteEntries) ?? [:]
        exclusions = try values.decodeIfPresent(SyncExclusions.self, forKey: .exclusions) ?? SyncExclusions()
        paused = try values.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        changesWhilePaused = try values.decodeIfPresent(Set<String>.self, forKey: .changesWhilePaused) ?? []
        // Settings written by a newer version fall back to the defaults instead of setting the mirror aside.
        options = (try? values.decodeIfPresent(MirrorOptions.self, forKey: .options)) ?? MirrorOptions()
        conflictDecisions = ((try? values.decodeIfPresent([String: String].self, forKey: .conflictDecisions)) ?? nil)?
            .compactMapValues(ConflictPolicy.init(rawValue:)) ?? [:]
        unresolvedConflicts = try values.decodeIfPresent([String].self, forKey: .unresolvedConflicts) ?? []
        pendingKeys = try values.decodeIfPresent([String: String].self, forKey: .pendingKeys)
        pendingRemote = try values.decodeIfPresent([String: SyncEntry].self, forKey: .pendingRemote)
        lastVerified = try values.decodeIfPresent(Date.self, forKey: .lastVerified)
        lastVerification = try values.decodeIfPresent(String.self, forKey: .lastVerification)
        lastScheduledRun = try values.decodeIfPresent(Date.self, forKey: .lastScheduledRun)
        peerAccountID = try values.decodeIfPresent(String.self, forKey: .peerAccountID)
        peerFolderID = try values.decodeIfPresent(String.self, forKey: .peerFolderID)
        peerName = try values.decodeIfPresent(String.self, forKey: .peerName)
    }
}

/// Pure planning: which upload-tree keys can be marked completed because nothing under them changed.
enum MirrorPlanner {
    /// A local tree split by the exclusion rules. `excluded` holds only the outermost excluded items: nothing below an
    /// excluded folder is read at all, which also keeps unreadable system folders such as .Trashes from failing a scan.
    struct LocalScan {
        var stamps: [String: FileStamp] = [:]
        var excluded: [String: FileStamp] = [:]
        /// Both together, for the two-way planner, which partitions them again by the same rules.
        var all: [String: FileStamp] { stamps.merging(excluded) { kept, _ in kept } }
    }
    /// Relative path → stamp for every regular file under `root`. Symlinks are skipped, hidden files are included.
    nonisolated static func stamps(of root: URL) throws -> [String: FileStamp] { try scan(root, exclusions: .none).stamps }
    /// Files the size and age filters leave out go to `excluded` too, judged against `now`.
    nonisolated static func scan(_ root: URL, exclusions: SyncExclusionMatcher, now: Date = Date()) throws -> LocalScan {
        var result = LocalScan()
        let base = root.standardizedFileURL.path
        // A folder the enumerator cannot read is skipped by default, and a skipped folder looks exactly like a deleted
        // one: a sync would carry that "deletion" to the other side. Any read error fails the whole scan instead. Only
        // what the rules exclude is never read, so an unreadable excluded folder such as .Trashes is no failure.
        var unreadable: (url: URL, error: Error)?
        let errorHandler: (URL, Error) -> Bool = { url, error in
            if unreadable == nil { unreadable = (url, error) }
            return false
        }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [], errorHandler: errorHandler) else {
            throw CloudError.message(L("No se puede leer la carpeta \(root.path)."))
        }
        for case let url as URL in enumerator {
            if unreadable != nil { break }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            guard values.isRegularFile == true || values.isDirectory == true else { continue }
            let modified = values.isDirectory == true ? Date(timeIntervalSince1970: 0) : (values.contentModificationDate ?? .distantPast)
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let relative = String(path.dropFirst(base.count + 1))
            let stamp = FileStamp(size: values.isDirectory == true ? -1 : Int64(values.fileSize ?? 0), modified: modified)
            // Parents come before their children, so checking the item alone is enough: an excluded parent was
            // never descended into.
            let name = relative.split(separator: "/").last ?? Substring(relative)
            if exclusions.excludesItself(relative, name: name, isFolder: values.isDirectory == true)
                || (values.isDirectory != true && exclusions.filtersOut(size: stamp.size, modified: stamp.modified, now: now)) {
                result.excluded[relative] = stamp
                if values.isDirectory == true { enumerator.skipDescendants() }
            } else {
                result.stamps[relative] = stamp
            }
        }
        if let unreadable {
            throw CloudError.message(L("No se puede leer «\(unreadable.url.path)»: \(unreadable.error.localizedDescription). No se ha sincronizado nada, para no tomar lo que no se ve por borrado."))
        }
        return result
    }
    /// What a one-way run would mark completed, and whether it has anything to do at all. The run and its dry run
    /// both decide here, so the preview cannot drift from what the sync then does.
    static func oneWayPlan(current: [String: FileStamp], mirror: FolderMirror) -> (completed: Set<String>, nothingNew: Bool) {
        let completed = completedKeys(current: current, previous: mirror.stamps.filter { mirror.remoteEntries["./" + $0.key] != nil })
        let nothingNew = completed.count == current.count + completed.filter({ !current.keys.contains(String($0.dropFirst(2))) }).count
            && current.allSatisfy({ mirror.stamps[$0.key] == $0.value && mirror.remoteEntries["./" + $0.key] != nil }) && mirror.lastSync != nil
        return (completed, nothingNew)
    }
    /// Keys in the upload tree's format ("./a/b.txt", "./a") for unchanged files and for folders whose every file is
    /// unchanged. The root "." is never included, so the transfer always runs and re-checks the remote side.
    static func completedKeys(current: [String: FileStamp], previous: [String: FileStamp]) -> Set<String> {
        var keys: Set<String> = []
        var changedDirectories: Set<String> = []
        var allDirectories: Set<String> = []
        for (path, stamp) in current {
            let unchanged = previous[path] == stamp
            if stamp.size == -1 {
                allDirectories.insert(path)
                if !unchanged { changedDirectories.insert(path) }
            } else if unchanged { keys.insert("./" + path) }
            var components = path.split(separator: "/").map(String.init); components.removeLast()
            var prefix = ""
            for component in components {
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                allDirectories.insert(prefix)
                if !unchanged { changedDirectories.insert(prefix) }
            }
        }
        for directory in allDirectories where !changedDirectories.contains(directory) { keys.insert("./" + directory) }
        return keys
    }
}

/// Recursive FSEvents watcher for one folder; fires on the given queue after the system's own coalescing latency,
/// with the absolute paths of what changed.
final class FolderWatcher {
    /// What the FSEvents callback is handed. The stream keeps this alive and this keeps nothing alive, so an event
    /// already on its way when the watcher goes finds an empty box instead of freed memory.
    /// The callback runs on the FSEvents queue, never on the main thread, so it is `@Sendable`: a closure written in
    /// main-actor code would otherwise belong to the main actor, and Swift 6 stops the app when one runs elsewhere.
    private final class Callback {
        var onChange: (@Sendable ([String]) -> Void)?
        init(_ onChange: @escaping @Sendable ([String]) -> Void) { self.onChange = onChange }
    }
    private var stream: FSEventStreamRef?
    private let callback: Callback
    convenience init(url: URL, latency: TimeInterval = 2, onChange: @escaping @Sendable () -> Void) {
        self.init(url: url, latency: latency, onPaths: { _ in onChange() })
    }
    init(url: URL, latency: TimeInterval = 2, onPaths: @escaping @Sendable ([String]) -> Void) {
        callback = Callback(onPaths)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passRetained(callback).toOpaque(), retain: nil,
                                           release: { info in Unmanaged<Callback>.fromOpaque(info!).release() },
                                           copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        stream = FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
            guard let info else { return }
            // With UseCFTypes the paths arrive as a CFArray of CFStrings.
            let changed = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray) as? [String] ?? []
            Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().onChange?(changed)
        }, &context, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "icloudy.mirror.fsevents"))
            FSEventStreamStart(stream)
        }
    }
    func stop() {
        callback.onChange = nil
        guard let stream else { return }
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        self.stream = nil
    }
    deinit { stop() }
}

@MainActor
@Observable
final class MirrorManager {
    /// Changed only by this manager, here and in its extensions in the other mirror files.
    var mirrors: [FolderMirror] = []
    var persistenceError: String?
    /// Mirrors whose folder changed while a sync was running or waiting for the debounce.
    var pending: Set<UUID> = []
    /// Where every mirror used to live, in one file. Read once to move them into `directory`, then set aside.
    let storeURL: URL
    /// One file per mirror plus the order of the list. A two-way mirror rewrites its baseline after every step,
    /// and with all mirrors in one file that was the whole file, with every baseline in it, on the main thread.
    let directory: URL
    /// Delay before the baseline a two-way run keeps updating reaches the disk. The end of the run writes at once.
    var flushDelay: Duration = .seconds(2)
    @ObservationIgnored private var writtenOrder: [UUID]?
    @ObservationIgnored private var unsaved: Set<UUID> = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    weak var queue: TransferQueue? {
        didSet {
            queue?.uploadExclusions = { [weak self] transfer in self?.exclusions(forTransfer: transfer) }
            queue?.isHeldPaused = { [weak self] transfer in self?.holdsPaused(transfer) ?? false }
        }
    }
    var accountLookup: ((String) -> Account?)?
    /// The schedule's timer, the verification passes under way and the wait for the queue's hold to lift.
    @ObservationIgnored var scheduleTimer: Task<Void, Never>?
    @ObservationIgnored var verifying: Set<UUID> = []
    /// Verification passes that failed, and when: a schedule waits before trying again rather than retrying at once.
    @ObservationIgnored var verificationFailures: [UUID: Date] = [:]
    /// Every sync task of a mirror that has started and not ended, so removing the mirror can cancel the run itself
    /// and not just the next one. Keyed by a token of each task, since a new event schedules another meanwhile.
    @ObservationIgnored private var inFlight: [UUID: [UUID: Task<Void, Never>]] = [:]
    @ObservationIgnored var holdSubscription: AnyCancellable?
    /// Receives two-way and pair runs that moved something, as transfers for the history.
    @ObservationIgnored var didRecordRun: ((Transfer) -> Void)?
    /// How an exact download mirror sends a local copy to the Trash; tests bypass the Finder.
    var trashLocally: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    /// Time to let a burst of file-system events settle before planning a sync.
    var debounce: Duration = .seconds(3)
    /// Tests turn this off: FSEvents on a temporary folder would race the assertions.
    var watching = true
    /// How often a two-way mirror asks the cloud for changes nobody made from this Mac.
    var remotePollInterval: Duration = .seconds(300)
    /// Two-way syncs in progress, and the ones that must run once more because something changed meanwhile.
    var running: Set<UUID> = []
    private var pollers: [UUID: Task<Void, Never>] = [:]
    /// Set by "Sincronizar aplicando los borrados" for the next run only.
    var massDeletionAllowed: Set<UUID> = []
    private var watchers: [UUID: FolderWatcher] = [:]
    private var scopedURLs: [UUID: URL] = [:]
    private var scheduled: [UUID: Task<Void, Never>] = [:]
    var dirty: Set<UUID> = []
    private var subscription: AnyCancellable?
    /// Compiled rules per mirror, dropped whenever the rules change. Case sensitivity follows the local volume.
    private var matchers: [UUID: SyncExclusionMatcher] = [:]
    /// How many changed paths a paused mirror remembers; past this the sidebar just says "more than".
    static let pausedChangesLimit = 1000
    /// The remote trees mirrors keep for the change feeds, by mirror and side, read from `feeds/` on first use.
    @ObservationIgnored var remoteTrees: [UUID: [String: RemoteTreeState]] = [:]
    @ObservationIgnored var loadedTrees: Set<UUID> = []
    /// The longest a mirror follows a change feed without walking the whole remote tree again.
    var fullWalkInterval = RemoteFeed.fullWalkInterval

    init(storeURL: URL = LocalStore.directory.appendingPathComponent("mirrors.json")) {
        self.storeURL = storeURL
        directory = storeURL.deletingPathExtension()
        load()
    }

    // MARK: Persistence

    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private func fileURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    private func load() {
        // A file whose first write is still queued would not be listed yet.
        StoreWriter.shared.flush()
        let manager = FileManager.default
        if !manager.fileExists(atPath: indexURL.path), manager.fileExists(atPath: storeURL.path) { migrateSingleFile(); return }
        let order = (try? LocalStore.read(StoreEnvelope<[UUID]>.self, from: indexURL))?.items ?? []
        let files = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && $0.lastPathComponent != indexURL.lastPathComponent }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var loaded: [FolderMirror] = []
        for file in files {
            do { if let mirror = try LocalStore.read(StoreEnvelope<FolderMirror>.self, from: file)?.items { loaded.append(mirror) } }
            catch {
                // One damaged mirror is set aside on its own; the others are unaffected, which one file could not do.
                let kept = try? LocalStore.setAside(file)
                persistenceError = L("No se pudieron leer los reflejos: \(error.localizedDescription)")
                    + (kept.map { " " + L("El archivo original se conserva en \($0.path).") } ?? "")
            }
        }
        let position = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        mirrors = loaded.enumerated().sorted { a, b in
            (position[a.element.id] ?? order.count + a.offset, a.offset) < (position[b.element.id] ?? order.count + b.offset, b.offset)
        }.map(\.element)
        writtenOrder = order
    }

    /// Moves the mirrors of the single file of earlier versions into a file each, before anything else writes.
    /// The old file is kept beside itself, renamed, once every mirror is safely in its own.
    private func migrateSingleFile() {
        let legacy: [FolderMirror]
        do { legacy = try LocalStore.read([FolderMirror].self, from: storeURL) ?? [] }
        catch {
            let kept = try? LocalStore.setAside(storeURL)
            persistenceError = L("No se pudieron leer los reflejos: \(error.localizedDescription)")
                + (kept.map { " " + L("El archivo original se conserva en \($0.path).") } ?? "")
            return
        }
        mirrors = legacy
        do {
            for mirror in legacy { try StoreWriter.shared.now(StoreEnvelope(mirror), to: fileURL(mirror.id)) }
            // The order goes last: without it the next launch migrates again rather than trust a half-written folder.
            try StoreWriter.shared.now(StoreEnvelope(legacy.map(\.id)), to: indexURL)
            writtenOrder = legacy.map(\.id)
            try FileManager.default.moveItem(at: storeURL, to: storeURL.appendingPathExtension("migrated"))
        } catch {
            persistenceError = L("No se pudieron guardar los reflejos: \(error.localizedDescription)")
        }
    }

    /// Hands these mirrors, and the order of the list if it changed, to the background writer.
    func persist(_ ids: [UUID]) {
        unsaved.subtract(ids)
        persistenceError = nil
        let failed: @MainActor @Sendable (Error) -> Void = { [weak self] error in
            self?.persistenceError = L("No se pudieron guardar los reflejos: \(error.localizedDescription)")
        }
        for id in ids {
            guard let mirror = mirrors.first(where: { $0.id == id }) else { continue }
            StoreWriter.shared.later(StoreEnvelope(mirror), to: fileURL(id), failed: failed)
        }
        let order = mirrors.map(\.id)
        if order != writtenOrder {
            writtenOrder = order
            StoreWriter.shared.later(StoreEnvelope(order), to: indexURL, failed: failed)
        }
    }
    func persist(_ id: UUID) { persist([id]) }

    /// For the baseline of a running two-way sync: written at most once every `flushDelay`.
    func persistSoon(_ id: UUID) {
        unsaved.insert(id)
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            guard let delay = self?.flushDelay else { return }
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            flushTask = nil
            flush()
        }
    }

    /// Writes whatever is waiting. Called at the end of a run and before the process exits.
    func flush() {
        flushTask?.cancel(); flushTask = nil
        guard !unsaved.isEmpty else { return }
        persist(Array(unsaved))
    }

    private func deleteFile(_ id: UUID) {
        unsaved.remove(id)
        let url = fileURL(id)
        // In the file's own turn, after any write of it still queued.
        StoreWriter.shared.enqueue(on: url) { try? FileManager.default.removeItem(at: url) }
    }
    /// Called once the queue exists: watches every folder and runs a cheap catch-up sync for each mirror.
    func start() {
        subscription = queue?.stateChanges.sink { [weak self] _ in self?.noteFailures() }
        for mirror in mirrors { watch(mirror); scheduleSync(mirror.id, immediate: true, resumeInterrupted: true) }
        startSchedules()
    }
    func add(local: URL, account: Account, folder: CloudFile, path: [CloudFile], mode: FolderMirror.Mode = .upload) throws {
        let standardized = local.standardizedFileURL
        guard !mirrors.contains(where: { $0.localURL.standardizedFileURL == standardized && $0.remoteFolderID == folder.id }) else {
            throw CloudError.message(L("Esa carpeta ya se refleja en ese destino."))
        }
        guard !mirrors.contains(where: { $0.localURL.standardizedFileURL == standardized }) else {
            throw CloudError.message(L("Esa carpeta ya se refleja en otro destino. Deja de reflejarla antes de elegir uno nuevo."))
        }
        var mirror = FolderMirror(accountID: account.id, remoteFolderID: folder.id, remoteName: ([account.email] + path.map(\.name) + [folder.name]).joined(separator: " / "), localURL: standardized, bookmark: try? TransferQueue.bookmark(local))
        mirror.mode = mode
        mirrors.append(mirror)
        persist(mirror.id)
        watch(mirror)
        scheduleSync(mirror.id, immediate: true)
    }
    /// A mirror from an imported configuration, as it comes: a paused one waits for the person, the others start.
    /// The import has already left out a folder that is mirrored here.
    func insertImported(_ mirror: FolderMirror) {
        guard !mirrors.contains(where: { $0.id == mirror.id }) else { return }
        mirrors.append(mirror)
        persist(mirror.id)
        guard !mirror.paused else { return }
        watch(mirror)
        scheduleSync(mirror.id, immediate: true)
    }
    func remove(_ id: UUID) {
        let transfer = mirrors.first(where: { $0.id == id })?.activeTransferID
        // A pair's staging folder is its own; the queue's sweep leaves it alone, so it goes with the pair.
        if let pair = mirrors.first(where: { $0.id == id && $0.mode == .cloudPair }), pair.localURL.lastPathComponent.hasPrefix(TransferQueue.pairScratchPrefix) { try? FileManager.default.removeItem(at: pair.localURL) }
        watchers.removeValue(forKey: id)?.stop()
        if let url = scopedURLs.removeValue(forKey: id) { url.stopAccessingSecurityScopedResource() }
        scheduled.removeValue(forKey: id)?.cancel(); dirty.remove(id); pending.remove(id)
        // A two-way or pair run in progress stops too: between steps through `shouldStopRun`, and within a transfer
        // by cancellation.
        for task in (inFlight.removeValue(forKey: id) ?? [:]).values { task.cancel() }
        verificationFailures[id] = nil
        pollers.removeValue(forKey: id)?.cancel(); running.remove(id); massDeletionAllowed.remove(id); matchers[id] = nil
        mirrors.removeAll { $0.id == id }
        if let transfer { queue?.cancel(transfer) }
        deleteFile(id)
        forgetRemoteTrees(id)
        persist([])
    }
    func remap(_ change: RemoteIdentityChange, accountID: String) throws {
        for i in mirrors.indices where mirrors[i].accountID == accountID {
            mirrors[i].remoteFolderID = change.id(mirrors[i].remoteFolderID)
            mirrors[i].remoteEntries = mirrors[i].remoteEntries.mapValues(change.file)
            forgetRemoteTrees(mirrors[i].id)
        }
        persist(mirrors.filter { $0.accountID == accountID }.map(\.id))
    }
    func removeAll(accountID: String) { for mirror in mirrors where mirror.accountID == accountID { remove(mirror.id) } }
    /// Pausing stops planning, puts a running upload on hold in the queue and lets a two-way run finish only the
    /// step it is on. Resuming runs at once: the run compares the whole folder, so it applies everything that
    /// changed meanwhile, including what changed while iCloudy was closed.
    func setPaused(_ paused: Bool, for id: UUID) {
        guard let index = mirrors.firstIndex(where: { $0.id == id }), mirrors[index].paused != paused else { return }
        mirrors[index].paused = paused
        if paused {
            scheduled.removeValue(forKey: id)?.cancel(); pending.remove(id); dirty.remove(id); massDeletionAllowed.remove(id)
            if let active = mirrors[index].activeTransferID, let item = queue?.items.first(where: { $0.id == active }), [.queued, .running].contains(item.state) {
                queue?.cancel(active, pause: true)
            }
        } else {
            mirrors[index].changesWhilePaused = []
        }
        persist(id)
        if !paused { scheduleSync(id, immediate: true) }
    }
    func isPaused(_ id: UUID) -> Bool { mirrors.first { $0.id == id }?.paused == true }
    /// What a running sync asks between two steps: stop when the mirror was paused, and when it was removed, so that
    /// "Dejar de reflejar" does not leave a run uploading and deleting to the end on its own.
    func shouldStopRun(_ id: UUID) -> Bool { mirrors.first { $0.id == id }?.paused ?? true }
    /// Whether `transfer` is the upload of a mirror that is paused: it waits for the mirror, not for "Reanudar todas".
    func holdsPaused(_ transfer: Transfer) -> Bool { mirrors.contains { $0.paused && $0.activeTransferID == transfer.id } }
    /// What FSEvents reported for a mirror. While paused the paths are only noted down, relative to the folder and
    /// without what the rules exclude, so .DS_Store churn does not show up as pending work.
    func noteChanges(_ paths: [String], for id: UUID) {
        guard let index = mirrors.firstIndex(where: { $0.id == id }) else { return }
        guard mirrors[index].paused else { scheduleSync(id, immediate: false); return }
        let mirror = mirrors[index]
        // FSEvents reports real paths (/private/var/…), so the folder is tried both as stored and resolved. The
        // event paths themselves are not resolved: a deleted file has nothing left to resolve.
        let url = resolvedURL(mirror)
        let roots = Set([url.standardizedFileURL.path, url.resolvingSymlinksInPath().path])
        let rules = exclusions(of: mirror)
        var changes = mirror.changesWhilePaused
        for path in paths {
            var path = path
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            guard let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { continue }
            let relative = String(path.dropFirst(root.count + 1))
            guard !rules.excludes(relative, isFolder: false), changes.count < Self.pausedChangesLimit else { continue }
            changes.insert(relative)
        }
        guard changes != mirror.changesWhilePaused else { return }
        mirrors[index].changesWhilePaused = changes
        persist(id)
    }
    func syncNow(_ id: UUID, applyingMassDeletion: Bool = false) {
        // A permission granted to a paused mirror would wait for the resume and apply to a run nobody asked for.
        guard !isPaused(id) else { return }
        if applyingMassDeletion { massDeletionAllowed.insert(id) }
        scheduleSync(id, immediate: true)
    }

    /// Replaces a mirror's rules and syncs again, so whatever a rule no longer covers goes up now. Nothing that a
    /// new rule covers is deleted on either side: it is simply no longer looked at.
    func setExclusions(_ rules: SyncExclusions, for id: UUID) throws {
        guard let index = mirrors.firstIndex(where: { $0.id == id }) else { return }
        guard mirrors[index].exclusions != rules else { return }
        mirrors[index].exclusions = rules
        matchers[id] = nil
        // The kept remote tree was cut by the old rules: the next run walks with the new ones.
        forgetRemoteTrees(id)
        persist(id)
        scheduleSync(id, immediate: true)
    }
    /// Replaces a mirror's settings. A change that alters what the next run would do runs it at once.
    func setOptions(_ options: MirrorOptions, for id: UUID) {
        guard let index = mirrors.firstIndex(where: { $0.id == id }), mirrors[index].options != options else { return }
        let rescheduled = mirrors[index].options.schedule != options.schedule
        mirrors[index].options = options
        persist(id)
        if rescheduled {
            // The default poll gives way to a schedule, and comes back without one.
            pollers.removeValue(forKey: id)?.cancel()
            watchers.removeValue(forKey: id)?.stop()
            watch(mirrors[index])
            if scheduleTimer != nil { armSchedule() }
        }
        scheduleSync(id, immediate: true)
    }
    /// Settles one conflict a two-way run left waiting for the person; the run it starts carries the decision out.
    func decide(_ policy: ConflictPolicy, conflict path: String, for id: UUID) {
        guard let index = mirrors.firstIndex(where: { $0.id == id }), policy != .ask else { return }
        mirrors[index].conflictDecisions[path] = policy
        persist(id)
        scheduleSync(id, immediate: true)
    }
    func exclusions(of mirror: FolderMirror) -> SyncExclusionMatcher {
        if let cached = matchers[mirror.id] { return cached }
        let matcher = mirror.exclusions.matcher(caseInsensitive: SyncExclusions.isCaseInsensitive(resolvedURL(mirror)))
        matchers[mirror.id] = matcher
        return matcher
    }
    private func exclusions(forTransfer transfer: UUID) -> SyncExclusionMatcher? {
        mirrors.first { $0.activeTransferID == transfer }.map(exclusions(of:))
    }

    /// What the sidebar shows next to a mirror.
    func status(of mirror: FolderMirror) -> String {
        if mirror.paused {
            if running.contains(mirror.id) { return L("Deteniéndose al acabar el paso en curso…") }
            let count = mirror.changesWhilePaused.count
            if count >= Self.pausedChangesLimit { return L("En pausa · más de \(Self.pausedChangesLimit) cambios esperando") }
            return count == 0 ? L("En pausa") : L("En pausa · \(count) cambios esperando")
        }
        if running.contains(mirror.id) { return L("Sincronizando en ambos sentidos…") }
        if let active = mirror.activeTransferID, let item = queue?.items.first(where: { $0.id == active }), [.queued, .running].contains(item.state) {
            return item.state == .running ? L("Sincronizando…") : L("En cola")
        }
        if pending.contains(mirror.id) { return L("Cambios detectados · sincronizando en breve") }
        if let error = mirror.lastError { return L("Error: \(error)") }
        guard let last = mirror.lastSync else { return L("Pendiente de la primera sincronización") }
        // The person's own locale: pinning es_ES here showed "hace 5 min" in the middle of an English interface.
        let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .short
        let when = L("Sincronizado \(formatter.localizedString(for: last, relativeTo: Date()))")
        if mirror.mode != .upload, let report = mirror.lastReport, !report.isEmpty { return when + " · " + report.summary }
        return when
    }

    func resolvedURL(_ mirror: FolderMirror) -> URL {
        if let url = scopedURLs[mirror.id] { return url }
        var url = mirror.localURL
        var stale = false
        if let bookmark = mirror.bookmark {
            if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) { url = resolved }
        }
        // Keep the scope open for as long as the folder is mirrored: the watcher and every sync read through it.
        if url.startAccessingSecurityScopedResource() { scopedURLs[mirror.id] = url }
        // A stale bookmark still resolves today and stops the day the folder moves, and the mirror then says the
        // folder no longer exists when it is sitting right there.
        if stale, let renewed = try? TransferQueue.bookmark(url), let index = mirrors.firstIndex(where: { $0.id == mirror.id }) {
            mirrors[index].bookmark = renewed
            persist(mirror.id)
        }
        return url
    }
    private func watch(_ mirror: FolderMirror) {
        guard watching, watchers[mirror.id] == nil else { return }
        let url = resolvedURL(mirror)
        let id = mirror.id
        // A download mirror writes into its folder itself: watching it would run a sync for every file it brought.
        // A pair of clouds has no folder of its own to watch.
        if mirror.mode == .upload || mirror.mode == .twoWay {
            watchers[id] = FolderWatcher(url: url) { [weak self] paths in Task { @MainActor in self?.noteChanges(paths, for: id) } }
        }
        // The cloud sends no events: a mirror that brings changes from it asks it now and then, unless it has a
        // schedule of its own.
        if mirror.mode != .upload, mirror.options.schedule == nil, pollers[id] == nil {
            let interval = remotePollInterval
            pollers[id] = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled else { return }
                    await self?.pollRemote(id)
                }
            }
        }
    }
    func scheduleSync(_ id: UUID, immediate: Bool, resumeInterrupted: Bool = false) {
        // A paused mirror plans nothing: not on events, not on the remote poll and not on "sync now".
        guard let mirror = mirrors.first(where: { $0.id == id }), !mirror.paused else { return }
        pending.insert(id)
        scheduled[id]?.cancel()
        let delay = immediate ? Duration.zero : debounce
        let token = UUID()
        let task = Task { [weak self] in
            defer { self?.inFlight[id]?[token] = nil }
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            self.scheduled[id] = nil
            await self.sync(id, resumeInterrupted: resumeInterrupted)
        }
        scheduled[id] = task
        inFlight[id, default: [:]][token] = task
    }
    private func sync(_ id: UUID, resumeInterrupted: Bool = false) async {
        guard let index = mirrors.firstIndex(where: { $0.id == id }), let queue else { return }
        if mirrors[index].mode == .twoWay { await syncTwoWay(id); return }
        if mirrors[index].mode == .download { await syncDownload(id); return }
        if mirrors[index].mode == .cloudPair { await syncPair(id); return }
        if let active = mirrors[index].activeTransferID, let item = queue.items.first(where: { $0.id == active }) {
            if [.queued, .running].contains(item.state) {
                // Let the running sync finish; its completion re-plans with whatever changed meanwhile.
                dirty.insert(id); return
            }
            // Closing the app pauses whatever was running. Planning a second sync left the first one orphaned in the
            // panel, with a plan made against a folder that had since moved on; the person had to notice and clear it.
            if item.state == .paused, item.mirrorEntries != nil {
                queue.retry(active)
                dirty.insert(id); pending.remove(id); return
            }
            if item.state == .paused, item.mirrorEntries == nil { queue.cancel(active) }
        }
        pending.remove(id)
        let mirror = mirrors[index]
        let url = resolvedURL(mirror)
        do {
            guard FileManager.default.fileExists(atPath: url.path) else { throw CloudError.message(L("La carpeta local ya no existe en \(url.path).")) }
            let rules = exclusions(of: mirror)
            let scan = try await blockingIO { try MirrorPlanner.scan(url, exclusions: rules) }
            let current = scan.stamps
            // An exact mirror first sends what was deleted here to the cloud's trash; the brake stops it all.
            let trashed = try await applyRemoteDeletions(id, current: current, excluded: scan.excluded)
            massDeletionAllowed.remove(id)
            if mirror.options.compareChecksums { try await adoptUnchangedContents(id, current: current, root: url) }
            guard let position = mirrors.firstIndex(where: { $0.id == id }) else { return }
            var report = SyncReport(); report.deletedRemote = trashed.count
            mirrors[position].lastReport = report
            let (unchanged, nothingNew) = MirrorPlanner.oneWayPlan(current: current, mirror: mirrors[position])
            if nothingNew {
                // Nothing new since the last sync: no transfer, no network.
                if !trashed.isEmpty { mirrors[position].lastSync = Date() }
                mirrors[position].lastError = nil; persist(id); return
            }
            var job = Transfer(batchID: UUID(), name: L("Reflejo · \(url.lastPathComponent)"), destination: mirror.remoteName, accountID: mirror.accountID, direction: .upload, localURL: url, bookmark: mirror.bookmark, parent: mirror.remoteFolderID)
            // The root receives the contents. Only unchanged remote identities previously written by this mirror
            // may be replaced automatically; new collisions and remote edits still go through the conflict dialog.
            job.names["."] = url.lastPathComponent
            job.folders["."] = mirror.remoteFolderID
            job.mirrorEntries = mirrors[position].remoteEntries
            job.completedPaths = unchanged
            job.options = TransferOptions(conflictPolicy: mirror.transferPolicy, skipIdentical: mirror.options.skipIdentical)
            try queue.add([job])
            mirrors[position].activeTransferID = job.id
            mirrors[position].pendingStamps = current
            mirrors[position].lastError = nil
            persist(id)
        } catch {
            if let position = mirrors.firstIndex(where: { $0.id == id }) { mirrors[position].lastError = error.localizedDescription; persist(id) }
        }
    }
    /// A two-way run: plan against the baseline, carry it out, write the baseline down after every step. One run
    /// per mirror at a time; a change that arrives meanwhile queues one more run.
    private func syncTwoWay(_ id: UUID) async {
        guard !running.contains(id) else { dirty.insert(id); return }
        guard let index = mirrors.firstIndex(where: { $0.id == id }), let account = accountLookup?(mirrors[index].accountID) else { return }
        pending.remove(id); running.insert(id)
        defer { running.remove(id) }
        let mirror = mirrors[index]
        let url = resolvedURL(mirror)
        let kept = await remoteTree(id, side: Self.remoteSide)
        var started: TwoWaySyncEngine?
        // However the run ends, the remote tree it got is kept: it describes the cloud at its cursor, not the run.
        defer { if let started { keepRemoteTree(started.remoteState, side: Self.remoteSide, for: id) } }
        do {
            guard FileManager.default.fileExists(atPath: url.path) else { throw CloudError.message(L("La carpeta local ya no existe en \(url.path).")) }
            let engine = try makeEngine(mirror, account: account, url: url)
            engine.remoteState = kept; engine.fullWalkInterval = fullWalkInterval
            started = engine
            engine.shouldStop = { [weak self] in self?.shouldStopRun(id) ?? true }
            engine.allowMassDeletion = massDeletionAllowed.remove(id) != nil
            // Every step updates the baseline in memory; the disk gets it every `flushDelay` and when the run ends.
            engine.persist = { [weak self] baseline in
                guard let self, let position = self.mirrors.firstIndex(where: { $0.id == id }) else { return }
                self.mirrors[position].baseline = baseline
                self.persistSoon(id)
            }
            // Through the same bandwidth buckets as the queue, the account's own included.
            let throttle = queue?.throttle(upload: mirror.accountID, download: mirror.accountID)
            let report = try await TransferThrottle.$active.withValue(throttle) { try await engine.run() }
            guard let position = mirrors.firstIndex(where: { $0.id == id }) else { return }
            mirrors[position].baseline = engine.baseline
            mirrors[position].lastReport = report
            for path in engine.resolvedConflicts { mirrors[position].conflictDecisions[path] = nil }
            mirrors[position].unresolvedConflicts = engine.unresolvedConflicts
            if report.bytes > 0 || !report.isEmpty { didRecordRun?(mirrors[position].historyRecord(report)) }
            mirrors[position].lastSync = Date()
            mirrors[position].lastError = nil
            persist(id)
        } catch {
            if let position = mirrors.firstIndex(where: { $0.id == id }) {
                // Paused halfway: every finished step is in the baseline already, so that is not an error.
                if error is SyncPaused { mirrors[position].lastError = nil }
                else { mirrors[position].lastError = (error as? CancellationError) == nil ? error.localizedDescription : L("Sincronización cancelada") }
                persist(id)
            }
        }
        if dirty.remove(id) != nil { scheduleSync(id, immediate: true) }
    }
    private func makeEngine(_ mirror: FolderMirror, account: Account, url: URL) throws -> TwoWaySyncEngine {
        guard let api = try queue?.client?(account.id) else { throw CloudError.message(L("Vuelve a conectar la cuenta de este reflejo.")) }
        let engine = TwoWaySyncEngine(api: api, localRoot: url, remoteRoot: mirror.remoteFolderID, baseline: mirror.baseline)
        engine.exclusions = exclusions(of: mirror)
        engine.conflictPolicy = mirror.conflictPolicy
        engine.compareChecksums = mirror.options.compareChecksums
        engine.decisions = mirror.conflictDecisions
        return engine
    }
    /// A dry run of the next sync, paused or not: the same scan and the same planner as the real one, and nothing
    /// written anywhere. A two-way preview lists the cloud, which a one-way one never needs to.
    func preview(_ id: UUID) async throws -> MirrorPreview {
        guard let mirror = mirrors.first(where: { $0.id == id }) else { throw CloudError.message(L("Este reflejo ya no existe.")) }
        if mirror.mode == .cloudPair {
            let engine = try makePairEngine(mirror)
            engine.allowMassDeletion = massDeletionAllowed.contains(id)
            return try await engine.preview()
        }
        let url = resolvedURL(mirror)
        guard FileManager.default.fileExists(atPath: url.path) else { throw CloudError.message(L("La carpeta local ya no existe en \(url.path).")) }
        let rules = exclusions(of: mirror)
        if mirror.mode == .twoWay {
            guard let account = accountLookup?(mirror.accountID) else { throw CloudError.message(L("Vuelve a conectar la cuenta de este reflejo.")) }
            let engine = try makeEngine(mirror, account: account, url: url)
            engine.allowMassDeletion = massDeletionAllowed.contains(id)
            return try await engine.preview()
        }
        if mirror.mode == .download { return try await previewDownload(mirror) }
        let scan = try await blockingIO { try MirrorPlanner.scan(url, exclusions: rules) }
        guard let current = mirrors.first(where: { $0.id == id }) else { throw CloudError.message(L("Este reflejo ya no existe.")) }
        let (completed, nothingNew) = MirrorPlanner.oneWayPlan(current: scan.stamps, mirror: current)
        var preview = MirrorPreview.oneWay(current: scan.stamps, completed: completed, nothingNew: nothingNew, remoteEntries: current.remoteEntries, excluded: scan.excluded)
        if current.options.exact {
            let (files, folders) = ExactMirrorPlanner.remoteDeletions(entries: current.remoteEntries, current: scan.stamps, excluded: scan.excluded, exclusions: rules)
            do {
                try ExactMirrorPlanner.checkMassDeletion(files.count, of: current.remoteEntries.values.filter { !$0.isFolder }.count,
                                                         side: L("la nube"), allowed: massDeletionAllowed.contains(id))
            } catch { preview.massDeletion = error.localizedDescription }
            preview.changes += files.map { PendingChange(kind: .trashRemote, path: $0, isFolder: false) }
                + folders.map { PendingChange(kind: .trashRemote, path: $0, isFolder: true) }
            preview.changes.sort { ($0.kind.rawValue, $0.path) < ($1.kind.rawValue, $1.path) }
        }
        if let active = current.activeTransferID, let item = queue?.items.first(where: { $0.id == active }), item.mirrorEntries != nil, [.queued, .running, .paused].contains(item.state) {
            preview.resumesQueuedUpload = true
        }
        return preview
    }
    /// Hooked to the queue's `didFinish`: promotes the planned stamps and re-syncs if the folder changed meanwhile.
    func handleFinished(_ transfer: Transfer) {
        guard let index = mirrors.firstIndex(where: { $0.activeTransferID == transfer.id }) else { return }
        if mirrors[index].mode == .download {
            absorbDownload(transfer, at: index)
            mirrors[index].lastSync = Date(); mirrors[index].activeTransferID = nil; mirrors[index].lastError = nil
            let id = mirrors[index].id
            persist(id)
            if dirty.remove(id) != nil { scheduleSync(id, immediate: true) }
            return
        }
        let entries = transfer.mirrorEntries ?? [:]
        mirrors[index].remoteEntries = entries
        mirrors[index].stamps = (mirrors[index].pendingStamps ?? mirrors[index].stamps).filter { entries["./" + $0.key] != nil }
        mirrors[index].pendingStamps = nil
        mirrors[index].lastSync = Date()
        mirrors[index].activeTransferID = nil
        mirrors[index].lastError = nil
        let id = mirrors[index].id
        persist(id)
        if dirty.remove(id) != nil { scheduleSync(id, immediate: true) }
    }
    private func noteFailures() {
        guard let queue else { return }
        var changed: [UUID] = []
        for index in mirrors.indices {
            guard let active = mirrors[index].activeTransferID, let item = queue.items.first(where: { $0.id == active }), [.failed, .cancelled].contains(item.state) else { continue }
            mirrors[index].lastError = item.state == .failed ? item.detail : L("Sincronización cancelada")
            // What a download got to before it stopped is this mirror's own already.
            if mirrors[index].mode == .download { absorbDownload(item, at: index) }
            mirrors[index].activeTransferID = nil; mirrors[index].pendingStamps = nil
            changed.append(mirrors[index].id)
        }
        if !changed.isEmpty { persist(changed) }
    }
}
