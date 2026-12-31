import Foundation

/// What a provider's change feed says about one item since a cursor.
enum RemoteChange: Equatable, Sendable {
    /// The item as it is now, with the ids of the folders it sits in. Created, edited, renamed and moved look alike.
    case upserted(CloudFile, parents: [String])
    /// Deleted or binned, by id.
    case removed(String)
    var id: String {
        switch self {
        case .upserted(let file, _): return file.id
        case .removed(let id): return id
        }
    }
}

/// One answer of a change feed: everything since the cursor asked for, every page of it, and the cursor to ask from
/// next time.
struct ChangePage: Sendable {
    var changes: [RemoteChange] = []
    var cursor: String
    /// The provider lost track of the cursor (Graph's 410, Dropbox's `reset`), or said something that cannot be read:
    /// nothing in this page is used and the tree is walked again.
    var reset = false
}

/// Which items a feed reports. `account`: every item of the account (Drive's changes, Graph's root delta, Box's events),
/// so one that cannot be placed below the mirror is somewhere else. `folder`: only what is below the folder the feed was
/// opened on (Dropbox's recursive listing), so one that cannot be placed means the kept tree is wrong.
enum ChangeFeedScope: Sendable { case account, folder }

/// The remote side of a mirror as the last run saw it, kept between runs so a change feed can bring it up to date
/// instead of walking the whole tree again. It holds exactly what `RemoteTree.snapshot` returns, plus the cursor.
struct RemoteTreeState: Codable, Equatable, Sendable {
    /// The mirror's folder this tree belongs to; a tree of another folder is never used.
    var root: String
    /// Ids the mirror's folder goes by: its own, and the provider's behind an alias such as "root".
    var rootIDs: [String]
    var files: [String: CloudFile]
    /// Folders whose contents are listed, by path, "" being the root. An excluded folder is in `files` but not here,
    /// as a walk lists it without looking inside.
    var folders: [String: String]
    var cursor: String
    /// When the tree was last walked whole. One kept only by the feed for longer than `RemoteFeed.fullWalkInterval` is
    /// walked again, which also bounds what a missed change can cost.
    var walkedAt: Date
    /// Above this many items the tree is not kept: the mirror walks as it always did, and the file stays small.
    static let maximumItems = 100_000

    /// nil when the walk cannot be followed by id: two items with the same name in one folder, or one item in two
    /// folders, which a walk resolves by whichever it listed last; or a name that is not one path component, which
    /// makes a path say it sits in a folder it does not.
    init?(snapshot: RemoteTree.Snapshot, root: String, rootIDs: [String], cursor: String, walkedAt: Date) {
        guard !snapshot.ambiguous, snapshot.unsafeNames == 0, snapshot.files.count <= Self.maximumItems else { return nil }
        self.root = root; self.rootIDs = rootIDs; self.cursor = cursor; self.walkedAt = walkedAt
        files = snapshot.files; folders = snapshot.folders
    }

    /// The tree as a walk returns it, tree keys included.
    var snapshot: RemoteTree.Snapshot {
        var result = RemoteTree.Snapshot()
        result.files = files; result.folders = folders
        // A parent's path is a prefix of its child's, so shorter paths first gives every parent its key in time.
        for path in files.keys.sorted(by: { $0.count < $1.count }) {
            let parent = Self.parent(of: path)
            guard let parentKey = parent.isEmpty ? "." : result.keys[parent], let file = files[path] else { continue }
            result.keys[path] = parentKey + "/" + file.id
        }
        return result
    }

    enum Outcome: Equatable {
        case applied
        /// The changes could not be followed with certainty; the reason is for the log and the tests.
        case walkAgain(String)
    }
    private struct WalkAgain: Error { let reason: String }

    /// Applies a feed's changes in order, as a walk would see the result: only what lies below the mirror's folder and
    /// outside excluded folders, renames and moves carried to everything below them. `list` reads a folder that
    /// entered the tree with contents the feed does not report. Whatever cannot be followed with certainty (an item
    /// in two folders, two items with one name, an unknown parent in a folder-scoped feed, a known item with no
    /// parent) gives `walkAgain` and leaves the tree as it was.
    @MainActor
    mutating func apply(_ changes: [RemoteChange], scope: ChangeFeedScope, exclusions: SyncExclusionMatcher,
                        list: (String) async throws -> [CloudFile]) async throws -> Outcome {
        var files = self.files, folders = self.folders
        var index: [String: String] = [:]
        for (path, file) in files { index[file.id] = path }
        for id in rootIDs { index[id] = "" }
        let rootIDs = Set(self.rootIDs)

        func removeTree(_ path: String) {
            for key in files.keys.filter({ $0 == path || $0.hasPrefix(path + "/") }) {
                if let file = files.removeValue(forKey: key), index[file.id] == key { index[file.id] = nil }
                folders[key] = nil
            }
        }
        func removeBelow(_ path: String) {
            for key in files.keys.filter({ $0.hasPrefix(path + "/") }) where files[key] != nil { removeTree(key) }
        }
        func move(_ old: String, to new: String) {
            for key in files.keys.filter({ $0 == old || $0.hasPrefix(old + "/") }) {
                let moved = new + key.dropFirst(old.count)
                guard let file = files.removeValue(forKey: key) else { continue }
                files[moved] = file; index[file.id] = moved
                if let folder = folders.removeValue(forKey: key) { folders[moved] = folder }
            }
        }
        /// A walk of a folder that entered the tree: its contents as a walk lists them.
        func walk(_ id: String, at path: String) async throws {
            var queue: [(id: String, path: String)] = [(id, path)]
            while !queue.isEmpty {
                let (id, prefix) = queue.removeFirst()
                try Task.checkCancellation()
                for item in try await list(id) {
                    guard FileNames.isPathComponent(item.name) else { throw WalkAgain(reason: "\(item.id) has a name that is not a path") }
                    let child = prefix + "/" + item.name
                    if let other = files[child], other.id != item.id { throw WalkAgain(reason: "two items named \(child)") }
                    if let elsewhere = index[item.id], elsewhere != child { throw WalkAgain(reason: "\(item.id) in two folders") }
                    files[child] = item; index[item.id] = child
                    if item.isFolder, !exclusions.excludes(child, isFolder: true) { folders[child] = item.id; queue.append((item.id, child)) }
                }
            }
        }
        // Folders the tree knows and does not list: excluded ones, whose contents a walk never sees.
        let unlisted = files.filter { $0.value.isFolder && folders[$0.key] == nil }.map(\.value.id)
        /// True once placed, or found to be outside the listed tree; false when its parent is not known yet.
        func place(_ file: CloudFile, _ parents: [String]) async throws -> Bool {
            let old = index[file.id]
            let listed = parents.filter { id in index[id].map { $0.isEmpty || folders[$0] == id } ?? false }
            if listed.count > 1 { throw WalkAgain(reason: "\(file.id) in several folders") }
            guard let parent = listed.first, let parentPath = index[parent] else {
                // Inside a folder the tree knows and does not list, an excluded one: a walk would not see it either.
                // With ids that are paths (Dropbox), anything deeper below such a folder is recognised by its prefix.
                if parents.contains(where: { id in index[id] != nil || unlisted.contains { id.hasPrefix($0 + "/") } }) {
                    if let old { removeTree(old) }
                    return true
                }
                if parents.isEmpty, old != nil { throw WalkAgain(reason: "\(file.id) has no parent") }
                return false
            }
            guard FileNames.isPathComponent(file.name) else { throw WalkAgain(reason: "\(file.id) has a name that is not a path") }
            let path = parentPath.isEmpty ? file.name : parentPath + "/" + file.name
            if let other = files[path], other.id != file.id { throw WalkAgain(reason: "two items named \(path)") }
            if let old, old != path {
                if files.keys.contains(where: { $0.hasPrefix(path + "/") }) { throw WalkAgain(reason: "\(path) is taken") }
                move(old, to: path)
            }
            let wasListed = folders[path] != nil, wasFolder = files[path]?.isFolder ?? false
            files[path] = file; index[file.id] = path
            if file.isFolder {
                let lists = !exclusions.excludes(path, isFolder: true)
                if lists, !wasListed {
                    folders[path] = file.id
                    // An account-wide feed reports a folder moved in from elsewhere, not what it brought along.
                    // A folder-scoped one reports every item below it.
                    if scope == .account { try await walk(file.id, at: path) }
                } else if !lists, wasListed {
                    removeBelow(path); folders[path] = nil
                } else if lists {
                    folders[path] = file.id
                }
            } else if wasListed || wasFolder {
                // A folder replaced by a file of the same name and id.
                removeBelow(path); folders[path] = nil
            }
            return true
        }

        do {
            var waiting: [(file: CloudFile, parents: [String])] = []
            for change in changes {
                try Task.checkCancellation()
                waiting.removeAll { $0.file.id == change.id }
                switch change {
                case .removed(let id):
                    if rootIDs.contains(id) { throw WalkAgain(reason: "the mirror's folder is gone") }
                    if let path = index[id] { removeTree(path) }
                case .upserted(let file, let parents):
                    // The mirror's own folder: renamed or moved, its contents keep their relative paths.
                    if rootIDs.contains(file.id) { continue }
                    if try await !place(file, parents) { waiting.append((file, parents)) }
                }
            }
            // Items whose folder arrived later in the same page.
            var progress = true
            while progress, !waiting.isEmpty {
                progress = false
                for item in waiting {
                    let placed = try await place(item.file, item.parents)
                    if placed { waiting.removeAll { $0.file.id == item.file.id }; progress = true }
                }
            }
            for item in waiting {
                if scope == .folder { throw WalkAgain(reason: "\(item.file.id) has an unknown parent") }
                // Account-wide: somewhere outside the mirror, where a known item has just been moved.
                if let old = index[item.file.id] { removeTree(old) }
            }
        } catch let error as WalkAgain {
            return .walkAgain(error.reason)
        }
        guard files.count <= Self.maximumItems else { return .walkAgain("too many items") }
        self.files = files; self.folders = folders
        return .applied
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
}

/// How a mirror gets its remote tree: through the provider's change feed onto the tree it kept, when it has one and
/// nothing is in doubt, or by walking the whole tree as it always did. A walk also seeds the kept tree.
@MainActor
enum RemoteFeed {
    /// The longest a kept tree goes without a full walk.
    static let fullWalkInterval: TimeInterval = 24 * 3600

    struct Tree {
        var snapshot: RemoteTree.Snapshot
        /// What to keep for the next run: nil when the provider has no feed or the tree cannot be followed by id.
        var state: RemoteTreeState?
        /// True when the tree came from the feed. A plan that deletes anything from it is made again from a walk.
        var fromChanges: Bool
    }

    static func tree(_ api: CloudAPI, root: String, exclusions: SyncExclusionMatcher, state: RemoteTreeState?,
                     maxAge: TimeInterval = fullWalkInterval, forceWalk: Bool = false, forDisk: Bool = false, now: Date = Date()) async throws -> Tree {
        if !forceWalk, let state, state.root == root, let updated = try await changes(api, exclusions: exclusions, state: state, maxAge: maxAge, now: now) {
            return Tree(snapshot: updated.snapshot, state: updated, fromChanges: true)
        }
        return try await walk(api, root: root, exclusions: exclusions, forDisk: forDisk, now: now)
    }

    /// The kept tree with the feed's changes applied, or nil when it cannot be trusted this time: no feed, a tree of
    /// another folder or too old, a reset, a feed error, or changes that cannot be followed. A feed that fails is never a
    /// reason to fail the run, nor to take anything for deleted: the walk answers instead.
    static func changes(_ api: CloudAPI, exclusions: SyncExclusionMatcher, state: RemoteTreeState, maxAge: TimeInterval,
                        now: Date = Date()) async throws -> RemoteTreeState? {
        guard let scope = api.changeFeedScope, now >= state.walkedAt, now.timeIntervalSince(state.walkedAt) < maxAge else { return nil }
        let page: ChangePage
        do { page = try await api.changes(since: state.cursor, root: state.root) }
        catch let error as CancellationError { throw error }
        catch { return nil }
        guard !page.reset else { return nil }
        var updated = state
        let outcome: RemoteTreeState.Outcome
        do { outcome = try await updated.apply(page.changes, scope: scope, exclusions: exclusions) { try await api.list(parent: $0) } }
        catch let error as CancellationError { throw error }
        catch { return nil }
        guard outcome == .applied else { return nil }
        updated.cursor = page.cursor
        return updated
    }

    /// A full walk. The cursor is taken before it starts: whatever changes while it runs is asked for again next time,
    /// and applying a change twice does no harm.
    static func walk(_ api: CloudAPI, root: String, exclusions: SyncExclusionMatcher, forDisk: Bool = false, now: Date = Date()) async throws -> Tree {
        var cursor: String?
        var rootIDs = [root]
        if api.changeFeedScope != nil {
            cursor = try? await api.changeCursor(root: root)
            // Changes name the top of the account by its real id, never by iCloudy's alias. Without it, everything at
            // the top would look moved away, so no tree is kept.
            if cursor != nil, root == "root" || root == api.account.cloud.rootAlias {
                if let id = try? await api.rootID() { rootIDs.append(id) } else { cursor = nil }
            }
        }
        let snapshot = try await RemoteTree.snapshot(api, root: root, exclusions: exclusions, forDisk: forDisk)
        let state = cursor.flatMap { RemoteTreeState(snapshot: snapshot, root: root, rootIDs: rootIDs, cursor: $0, walkedAt: now) }
        return Tree(snapshot: snapshot, state: state, fromChanges: false)
    }

    enum Poll: Equatable {
        /// Nothing below the mirror changed; the kept tree with the newer cursor.
        case unchanged(RemoteTreeState)
        case changed
        /// The feed cannot say: run as usual.
        case unknown
    }
    /// What the remote poll asks: only the changes, and whether any of them is below the mirror. No listing at all
    /// when nothing changed.
    static func poll(_ api: CloudAPI, exclusions: SyncExclusionMatcher, state: RemoteTreeState, maxAge: TimeInterval = fullWalkInterval,
                     now: Date = Date()) async -> Poll {
        guard let updated = try? await changes(api, exclusions: exclusions, state: state, maxAge: maxAge, now: now) else { return .unknown }
        return updated.files == state.files && updated.folders == state.folders ? .unchanged(updated) : .changed
    }
}

// MARK: - Kept trees and the remote poll

extension MirrorManager {
    /// The side of a Mac-to-cloud mirror; a pair of clouds keeps "first" and "second".
    static let remoteSide = "remote"

    /// One file per mirror in `feeds/`, beside the mirrors' own files and out of their way: those are what `load()`
    /// reads, and a kept tree is only a cache whose loss costs one walk.
    func remoteTreesURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("feeds", isDirectory: true).appendingPathComponent(id.uuidString + ".json")
    }

    func remoteTree(_ id: UUID, side: String) async -> RemoteTreeState? {
        if !loadedTrees.contains(id) {
            let url = remoteTreesURL(id)
            // An unreadable file is only a lost cache: the next run walks and writes a new one.
            let stored = (try? await blockingIO { try LocalStore.read(StoreEnvelope<[String: RemoteTreeState]>.self, from: url)?.items }) ?? nil
            if !loadedTrees.contains(id), mirrors.contains(where: { $0.id == id }) {
                remoteTrees[id] = stored ?? [:]
                loadedTrees.insert(id)
            }
        }
        return remoteTrees[id]?[side]
    }

    /// Keeps the tree a run or a poll ended with, and writes it down when it changed. nil forgets the side: a provider
    /// without a feed, or a tree that cannot be followed.
    func keepRemoteTree(_ state: RemoteTreeState?, side: String, for id: UUID) {
        guard loadedTrees.contains(id), mirrors.contains(where: { $0.id == id }), remoteTrees[id]?[side] != state else { return }
        var sides = remoteTrees[id] ?? [:]
        sides[side] = state
        remoteTrees[id] = sides
        let url = remoteTreesURL(id)
        if sides.isEmpty { StoreWriter.shared.enqueue(on: url) { try? FileManager.default.removeItem(at: url) }; return }
        StoreWriter.shared.later(StoreEnvelope(sides), to: url, failed: { [weak self] error in
            self?.persistenceError = L("No se pudieron guardar los reflejos: \(error.localizedDescription)")
        })
    }

    func forgetRemoteTrees(_ id: UUID) {
        remoteTrees[id] = nil; loadedTrees.remove(id)
        let url = remoteTreesURL(id)
        StoreWriter.shared.enqueue(on: url) { try? FileManager.default.removeItem(at: url) }
    }

    /// The remote poll. With a change feed and a kept tree it asks only for the changes, and plans nothing when none
    /// of them is below the mirror. Without one, or with any doubt, the mirror runs as it always did.
    func pollRemote(_ id: UUID) async {
        guard let mirror = mirrors.first(where: { $0.id == id }), !mirror.paused else { return }
        if await remoteUnchanged(mirror) { return }
        scheduleSync(id, immediate: true)
    }

    /// True only when every side's feed says nothing below the mirror changed since its kept tree. A run that failed,
    /// one under way or waiting, and an exact download mirror, which also puts back what changed on this Mac and has
    /// no watcher to notice it, always run.
    func remoteUnchanged(_ mirror: FolderMirror) async -> Bool {
        let id = mirror.id
        guard mirror.mode != .upload, mirror.lastSync != nil, mirror.lastError == nil, mirror.activeTransferID == nil,
              !(mirror.mode == .download && mirror.options.exact), !running.contains(id), !pending.contains(id), !dirty.contains(id),
              let client = queue?.client else { return false }
        var sides = [(Self.remoteSide, mirror.accountID, mirror.remoteFolderID)]
        if mirror.mode == .cloudPair {
            guard let peer = mirror.peerAccountID, let folder = mirror.peerFolderID else { return false }
            sides = [("first", mirror.accountID, mirror.remoteFolderID), ("second", peer, folder)]
        }
        var newer: [(side: String, state: RemoteTreeState)] = []
        for (side, account, folder) in sides {
            guard let state = await remoteTree(id, side: side), state.root == folder, let api = try? client(account) else { return false }
            guard case .unchanged(let updated) = await RemoteFeed.poll(api, exclusions: exclusions(of: mirror), state: state, maxAge: fullWalkInterval) else { return false }
            newer.append((side, updated))
        }
        // A run that started meanwhile keeps its own tree.
        guard !running.contains(id), !pending.contains(id) else { return false }
        for item in newer { keepRemoteTree(item.state, side: item.side, for: id) }
        return true
    }
}
