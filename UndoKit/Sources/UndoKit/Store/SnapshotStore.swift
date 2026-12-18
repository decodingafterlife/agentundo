import Darwin
import Foundation
import UndoIPC

/// Takes snapshots of watched folders: clones what changed into the store and records it in the
/// history, following the crash-safe order (pending row, `.partial` directory, publish, record).
/// Runs only in the agent. One operation at a time: each waits for the previous one to finish.
public actor SnapshotStore {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// Cloning failed with `EXDEV` or `ENOTSUP`. Nothing was copied in full instead.
        case cloneUnsupported(path: String, errno: Int32)
        case folderMissing(String)
        case folderNotOnStoreVolume(String)
        case unknownFolder(FolderID)

        public var description: String {
            switch self {
            case .cloneUnsupported(let path, let code):
                "\(path) could not be cloned (\(String(cString: strerror(code)))); AgentUndo makes clones only, never full copies"
            case .folderMissing(let path): "the watched folder \(path) is missing"
            case .folderNotOnStoreVolume(let path): "the watched folder \(path) is no longer on the store's volume"
            case .unknownFolder(let id): "no watched folder with id \(id)"
            }
        }
    }

    public let journal: Journal
    public let locations: EngineLocations
    let layout: StoreLayout
    let hooks: StoreTestHooks
    /// The engine's data folder and store, never walked into.
    let excluded: Set<FileIdentity>
    let storeDevice: dev_t
    private var lastOperation: Task<Void, Never>?

    private init(journal: Journal, locations: EngineLocations, hooks: StoreTestHooks,
                 excluded: Set<FileIdentity>, storeDevice: dev_t) {
        self.journal = journal
        self.locations = locations
        layout = StoreLayout(root: locations.storeRoot)
        self.hooks = hooks
        self.excluded = excluded
        self.storeDevice = storeDevice
    }

    /// Creates the data folder and the store (mode 0700, excluded from Time Machine) if needed.
    public static func open(journal: Journal, locations: EngineLocations) async throws -> SnapshotStore {
        try await open(journal: journal, locations: locations, hooks: StoreTestHooks())
    }

    package static func open(journal: Journal, locations: EngineLocations, hooks: StoreTestHooks) async throws
        -> SnapshotStore
    {
        let layout = StoreLayout(root: locations.storeRoot)
        let dataRoot = locations.root.path
        let (excluded, device) = try await StoreFiles.perform { () throws -> (Set<FileIdentity>, dev_t) in
            if mkdir(dataRoot, 0o700) != 0 && errno != EEXIST {
                throw StoreFiles.Problem.system("mkdir", path: dataRoot, errno: errno)
            }
            try StoreFiles.prepareRootBlocking(layout)
            let store = try WatchCheck.identity(of: layout.root)
            return ([try WatchCheck.identity(of: dataRoot), store], store.device)
        }
        return SnapshotStore(journal: journal, locations: locations, hooks: hooks, excluded: excluded,
                             storeDevice: device)
    }

    // MARK: Operations

    /// Starts watching `path`: checks it can be watched (`WatchRefusal`), records the folder with the
    /// default ignore rules, and takes its baseline snapshot. `eventID`, read before the baseline
    /// started, is saved with it: changes made during the baseline are replayed after it.
    public func watch(_ path: String, eventID: UInt64? = nil, progress: CopyProgress? = nil) async throws
        -> (folder: Folder, baseline: CaptureResult)
    {
        let layout = layout
        let dataRoot = locations.root.path
        let target = try await StoreFiles.perform {
            try WatchCheck.checkBlocking(path, storeRoot: layout.root, dataRoot: dataRoot)
        }
        let newKey = try PathKey.key(for: String(target.path.dropFirst()), caseSensitive: target.caseSensitive)
        for folder in try await journal.folders()
        where try PathKey.key(for: String(folder.path.dropFirst()), caseSensitive: target.caseSensitive) == newKey {
            throw WatchRefusal.alreadyWatched(target.path)
        }
        let watched = try await journal.folders().map { (path: $0.path, rootInode: $0.rootInode) }
        try await StoreFiles.perform { try WatchCheck.checkOverlapBlocking(target, watched: watched) }
        // The same folder (inode on this volume), unwatched while its history lasts: reattached, and
        // compared with that history instead of a new baseline.
        if let old = try await journal.unwatchedFolder(rootInode: UInt64(target.identity.inode)) {
            let folder = try await journal.reattach(old.id, path: target.path, deviceUUID: target.deviceUUID)
            do {
                return (folder, try await rescan(folder: folder.id, eventID: eventID, deviceUUID: target.deviceUUID,
                                                 progress: progress))
            } catch {
                throw BaselineFailed(folder: folder, underlying: error)
            }
        }
        let folder = try await journal.addFolder(path: target.path, caseSensitive: target.caseSensitive,
                                                 deviceUUID: target.deviceUUID, rootInode: UInt64(target.identity.inode))
        do {
            return (folder, try await baseline(folder: folder.id, eventID: eventID, progress: progress))
        } catch {
            // The folder is in the list now: the caller watches it, and the baseline is retried.
            throw BaselineFailed(folder: folder, underlying: error)
        }
    }

    /// Stops recording the folder; its history expires with the normal retention, and watching the
    /// same folder again before then reattaches it (`Journal.unwatch`). The caller stops watching
    /// it first.
    @discardableResult
    public func unwatch(folder: FolderID) async throws -> Date {
        try await serialized { store in try await store.journal.unwatch(folder) }
    }

    /// Copies everything in the folder that the history does not already describe, and records
    /// what is gone as deleted.
    public func baseline(folder: FolderID, eventID: UInt64? = nil, progress: CopyProgress? = nil) async throws
        -> CaptureResult
    {
        try await serialized { store in
            let folder = try await store.folder(folder)
            return try await store.run(folder, scope: .everything, rules: try Self.rules(of: folder),
                                       trigger: .baseline, label: nil, sessionID: nil, agent: nil,
                                       events: eventID.map { EventState(id: $0, deviceUUID: folder.deviceUUID) },
                                       progress: progress)
        }
    }

    /// Compares the whole folder with its history after watching was interrupted (a restart without
    /// usable FSEvents history, dropped events): records what changed and what is gone with trigger
    /// `rescan`, then saves `eventID` and the volume's `deviceUUID` as where watching resumes.
    /// `trigger` is `baseline` for a folder with no history yet (its first baseline was interrupted).
    public func rescan(folder: FolderID, eventID: UInt64?, deviceUUID: String?,
                       trigger: SnapshotTrigger = .rescan, progress: CopyProgress? = nil,
                       review: CaptureReview? = nil) async throws
        -> CaptureResult
    {
        try await serialized { store in
            let folder = try await store.folder(folder)
            return try await store.run(folder, scope: .everything, rules: try Self.rules(of: folder),
                                       trigger: trigger, label: nil, sessionID: nil, agent: nil,
                                       events: EventState(id: eventID, deviceUUID: deviceUUID), progress: progress,
                                       review: review)
        }
    }

    /// Brings the history of `paths` (relative to the folder, each with everything below it) up to
    /// date with the disk: copies what changed and records what is gone as deleted. Ignored paths are
    /// left alone. Returns a result without a snapshot when nothing changed.
    /// `eventID`: the FSEvents event these paths' changes bring the folder up to, saved with the
    /// snapshot (or on its own when nothing changed).
    /// `review`: see `CaptureReview`.
    public func capture(folder: FolderID, paths: [String], trigger: SnapshotTrigger = .change,
                        label: String? = nil, sessionID: String? = nil, agent: String? = nil,
                        eventID: UInt64? = nil, review: CaptureReview? = nil) async throws -> CaptureResult
    {
        try await serialized { store in
            let folder = try await store.folder(folder)
            let roots = try Self.outermost(paths, caseSensitive: folder.caseSensitive)
            return try await store.run(folder, scope: .paths(roots), rules: try Self.rules(of: folder),
                                       trigger: trigger, label: label, sessionID: sessionID, agent: agent,
                                       events: eventID.map { EventState(id: $0, deviceUUID: folder.deviceUUID) },
                                       review: review)
        }
    }

    /// Records a checkpoint: a snapshot without entries, so the folder's state at it is its newest
    /// recorded versions. Nothing is copied and it is not queued behind other store operations: a
    /// capture still running records after it. `approximatePaths` are paths whose newest changes
    /// it does not include (see `Snapshot.approximatePaths`).
    public func recordCheckpoint(folder: FolderID, label: String?, sessionID: String?, agent: String?,
                                 promptID: String? = nil, approximate: Bool, approximatePaths: [String] = [],
                                 approximateReasons: [String: [ApproximateReason]] = [:],
                                 approximateReason: ApproximateReason? = nil) async throws -> Snapshot
    {
        var draft = SnapshotDraft(folderID: folder, trigger: .checkpoint, label: label, sessionID: sessionID, agent: agent,
                                  entries: [], approximate: approximate || !approximatePaths.isEmpty,
                                  approximatePaths: approximatePaths)
        draft.promptID = promptID
        draft.approximateReasons = approximateReasons
        draft.approximateReason = approximateReason
        return try await journal.record(draft)
    }

    /// Replaces the folder's ignore rules. Paths the old rules ignored and the new ones include are
    /// copied in a baseline snapshot first; paths that become ignored keep their history, and nothing
    /// is recorded as deleted.
    public func setIgnoreRules(_ text: String, folder: FolderID) async throws -> CaptureResult? {
        try await serialized { store in
            let folder = try await store.folder(folder)
            let old = try Self.rules(of: folder)
            let new = try IgnoreRules(text, caseSensitive: folder.caseSensitive)
            var result: CaptureResult?
            // Only removing a rule can include a path that was ignored.
            if !Set(old.rules.map(\.source)).isSubset(of: new.rules.map(\.source)) {
                result = try await store.run(folder, scope: .newlyIncluded(previous: old), rules: new,
                                             trigger: .baseline, label: "ignore rules changed",
                                             sessionID: nil, agent: nil, events: nil)
            }
            try await store.journal.setIgnoreRules(text, folder: folder.id)
            return result
        }
    }

    // MARK: Running a capture

    func folder(_ id: FolderID) async throws -> Folder {
        guard let folder = try await journal.folder(id) else { throw Problem.unknownFolder(id) }
        return folder
    }

    static func rules(of folder: Folder) throws -> IgnoreRules {
        try IgnoreRules(folder.ignoreRules, caseSensitive: folder.caseSensitive)
    }

    /// Where watching a folder has got to, saved after a capture.
    private struct EventState {
        var id: UInt64?
        var deviceUUID: String?
    }

    private func run(_ folder: Folder, scope: CaptureScope, rules: IgnoreRules, trigger: SnapshotTrigger,
                     label: String?, sessionID: String?, agent: String?, events: EventState?,
                     progress: CopyProgress? = nil, review: CaptureReview? = nil) async throws
        -> CaptureResult
    {
        let result = try await copyAndRecord(folder, scope: scope, rules: rules, trigger: trigger, label: label,
                                             sessionID: sessionID, agent: agent, eventID: events?.id,
                                             progress: progress, review: review)
        // Saved with the snapshot already, unless nothing was recorded or the volume UUID changed. If
        // the agent stops in between, the old state stays: the changes are found again, harmlessly.
        if let events, result.snapshot == nil || events.deviceUUID != folder.deviceUUID || events.id == nil {
            try await journal.setEventState(folder: folder.id, lastEventID: events.id, deviceUUID: events.deviceUUID)
        }
        return result
    }

    /// With `recordEmpty`, a snapshot is recorded even when nothing changed (a restore's "before
    /// restore" and "restore" snapshots mark a point in the timeline). `finishesRestore` is the pending
    /// restore whose row the snapshot's transaction deletes.
    func copyAndRecord(_ folder: Folder, scope: CaptureScope, rules: IgnoreRules, trigger: SnapshotTrigger,
                       label: String?, sessionID: String?, agent: String?, eventID: UInt64?,
                       recordEmpty: Bool = false, finishesRestore: String? = nil,
                       progress: CopyProgress? = nil, review: CaptureReview? = nil,
                       widening: Widening = Widening()) async throws
        -> CaptureResult
    {
        let roots: [String]? = if case .paths(let paths) = scope { paths } else { nil }
        let held = try Set((review?.held ?? []).map { try PathKey.key(for: $0, caseSensitive: folder.caseSensitive) })
        let current = try await journal.currentEntries(folder: folder.id, roots: roots)
        let pending = try await journal.beginSnapshot(folder: folder.id)
        do {
            let partial = try await StoreFiles.makePartialDirectory(pending, in: layout)
            var draftJob = CopyJob(folderPath: folder.path, device: storeDevice, rules: rules, scope: scope,
                              current: current, excluded: excluded, partialDirectory: partial,
                              storedPrefix: StoreLayout.snapshotRelative(pending), hooks: hooks, cancel: CancelFlag(),
                              progress: progress)
            draftJob.held = held
            let job = draftJob
            let outcome = try await withTaskCancellationHandler {
                try await StoreFiles.perform { try Copier.runBlocking(job) }
            } onCancel: {
                job.cancel.set()
            }
            let removed = try Self.removedRootFolders(outcome, roots: roots, current: current, caseSensitive: folder.caseSensitive)
            if let wider = try widening.next(after: outcome, removedRoots: removed, scope: scope,
                                             caseSensitive: folder.caseSensitive) {
                try await discard(pending)
                return try await copyAndRecord(
                    folder, scope: wider.scope, rules: rules, trigger: trigger, label: label, sessionID: sessionID,
                    agent: agent, eventID: eventID, recordEmpty: recordEmpty, finishesRestore: finishesRestore,
                    progress: progress, review: review, widening: wider.widening)
            }
            guard !outcome.entries.isEmpty || recordEmpty else {
                try await discard(pending)
                return CaptureResult(snapshot: nil, outcome)
            }
            // What was copied may include changes made after a checkpoint's marker: then it is not
            // recorded, and the capture is made again without those paths.
            if let review {
                let caseSensitive = folder.caseSensitive
                let items = outcome.entries.map { draft in
                    CaptureReview.Item(draft: draft, previous: (try? PathKey.key(for: draft.relativePath,
                                                                                caseSensitive: caseSensitive)).flatMap { current[$0] })
                }
                let more = await review.check(items)
                if !more.isEmpty {
                    try await discard(pending)
                    throw CaptureHeldBack(paths: more)
                }
            }
            progress?.set(.recording)
            let layout = layout
            let afterPublish = hooks.afterPublish
            try await StoreFiles.perform {
                try StoreFiles.publishBlocking(pending, in: layout)
                afterPublish?()
                DurableSteps.passed("publish")
            }
            let snapshot = try await journal.record(SnapshotDraft(
                uuid: pending.uuid, folderID: folder.id, trigger: trigger, label: label, sessionID: sessionID,
                agent: agent, entries: outcome.entries, lastEventID: eventID, finishesRestore: finishesRestore))
            return CaptureResult(snapshot: snapshot, outcome)
        } catch {
            // Best effort: if this fails too, the pending row stays and the startup check finishes it.
            try? await discard(pending)
            throw error
        }
    }

    /// A capture of some paths finds a folder above one of them gone: renamed or moved during the
    /// capture (or deleted). Recording its paths as deleted would lose the rename: the new name's
    /// event comes in a later capture, and renames are only paired within one. So the capture is made
    /// again, wider: first from the deepest folder above it that is still there (a rename in place),
    /// then, if paths of a vanished folder are still deleted without a new name (moved elsewhere in
    /// the folder, or deleted), the whole folder. A folder vanishing again during the wider capture
    /// widens it again; the whole folder is the end of it.
    ///
    /// A requested path that is itself a folder gone without a new name counts the same (first its
    /// parent, then the whole folder): over 5,000 events collapse to their top-level folders, so
    /// the nightly mass rename captured `lib` after `lib` became `src` and recorded 10,000 files as
    /// deleted, then created.
    struct Widening: Sendable {
        var vanished: Set<String> = []
        var steps = 0

        func next(after outcome: CopyOutcome, removedRoots: [VanishedFolder] = [], scope: CaptureScope,
                  caseSensitive: Bool) throws -> (scope: CaptureScope, widening: Widening)?
        {
            guard case .paths(let roots) = scope else { return nil }
            var widening = self
            widening.steps += 1
            // A root already widened past (its parent was in scope) is not new.
            let gone = outcome.vanished + removedRoots.filter { !vanished.contains($0.key) }
            if !gone.isEmpty {
                widening.vanished.formUnion(gone.map(\.key))
                guard widening.steps < 3 else { return (.everything, widening) }
                let existing = gone.map(\.existing)
                if existing.contains("") { return (.everything, widening) }
                let wider = try SnapshotStore.outermost(roots + existing, caseSensitive: caseSensitive)
                return (.paths(wider), widening)
            }
            // Wider already: paths of a vanished folder deleted without a new name in this scope.
            let unpaired = outcome.entries.contains { draft in
                guard draft.kind == .deleted, draft.movedTo == nil,
                      let key = try? PathKey.key(for: draft.relativePath, caseSensitive: caseSensitive) else { return false }
                return vanished.contains { key == $0 || key.hasPrefix($0 + "/") }
            }
            return unpaired ? (.everything, widening) : nil
        }
    }

    /// Requested paths that were folders in the history and are now recorded as deleted without a
    /// new name: renamed or moved, perhaps, to a place outside the capture. `existing` is the parent.
    static func removedRootFolders(_ outcome: CopyOutcome, roots: [String]?, current: [String: Entry],
                                   caseSensitive: Bool) throws -> [VanishedFolder] {
        guard let roots else { return [] }
        let rootKeys = try Dictionary(roots.map { (try PathKey.key(for: $0, caseSensitive: caseSensitive), $0) }) { a, _ in a }
        var found: [VanishedFolder] = []
        for draft in outcome.entries where draft.kind == .deleted && draft.movedTo == nil {
            let key = try PathKey.key(for: draft.relativePath, caseSensitive: caseSensitive)
            guard let root = rootKeys[key], current[key]?.kind == .dir else { continue }
            let parent = root.lastIndex(of: "/").map { String(root[..<$0]) } ?? ""
            found.append(VanishedFolder(key: key, existing: parent))
        }
        return found
    }

    /// Removes an unrecorded snapshot's directories and its pending row. A recorded snapshot is never
    /// touched.
    private func discard(_ pending: PendingSnapshot) async throws {
        guard try await !journal.isRecorded(pending) else { return }
        let layout = layout
        try await StoreFiles.perform {
            try StoreFiles.removeTreeBlocking(StoreLayout.partialRelative(pending), in: layout)
            try StoreFiles.removeTreeBlocking(StoreLayout.snapshotRelative(pending), in: layout)
        }
        try await journal.cancelSnapshot(pending)
    }

    /// Runs operations one after another: a capture reads the history, copies, then records, and
    /// another one in between would compare against a history about to change.
    func serialized<T: Sendable>(_ operation: @escaping @Sendable (SnapshotStore) async throws -> T)
        async throws -> T
    {
        let previous = lastOperation
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await operation(self)
        }
        lastOperation = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Valid relative paths, without duplicates and without paths below another one in the list
    /// (a path is captured with everything below it).
    static func outermost(_ paths: [String], caseSensitive: Bool) throws -> [String] {
        var byKey: [String: String] = [:]
        for path in paths {
            do {
                byKey[try PathKey.key(for: path, caseSensitive: caseSensitive)] = path
            } catch let problem as PathKey.Problem {
                throw Journal.Problem.invalidPath(path, problem)
            }
        }
        let keys = Set(byKey.keys)
        return byKey.filter { key, _ in
            var prefix = ""
            for component in key.split(separator: "/").dropLast() {
                prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
                if keys.contains(prefix) { return false }
            }
            return true
        }
        .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
        .map(\.value)
    }
}

/// What a capture did. `snapshot` is nil when nothing had changed (nothing was recorded).
public struct CaptureResult: Sendable, Equatable {
    public var snapshot: Snapshot?
    /// Entries recorded, deletions included.
    public var entries: Int
    /// Files and symlinks cloned.
    public var copied: Int
    /// Directory copies made.
    public var directories: Int
    /// Items unchanged since their newest entry, not copied again.
    public var unchanged: Int
    public var deletionsRecorded: Int
    /// Renames recorded (each a deleted entry with `movedTo` and a new one with `movedFrom`).
    public var renames: Int
    /// iCloud dataless items: recorded with issue `dataless`, never read or downloaded.
    public var dataless: [String]
    /// Items that could not be read: recorded with issue `unreadable` where their kind is known.
    public var unreadable: [String]
    /// FIFOs, sockets and devices: not copied.
    public var skippedSpecial: [String]
    /// Other volumes mounted inside the folder: not walked into.
    public var nestedMounts: [String]
    /// The engine's own data, if it is inside the folder after all: never walked into.
    public var skippedEngineData: [String]
    /// Items copied without some of their metadata: recorded with issue `metadata_not_preserved`.
    public var metadataNotPreserved: [String]

    init(snapshot: Snapshot?, _ outcome: CopyOutcome) {
        self.snapshot = snapshot
        entries = snapshot == nil ? 0 : outcome.entries.count
        copied = outcome.copied
        directories = outcome.directories
        unchanged = outcome.unchanged
        deletionsRecorded = outcome.deletionsRecorded
        renames = outcome.renames
        dataless = outcome.dataless
        unreadable = outcome.unreadable
        skippedSpecial = outcome.skippedSpecial
        nestedMounts = outcome.nestedMounts
        skippedEngineData = outcome.skippedEngineData
        metadataNotPreserved = outcome.metadataNotPreserved
    }
}

/// Lets the watcher keep a pending checkpoint free of changes made after its marker. `held` paths
/// (each with everything below it) are left alone by the capture: not copied, not recorded as
/// deleted, their history kept. Once the copy is done and before anything is recorded, `check` is
/// given the entries about to be recorded (each with the history's newest entry for its path) and
/// returns the paths of those that changed after the marker; if there are any, the capture records
/// nothing and throws `CaptureHeldBack`.
public struct CaptureReview: Sendable {
    public struct Item: Sendable {
        public var draft: EntryDraft
        public var previous: Entry?
    }

    public var held: [String]
    public var check: @Sendable ([Item]) async -> [String]

    public init(held: [String], check: @escaping @Sendable ([Item]) async -> [String]) {
        self.held = held
        self.check = check
    }
}

/// A capture that recorded nothing because `paths` changed after a pending checkpoint's marker.
public struct CaptureHeldBack: Error, Sendable {
    public var paths: [String]
}
