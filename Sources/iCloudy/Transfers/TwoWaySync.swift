import Foundation

/// What both sides looked like the last time they agreed, per relative path. Every decision below is a three-way
/// comparison against this: a side that still matches its baseline entry has not changed, whatever the other did.
struct SyncEntry: Codable, Equatable {
    var local: FileStamp?
    var remoteID: String?
    var remoteSize: Int64?
    var remoteModified: Date?
    var isFolder: Bool
    /// The remote side as a comparable value. Ids are stable on the OAuth clouds and are the path on the rest;
    /// size and date catch a file replaced under the same id.
    var remoteSignature: String? {
        guard let remoteID else { return nil }
        return remoteID + "|" + String(remoteSize ?? -1) + "|" + String(remoteModified?.timeIntervalSince1970 ?? 0)
    }
    static func signature(_ file: CloudFile) -> String {
        file.id + "|" + String(file.isFolder ? -1 : (file.size ?? -1)) + "|" + String(file.isFolder ? 0 : (file.modified?.timeIntervalSince1970 ?? 0))
    }
}

enum SyncAction: Hashable {
    case createRemoteFolder(String)
    case createLocalFolder(String)
    case upload(String, replacing: String?)
    case download(String, CloudFile)
    /// Same size on both sides with no baseline to say otherwise: both are taken as the same file.
    case adopt(String, CloudFile)
    case deleteRemote(String, CloudFile)
    case deleteLocal(String)
    case conflict(String, CloudFile)
    case forget(String)
    var path: String {
        switch self {
        case .createRemoteFolder(let p), .createLocalFolder(let p), .upload(let p, _), .download(let p, _), .adopt(let p, _),
             .deleteRemote(let p, _), .deleteLocal(let p), .conflict(let p, _), .forget(let p): return p
        }
    }
    /// Removes something from either side.
    var deletes: Bool {
        switch self {
        case .deleteRemote, .deleteLocal: return true
        default: return false
        }
    }
}

struct SyncReport: Codable, Equatable {
    var uploaded = 0, downloaded = 0, deletedRemote = 0, deletedLocal = 0, conflicts = 0
    /// Conflicts left alone for the person to decide.
    var unresolved = 0
    /// Items left alone on both sides because their name differs from another's only in case.
    var caseClashes = 0
    /// Cloud items left where they are because this Mac cannot hold them under their name: one with a slash in it,
    /// `..`, or two items of one folder that share a name.
    var unsafeNames = 0
    /// Bytes sent either way, for the history.
    var bytes: Int64 = 0
    init() {}
    enum CodingKeys: String, CodingKey { case uploaded, downloaded, deletedRemote, deletedLocal, conflicts, unresolved, caseClashes, unsafeNames, bytes }
    init(from decoder: Decoder) throws {
        // Every counter is optional, so a report written before one existed still reads.
        let values = try decoder.container(keyedBy: CodingKeys.self)
        uploaded = try values.decodeIfPresent(Int.self, forKey: .uploaded) ?? 0
        downloaded = try values.decodeIfPresent(Int.self, forKey: .downloaded) ?? 0
        deletedRemote = try values.decodeIfPresent(Int.self, forKey: .deletedRemote) ?? 0
        deletedLocal = try values.decodeIfPresent(Int.self, forKey: .deletedLocal) ?? 0
        conflicts = try values.decodeIfPresent(Int.self, forKey: .conflicts) ?? 0
        unresolved = try values.decodeIfPresent(Int.self, forKey: .unresolved) ?? 0
        caseClashes = try values.decodeIfPresent(Int.self, forKey: .caseClashes) ?? 0
        unsafeNames = try values.decodeIfPresent(Int.self, forKey: .unsafeNames) ?? 0
        bytes = try values.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
    }
    var isEmpty: Bool { uploaded + downloaded + deletedRemote + deletedLocal + conflicts + unresolved + caseClashes + unsafeNames == 0 }
    var summary: String {
        var parts: [String] = []
        if uploaded > 0 { parts.append(L("\(uploaded) subidos")) }
        if downloaded > 0 { parts.append(L("\(downloaded) bajados")) }
        if deletedRemote > 0 { parts.append(L("\(deletedRemote) borrados en la nube")) }
        if deletedLocal > 0 { parts.append(L("\(deletedLocal) enviados a la papelera del Mac")) }
        if conflicts > 0 { parts.append(L("\(conflicts) conflictos")) }
        if unresolved > 0 { parts.append(L("\(unresolved) conflictos esperan tu decisión")) }
        if caseClashes > 0 { parts.append(L("\(caseClashes) elementos sin sincronizar por mayúsculas")) }
        if unsafeNames > 0 { parts.append(L("\(unsafeNames) elementos de la nube sin sincronizar por su nombre")) }
        return parts.isEmpty ? L("sin cambios") : parts.joined(separator: ", ")
    }
}

/// Refuses to carry out a sweep that would wipe most of one side. Deleting is what a person who moved a folder or
/// unmounted a volume never meant, and it is the one step a sync cannot take back.
struct MassDeletionRefused: LocalizedError {
    let count: Int
    let side: String
    var errorDescription: String? {
        L("La sincronización borraría \(count) elementos de \(side), la mayor parte de lo que hay. No se ha tocado nada. Si es lo que quieres, elige «Sincronizar aplicando los borrados» en el menú del reflejo.")
    }
}

/// Thrown between two steps of a run whose mirror was paused. The baseline already records every finished step.
struct SyncPaused: Error {}

/// Pure planning. Given both trees and the baseline, decides what has to happen to make them agree again.
enum TwoWayPlanner {
    static let massDeletionMinimum = 10
    /// Whether deleting `deletions` of the `total` files of one side is a sweep to stop and ask about: most of a
    /// folder of some size, or every file of a folder of any size. The second is what an empty mount point, a folder
    /// recreated by hand or iCloud not yet downloaded look like from here, and a small folder is no less lost.
    static func isMassDeletion(_ deletions: Int, of total: Int) -> Bool {
        (deletions >= massDeletionMinimum && deletions * 2 > total) || (deletions >= 2 && deletions >= total)
    }

    /// Excluded paths are taken out of all three inputs before anything is decided, so they are never transferred,
    /// deleted or reported as conflicts. Their baseline entries are not forgotten either: a rule added after a file
    /// was synced leaves that file alone on both sides, and removing the rule picks it up again from where it was.
    /// A file the size or age filters leave out on either side is left out on both, so a file that grew past the
    /// limit on one side is neither sent nor deleted on the other. `now` is what ages are measured against.
    static func plan(local fullLocal: [String: FileStamp], remote fullRemote: [String: CloudFile], baseline fullBaseline: [String: SyncEntry],
                     allowMassDeletion: Bool = false, exclusions: SyncExclusionMatcher = .none, now: Date = Date(),
                     contents: ContentComparison.Result = .init(), blocked: Set<String> = []) throws -> [SyncAction] {
        let filtered = filteredFiles(local: fullLocal, remote: fullRemote, exclusions: exclusions, now: now)
        // Names that differ only in case are left alone, like excluded ones: on the Mac's disk they are one file, so
        // carrying either over would overwrite the other and the next run would delete what it no longer sees.
        // `blocked` is what the remote listing could not tell apart (two items of one folder with one name): the same
        // treatment, for the same reason.
        let collisions = caseCollisions(local: fullLocal, remote: fullRemote).union(blocked)
        let collides = { (path: String) in !collisions.isEmpty && isUnder(path, any: collisions) }
        let excludedLocal = fullLocal.filter { exclusions.excludes($0.key, isFolder: $0.value.size == -1) || filtered.contains($0.key) || collides($0.key) }
        let excludedRemote = fullRemote.filter { exclusions.excludes($0.key, isFolder: $0.value.isFolder) || filtered.contains($0.key) || collides($0.key) }
        let local = fullLocal.filter { excludedLocal[$0.key] == nil }
        let remote = fullRemote.filter { excludedRemote[$0.key] == nil }
        let baseline = fullBaseline.filter { !exclusions.excludes($0.key, isFolder: $0.value.isFolder) && !filtered.contains($0.key) && !collides($0.key) }
        // A folder holding something excluded is not removed as a whole, which would take the excluded item along;
        // its synced contents go one by one and the folder stays. Folder metadata such as .DS_Store does not count.
        func keeps(_ folder: String, _ excluded: [String]) -> Bool {
            excluded.contains { $0.hasPrefix(folder + "/") && !exclusions.isFolderMetadata($0) }
        }
        var creates: [SyncAction] = [], transfers: [SyncAction] = [], deletes: [SyncAction] = []
        let paths = Set(local.keys).union(remote.keys).union(baseline.keys)
        // Folders whose deletion on one side is carried to the other take everything below them along.
        var localFolderDeletes: Set<String> = [], remoteFolderDeletes: Set<String> = []
        let folders = paths.filter { isFolder($0, local: local, remote: remote, baseline: baseline) }.sorted { $0.count < $1.count }
        for path in folders {
            let here = local[path] != nil, there = remote[path] != nil, before = baseline[path] != nil
            switch (here, there, before) {
            case (true, true, _): continue
            case (true, false, false): creates.append(.createRemoteFolder(path))
            case (false, true, false): creates.append(.createLocalFolder(path))
            case (true, false, true):
                if changedBelow(path, local: local, baseline: baseline) { creates.append(.createRemoteFolder(path)) }
                else if keeps(path, Array(excludedLocal.keys)) { continue }
                else if !isUnder(path, any: localFolderDeletes) { localFolderDeletes.insert(path); deletes.append(.deleteLocal(path)) }
            case (false, true, true):
                if remoteChangedBelow(path, remote: remote, baseline: baseline), let folder = remote[path] { _ = folder; creates.append(.createLocalFolder(path)) }
                else if keeps(path, Array(excludedRemote.keys)) { continue }
                else if !isUnder(path, any: remoteFolderDeletes), let folder = remote[path] { remoteFolderDeletes.insert(path); deletes.append(.deleteRemote(path, folder)) }
            case (false, false, true): deletes.append(.forget(path))
            case (false, false, false): continue
            }
        }
        for path in paths where !isFolder(path, local: local, remote: remote, baseline: baseline) {
            if isUnder(path, any: localFolderDeletes) || isUnder(path, any: remoteFolderDeletes) { continue }
            let l = local[path], r = remote[path], b = baseline[path]
            // The same bytes on both sides, by checksum: whatever the dates say, there is nothing to move. The
            // baseline is brought up to date so the next run does not hash it again.
            if let l, let r, contents.identical.contains(path) {
                if b?.local != l || b?.remoteSignature != SyncEntry.signature(r) { transfers.append(.adopt(path, r)) }
                continue
            }
            let localChanged = l != b?.local
            let remoteChanged = r.map(SyncEntry.signature) != b?.remoteSignature
            switch (localChanged, remoteChanged) {
            case (false, false): continue
            case (true, false):
                if l != nil { transfers.append(.upload(path, replacing: r?.id)) }
                else if let r { deletes.append(.deleteRemote(path, r)) }
                else { deletes.append(.forget(path)) }
            case (false, true):
                if let r { transfers.append(.download(path, r)) }
                else if l != nil { deletes.append(.deleteLocal(path)) }
                else { deletes.append(.forget(path)) }
            case (true, true):
                switch (l, r) {
                case (nil, nil): deletes.append(.forget(path))
                case (nil, let r?): transfers.append(.download(path, r))
                case (_, nil): transfers.append(.upload(path, replacing: nil))
                case (let l?, let r?):
                    // The first sync of two copies of the same folder: same size is taken as the same file rather
                    // than doubling every one of them. With a baseline behind them, a disagreement is a conflict.
                    // Same size is not the same bytes, though, which is why the engine hashes these pairs wherever
                    // the cloud lists a checksum, asked to or not: `contents.different` is then a conflict.
                    if b == nil, l.size == r.size ?? -2, !contents.different.contains(path) { transfers.append(.adopt(path, r)) }
                    else { transfers.append(.conflict(path, r)) }
                }
            }
        }
        // Children before parents when deleting, parents before children when creating.
        creates.sort { $0.path.count < $1.path.count }
        deletes.sort { $0.path.count > $1.path.count }
        let localFiles = local.filter { $0.value.size != -1 }.count, remoteFiles = remote.filter { !$0.value.isFolder }.count
        let localDeletions = deletes.filter { if case .deleteLocal = $0 { return true } else { return false } }
            .reduce(0) { $0 + filesBelow($1.path, in: local) }
        let remoteDeletions = deletes.filter { if case .deleteRemote = $0 { return true } else { return false } }
            .reduce(0) { $0 + filesBelow($1.path, in: remote) }
        if !allowMassDeletion {
            if isMassDeletion(localDeletions, of: localFiles) { throw MassDeletionRefused(count: localDeletions, side: L("la carpeta del Mac")) }
            if isMassDeletion(remoteDeletions, of: remoteFiles) { throw MassDeletionRefused(count: remoteDeletions, side: L("la nube")) }
        }
        return creates + transfers + deletes
    }
    /// Files on both sides with the same size, no baseline and dates that disagree: the pairs a first sync would
    /// take for the same file on size alone. Two seconds is what FAT and some servers round a date to.
    static func unprovenFirstMatches(local: [String: FileStamp], remote: [String: CloudFile], baseline: [String: SyncEntry]) -> [String] {
        local.compactMap { path, l in
            guard baseline[path] == nil, l.size != -1, let r = remote[path], !r.isFolder, r.checksum != nil, r.size == l.size else { return nil }
            if let modified = r.modified, abs(l.modified.timeIntervalSince(modified)) <= 2 { return nil }
            return path
        }
    }
    /// Paths that share their spelling, but for case, with another path of either side: `Foo.txt` and `foo.txt` in
    /// the cloud, or `Fotos` here and `fotos` there. Every one of them is returned, so the planner leaves them and
    /// everything below them alone until the person renames one. Unicode forms need no folding of their own: Swift
    /// compares strings by canonical equivalence, so NFC and NFD spellings are already the same key.
    static func caseCollisions(local: [String: FileStamp], remote: [String: CloudFile]) -> Set<String> {
        var spellings: [String: Set<String>] = [:]
        for path in Set(local.keys).union(remote.keys) { spellings[path.lowercased(), default: []].insert(path) }
        return spellings.values.filter { $0.count > 1 }.reduce(into: Set<String>()) { $0.formUnion($1) }
    }
    /// Files whose version on either side the size or age filters leave out.
    static func filteredFiles(local: [String: FileStamp], remote: [String: CloudFile], exclusions: SyncExclusionMatcher, now: Date) -> Set<String> {
        guard exclusions.filtersFiles else { return [] }
        var result: Set<String> = []
        for (path, stamp) in local where stamp.size != -1 && exclusions.filtersOut(size: stamp.size, modified: stamp.modified, now: now) { result.insert(path) }
        for (path, file) in remote where !file.isFolder && exclusions.filtersOut(size: file.size, modified: file.modified, now: now) { result.insert(path) }
        return result
    }
    private static func isFolder(_ path: String, local: [String: FileStamp], remote: [String: CloudFile], baseline: [String: SyncEntry]) -> Bool {
        if let l = local[path] { return l.size == -1 }
        if let r = remote[path] { return r.isFolder }
        return baseline[path]?.isFolder ?? false
    }
    private static func isUnder(_ path: String, any prefixes: Set<String>) -> Bool {
        prefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
    private static func changedBelow(_ folder: String, local: [String: FileStamp], baseline: [String: SyncEntry]) -> Bool {
        local.contains { $0.key.hasPrefix(folder + "/") && $0.value.size != -1 && baseline[$0.key]?.local != $0.value }
    }
    private static func remoteChangedBelow(_ folder: String, remote: [String: CloudFile], baseline: [String: SyncEntry]) -> Bool {
        remote.contains { $0.key.hasPrefix(folder + "/") && !$0.value.isFolder && baseline[$0.key]?.remoteSignature != SyncEntry.signature($0.value) }
    }
    private static func filesBelow<T>(_ path: String, in tree: [String: T]) -> Int {
        if tree[path] != nil, !(tree[path] is FileStamp && (tree[path] as? FileStamp)?.size == -1), !((tree[path] as? CloudFile)?.isFolder ?? false) { return 1 }
        return tree.keys.filter { $0.hasPrefix(path + "/") }.count
    }
}

/// Carries out a plan against one account, updating the baseline after every step so an interruption leaves a
/// state the next run can continue from rather than redo.
@MainActor
final class TwoWaySyncEngine {
    let api: CloudAPI
    let localRoot: URL
    let remoteRoot: String
    private(set) var baseline: [String: SyncEntry]
    private(set) var report = SyncReport()
    /// Called after every change to the baseline, so it can be written down at once.
    var persist: (([String: SyncEntry]) throws -> Void)?
    var allowMassDeletion = false
    /// What this sync leaves alone on both sides; see `TwoWayPlanner.plan`.
    var exclusions: SyncExclusionMatcher = .none
    /// Asked before every step; true stops the run there with `SyncPaused`.
    var shouldStop: (() -> Bool)?
    /// The plan of the last `run()`, as the planner returned it.
    private(set) var lastPlan: [SyncAction] = []
    /// Compare by checksum where the provider lists one; see `ContentComparison`.
    var compareChecksums = false
    /// What a conflict becomes when the person has not decided about that path.
    var conflictPolicy: ConflictPolicy = .keepBoth
    /// What the person decided, path by path, for conflicts an earlier run left waiting.
    var decisions: [String: ConflictPolicy] = [:]
    /// Paths of the last run whose conflict was settled, and those it left waiting for a decision.
    private(set) var resolvedConflicts: Set<String> = []
    private(set) var unresolvedConflicts: [String] = []
    /// Tests bypass the Finder Trash, which a temporary folder on some volumes does not have. nil, the app's case,
    /// is the Finder Trash, reached off the main thread.
    var trashLocally: ((URL) throws -> Void)?
    /// Called with the target once a download's bytes are down, before the copy here is checked and replaced. Tests
    /// use it to edit the file at the worst moment.
    var willReplace: ((URL) throws -> Void)?
    /// The remote tree the last run kept, for the provider's change feed; each run leaves the newer one here.
    var remoteState: RemoteTreeState?
    var fullWalkInterval = RemoteFeed.fullWalkInterval
    /// Whether the remote tree of this run came from the change feed rather than a walk.
    private(set) var usedChanges = false

    init(api: CloudAPI, localRoot: URL, remoteRoot: String, baseline: [String: SyncEntry]) {
        self.api = api; self.localRoot = localRoot; self.remoteRoot = remoteRoot; self.baseline = baseline
    }

    /// Paths the last `remoteSnapshot()` found twice in one cloud folder. A path is all this sync knows an item by, so
    /// neither copy can be told from the other: the planner leaves them, and everything below them, alone.
    private(set) var ambiguousRemote: Set<String> = []
    /// How many cloud items the last `remoteSnapshot()` left out because their name cannot be a file name here.
    private(set) var unsafeRemoteNames = 0

    /// Relative path → item for the whole remote tree, plus the id of every remote folder by path: from the change
    /// feed onto `remoteState` when there is one to trust, otherwise by walking it. Only names that can be paths of
    /// this disk are in it, whichever way it came; a tree with any other name is never kept for the feed.
    func remoteSnapshot(forceWalk: Bool = false) async throws -> (files: [String: CloudFile], folders: [String: String]) {
        let tree = try await RemoteFeed.tree(api, root: remoteRoot, exclusions: exclusions, state: remoteState, maxAge: fullWalkInterval, forceWalk: forceWalk, forDisk: true)
        remoteState = tree.state; usedChanges = tree.fromChanges
        ambiguousRemote = tree.snapshot.duplicatePaths; unsafeRemoteNames = tree.snapshot.unsafeNames
        return (tree.snapshot.files, tree.snapshot.folders)
    }

    /// Where `path` of the plan lives on this disk. Refuses anything that would land outside the mirrored folder,
    /// whatever let such a path through: nothing a sync does is worth writing or trashing somewhere else.
    private func localURL(_ path: String) throws -> URL {
        let url = localRoot.appendingPathComponent(path).standardizedFileURL
        let root = localRoot.standardizedFileURL.path
        guard url.path.hasPrefix(root.hasSuffix("/") ? root : root + "/"), path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ FileNames.isPathComponent(String($0)) }) else {
            throw CloudError.message(L("«\(path)» queda fuera de la carpeta sincronizada y no se ha tocado."))
        }
        return url
    }

    /// Both trees as the planner sees them. `run()` and `preview()` both start here, so a dry run is the real plan.
    private func snapshot() async throws -> (local: [String: FileStamp], remote: [String: CloudFile], folders: [String: String]) {
        let root = localRoot, exclusions = exclusions
        let local = try await blockingIO { try MirrorPlanner.scan(root, exclusions: exclusions).all }
        let (remote, folders) = try await remoteSnapshot()
        return (local, remote, folders)
    }

    /// What the next `run()` would do, without doing any of it. A run that would refuse a mass deletion still
    /// shows what it would delete, together with the reason it would stop.
    func preview() async throws -> MirrorPreview {
        let (local, remote, _) = try await snapshot()
        let contents = try await compareContents(local: local, remote: remote)
        var refused: String?
        let actions: [SyncAction]
        do { actions = try TwoWayPlanner.plan(local: local, remote: remote, baseline: baseline, allowMassDeletion: allowMassDeletion, exclusions: exclusions, contents: contents, blocked: ambiguousRemote) }
        catch let error as MassDeletionRefused {
            refused = error.localizedDescription
            actions = try TwoWayPlanner.plan(local: local, remote: remote, baseline: baseline, allowMassDeletion: true, exclusions: exclusions, contents: contents, blocked: ambiguousRemote)
        }
        return .twoWay(actions: actions, local: local, excluded: TwoWayPlanner.excludedItems(local: local, remote: remote, exclusions: exclusions), massDeletion: refused)
    }

    /// Paths uploaded by the run under way whose date in the cloud is not in the baseline yet.
    private var touchedRemote: Set<String> = []

    func run() async throws -> SyncReport {
        touchedRemote = []
        do { return try await carryOut() }
        catch {
            // A run that breaks half way has still uploaded files. Without their dates in the baseline the next run
            // would take every one of them for an edit made in the cloud: downloaded again, or a conflict copy where
            // the Mac's file changed too. Best effort: the error that stopped the run is the one reported.
            try? await fillRemoteDates()
            throw error
        }
    }

    /// Uploads leave the remote date unknown; one more listing fills it in so the next run sees them unchanged.
    private func fillRemoteDates() async throws {
        guard !touchedRemote.isEmpty else { return }
        var (remote, _) = try await remoteSnapshot()
        // A feed that has not caught up with an upload yet would leave its date unknown: a walk then.
        if usedChanges, touchedRemote.contains(where: { path in baseline[path].map { remote[path]?.id != $0.remoteID || remote[path]?.size != $0.remoteSize } ?? false }) {
            (remote, _) = try await remoteSnapshot(forceWalk: true)
        }
        for path in touchedRemote {
            guard var entry = baseline[path], let file = remote[path] else { continue }
            entry.remoteID = file.id; entry.remoteSize = file.size; entry.remoteModified = file.modified
            baseline[path] = entry
        }
        touchedRemote = []
        try persist?(baseline)
    }

    private func carryOut() async throws -> SyncReport {
        report = SyncReport()
        resolvedConflicts = []; unresolvedConflicts = []
        var (local, remote, folders) = try await snapshot()
        var contents = try await compareContents(local: local, remote: remote)
        // A plan from the change feed that deletes anything, on either side, or that the brake would refuse, is made
        // again from a walk: a deletion is only ever decided on what a full listing shows.
        var planned = usedChanges ? (try? TwoWayPlanner.plan(local: local, remote: remote, baseline: baseline, allowMassDeletion: allowMassDeletion, exclusions: exclusions, contents: contents, blocked: ambiguousRemote)) : nil
        if planned?.contains(where: \.deletes) == true { planned = nil }
        if planned == nil, usedChanges {
            (remote, folders) = try await remoteSnapshot(forceWalk: true)
            contents = try await compareContents(local: local, remote: remote)
        }
        let plan = try planned ?? TwoWayPlanner.plan(local: local, remote: remote, baseline: baseline, allowMassDeletion: allowMassDeletion, exclusions: exclusions, contents: contents, blocked: ambiguousRemote)
        lastPlan = plan
        report.caseClashes = TwoWayPlanner.caseCollisions(local: local, remote: remote).count
        report.unsafeNames = unsafeRemoteNames + ambiguousRemote.count
        var stopped = false
        for action in plan {
            try Task.checkCancellation()
            // Paused: stop here, but still fill in the dates of what was uploaded, or the next run would take
            // those files for remote edits and download them again.
            if shouldStop?() == true { stopped = true; break }
            switch action {
            case .createRemoteFolder(let path):
                let parent = try remoteParent(of: path, folders: folders)
                let id = try await api.createFolder(name: name(of: path), parent: parent)
                folders[path] = id
                baseline[path] = SyncEntry(local: FileStamp(size: -1, modified: Date(timeIntervalSince1970: 0)), remoteID: id, isFolder: true)
            case .createLocalFolder(let path):
                let folder = try localURL(path)
                try await blockingIO { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                baseline[path] = SyncEntry(local: FileStamp(size: -1, modified: Date(timeIntervalSince1970: 0)), remoteID: folders[path] ?? remote[path]?.id, isFolder: true)
            case .upload(let path, let replacing):
                let parent = try remoteParent(of: path, folders: folders)
                let source = try localURL(path)
                let receipt = try await api.resumableUpload(local: source, parent: parent, name: name(of: path), replacing: replacing, checkpoint: nil, save: { _ in }, progress: { _, _ in })
                baseline[path] = SyncEntry(local: local[path], remoteID: receipt.remoteID, remoteSize: local[path]?.size, remoteModified: nil, isFolder: false)
                touchedRemote.insert(path); report.uploaded += 1; report.bytes += local[path]?.size ?? 0
            case .download(let path, let file):
                // Saved here since the scan: the person's edit is newer than anything this plan knows, so it is not
                // replaced. Its baseline stays as it was, and the next run sees both sides changed: a conflict.
                guard try await download(file, to: path, expecting: local[path]) else { continue }
                report.downloaded += 1; report.bytes += file.size ?? 0
            case .adopt(let path, let file):
                baseline[path] = SyncEntry(local: local[path], remoteID: file.id, remoteSize: file.size, remoteModified: file.modified, isFolder: false)
            case .deleteRemote(let path, let file):
                try await api.trash(file: file)
                forgetBelow(path); report.deletedRemote += 1
            case .deleteLocal(let path):
                try await trashIfPresent(try localURL(path))
                forgetBelow(path); report.deletedLocal += 1
            case .conflict(let path, let file):
                switch Self.resolution(of: decisions[path] ?? conflictPolicy, local: local[path], remote: file) {
                case .undecided:
                    // Left as it is on both sides, and out of the baseline, so it is a conflict again next time.
                    unresolvedConflicts.append(path); report.unresolved += 1
                    continue
                case .local:
                    let parent = try remoteParent(of: path, folders: folders)
                    let receipt = try await api.resumableUpload(local: try localURL(path), parent: parent, name: name(of: path), replacing: file.id, checkpoint: nil, save: { _ in }, progress: { _, _ in })
                    baseline[path] = SyncEntry(local: local[path], remoteID: receipt.remoteID, remoteSize: local[path]?.size, remoteModified: nil, isFolder: false)
                    touchedRemote.insert(path); report.conflicts += 1; report.bytes += local[path]?.size ?? 0
                    resolvedConflicts.insert(path)
                    try persist?(baseline)
                    continue
                case .remote:
                    // The Mac's version goes to the Trash rather than being overwritten where nobody can get it back.
                    try await trashIfPresent(try localURL(path))
                    try await download(file, to: path)
                    report.conflicts += 1; report.bytes += file.size ?? 0
                    resolvedConflicts.insert(path)
                    try persist?(baseline)
                    continue
                case .both: resolvedConflicts.insert(path)
                }
                // Both copies survive: the local one under a name that says where it came from, the remote one in
                // its place. The renamed copy goes up too, so both sides end with both versions.
                let original = try localURL(path)
                let copyPath = Self.conflictName(for: path, host: try await blockingIO { ComputerName.current })
                let renamed = try localURL(copyPath)
                try await blockingIO { try FileManager.default.moveItem(at: original, to: renamed) }
                try await download(file, to: path)
                let parent = try remoteParent(of: copyPath, folders: folders)
                let copy = try localURL(copyPath)
                let receipt = try await api.resumableUpload(local: copy, parent: parent, name: name(of: copyPath), replacing: nil, checkpoint: nil, save: { _ in }, progress: { _, _ in })
                baseline[copyPath] = SyncEntry(local: try Self.stamp(of: copy), remoteID: receipt.remoteID, remoteSize: local[path]?.size, remoteModified: nil, isFolder: false)
                touchedRemote.insert(copyPath); report.conflicts += 1
            case .forget(let path):
                baseline[path] = nil
            }
            try persist?(baseline)
        }
        try await fillRemoteDates()
        if stopped { throw SyncPaused() }
        return report
    }

    private func compareContents(local: [String: FileStamp], remote: [String: CloudFile]) async throws -> ContentComparison.Result {
        // Without the option, only what a first sync is about to adopt on size alone is hashed: taking two different
        // versions for one file there means the next edit on either side replaces the other with nobody told.
        guard compareChecksums else {
            let doubtful = TwoWayPlanner.unprovenFirstMatches(local: local, remote: remote, baseline: baseline)
            return doubtful.isEmpty ? .init() : try await ContentComparison.compare(doubtful, root: localRoot, local: local, remote: remote)
        }
        return try await ContentComparison.compare(ContentComparison.candidates(local: local, remote: remote, baseline: baseline),
                                                   root: localRoot, local: local, remote: remote)
    }
    /// Brings `file` down to `path`. With `expecting`, the copy here is replaced only if it still is what the scan
    /// saw (`nil`: nothing there), checked once the bytes are down, right before the swap; otherwise nothing changes
    /// and the result is false.
    @discardableResult
    private func download(_ file: CloudFile, to path: String, expecting: FileStamp?? = .none) async throws -> Bool {
        let target = try localURL(path)
        try await blockingIO { try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".icloudy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await api.download(file: file, to: temporary)
        if let modified = file.modified { try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: temporary.path) }
        try willReplace?(target)
        // The check and the swap stay together, in the same order, only away from the main thread.
        let swapped = try await blockingIO { () throws -> Bool in
            let exists = FileManager.default.fileExists(atPath: target.path)
            if case .some(let scanned) = expecting, (exists ? try Self.stamp(of: target) : nil) != scanned { return false }
            if exists { _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary) }
            else { try FileManager.default.moveItem(at: temporary, to: target) }
            return true
        }
        guard swapped else { return false }
        baseline[path] = SyncEntry(local: try Self.stamp(of: target), remoteID: file.id, remoteSize: file.size, remoteModified: file.modified, isFolder: false)
        return true
    }
    /// Moves `target` to the Trash if it is there.
    private func trashIfPresent(_ target: URL) async throws {
        if let trashLocally {
            if FileManager.default.fileExists(atPath: target.path) { try trashLocally(target) }
            return
        }
        try await blockingIO {
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.trashItem(at: target, resultingItemURL: nil) }
        }
    }
    nonisolated private static func stamp(of url: URL) throws -> FileStamp {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return FileStamp(size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast)
    }
    private func forgetBelow(_ path: String) {
        baseline = baseline.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
    }
    private func name(of path: String) -> String { String(path.split(separator: "/").last ?? Substring(path)) }
    private func remoteParent(of path: String, folders: [String: String]) throws -> String {
        let parent = path.split(separator: "/").dropLast().joined(separator: "/")
        guard let id = folders[parent] else { throw CloudError.message(L("Falta la carpeta remota «\(parent)»; vuelve a sincronizar.")) }
        return id
    }
    enum Resolution: Equatable { case both, local, remote, undecided }
    /// Which version a conflict keeps under a policy. "Newest" with a date missing on either side keeps both, the one
    /// answer that cannot lose anything.
    static func resolution(of policy: ConflictPolicy, local: FileStamp?, remote: CloudFile) -> Resolution {
        switch policy {
        case .keepBoth: return .both
        case .thisSideWins: return .local
        case .otherSideWins: return .remote
        case .ask: return .undecided
        case .newestWins:
            guard let mine = local?.modified, mine != .distantPast, let theirs = remote.modified else { return .both }
            return mine > theirs ? .local : .remote
        }
    }
    static func conflictName(for path: String, host: String, date: Date = Date()) -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let url = URL(fileURLWithPath: path)
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let renamed = stem + " (conflicto " + host + " " + formatter.string(from: date) + ")" + (ext.isEmpty ? "" : "." + ext)
        let parent = path.split(separator: "/").dropLast().joined(separator: "/")
        return parent.isEmpty ? renamed : parent + "/" + renamed
    }
}
