import Darwin
import Foundation
import os

private let restoreLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "restore")

extension SnapshotStore {
    // MARK: Planning

    /// What restoring `scope` to `point` would do. Reads the history and the disk; writes nothing.
    /// The same plan is the preview, the whole of `--dry-run`, and what the user confirms.
    public func planRestore(folder: FolderID, scope: RestoreScope, at point: RestorePoint,
                            tier: LicenseTier) async throws -> RestorePlan {
        try await serialized { store in
            try await store.makePlan(folder: folder, scope: scope, point: point, tier: tier)
        }
    }

    func makePlan(folder id: FolderID, scope: RestoreScope, point: RestorePoint, tier: LicenseTier) async throws
        -> RestorePlan
    {
        let folder = try await folder(id)
        let (snapshot, time) = try await restoreTarget(point, folder: id)
        let since = await journal.restorableSince(tier: tier)
        guard time >= since else { throw RestoreProblem.outsideRetention(restorableSince: since) }
        let roots = try restoreRoots(scope, folder: folder)

        var target: [String: Entry] = [:]
        if let roots {
            for root in roots {
                var prefix = ""
                for component in try PathKey.components(of: root) {
                    prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
                    if let entry = try await journal.entry(prefix, folder: id, at: snapshot.id), entry.kind != .deleted {
                        target[entry.pathKey] = entry
                    }
                }
                for entry in try await journal.tree(folder: id, at: snapshot.id, under: root) { target[entry.pathKey] = entry }
            }
        } else {
            for entry in try await journal.tree(folder: id, at: snapshot.id) { target[entry.pathKey] = entry }
        }
        let latest = try await journal.currentEntries(folder: id, roots: roots)
        let walk = RestoreDisk.Job(folderPath: folder.path, device: storeDevice, rootInode: folder.rootInode, roots: roots,
                                   rules: try Self.rules(of: folder), excluded: excluded, isDataless: hooks.isDataless)
        let disk = try await StoreFiles.perform { try RestoreDisk.readBlocking(walk) }
        let candidates = MetadataChecks.candidates(target: target, latest: latest, disk: disk)
        let storeRoot = layout.root, device = storeDevice
        let metadata = try await StoreFiles.perform {
            try MetadataChecks.readBlocking(candidates, folderPath: folder.path, device: device, rootInode: folder.rootInode,
                                            storeRoot: storeRoot)
        }
        let rootKeys = try roots?.map { try PathKey.key(for: $0, caseSensitive: folder.caseSensitive) }

        // A path that existed neither then nor now.
        var absent: [String] = []
        for (root, key) in zip(roots ?? [], rootKeys ?? []) where target[key] == nil && disk.items[key] == nil {
            if roots?.count == 1 {
                let last = try await journal.lastExisted(root, folder: id, before: snapshot.id)
                throw RestoreProblem.notPresent(path: root, lastExisted: last)
            }
            absent.append(root)
        }
        var gapNotice: GapNotice?
        if case .time(let date) = point { gapNotice = try await journal.gapNotice(at: date, folder: id) }

        var plan = RestorePlanner.plan(RestorePlanner.Input(
            folder: folder, scope: scope, point: point, targetSnapshot: snapshot, targetTime: time, target: target,
            latest: latest, disk: disk, metadata: metadata, rootKeys: rootKeys, gapNotice: gapNotice, user: geteuid()))
        if !absent.isEmpty {
            plan.cannot += absent.map { RestoreCannot(path: $0, reason: .didNotExist) }
            plan.hash = RestorePlanner.hash(plan.targetSnapshot, plan.actions, plan.cannot)
        }
        return plan
    }

    private func restoreTarget(_ point: RestorePoint, folder: FolderID) async throws -> (Snapshot, Date) {
        switch point {
        case .time(let date):
            guard let snapshot = try await journal.snapshot(at: date, folder: folder) else {
                throw RestoreProblem.nothingRecorded(date)
            }
            return (snapshot, date)
        case .snapshot(let id):
            guard let snapshot = try await journal.snapshot(id), snapshot.folderID == folder else {
                throw RestoreProblem.snapshotNotInFolder(id)
            }
            return (snapshot, snapshot.createdAt)
        }
    }

    private func restoreRoots(_ scope: RestoreScope, folder: Folder) throws -> [String]? {
        switch scope {
        case .folder: return nil
        case .paths(let paths):
            guard !paths.isEmpty else { throw RestoreProblem.noPaths }
            return try Self.outermost(paths, caseSensitive: folder.caseSensitive)
        }
    }

    // MARK: Restoring

    /// Runs a confirmed restore: plans again (refusing if anything changed since the preview), saves
    /// the current state of everything in scope in a "before restore" snapshot, changes the folder,
    /// then records the result in a "restore" snapshot. Never changes an item whose current version
    /// could not be saved first.
    public func restore(_ plan: RestorePlan, confirmation: RestoreConfirmation, tier: LicenseTier) async throws
        -> RestoreReport
    {
        try await serialized { store in
            try await store.runRestore(plan, confirmation: confirmation, tier: tier)
        }
    }

    private func runRestore(_ previewed: RestorePlan, confirmation: RestoreConfirmation, tier: LicenseTier) async throws
        -> RestoreReport
    {
        let plan: RestorePlan
        do {
            plan = try await makePlan(folder: previewed.folderID, scope: previewed.scope, point: previewed.point, tier: tier)
        } catch let problem as RestoreProblem {
            // The history the preview showed is gone (cleanup pruned it) or no longer says the same:
            // the user reviews again rather than getting a different restore.
            restoreLog.notice("restore re-plan failed: \(problem.description, privacy: .private)")
            throw RestoreProblem.planChanged
        }
        guard plan.hash == confirmation.planHash, plan.hash == previewed.hash else { throw RestoreProblem.planChanged }
        if plan.deletions > 0 && !confirmation.allowDeletes { throw RestoreProblem.deletionsNotConfirmed(plan.deletions) }
        let folder = try await folder(plan.folderID)
        let rules = try Self.rules(of: folder)
        let roots = try restoreRoots(plan.scope, folder: folder)
        let caseSensitive = folder.caseSensitive
        func key(_ path: String) -> String { (try? PathKey.key(for: path, caseSensitive: caseSensitive)) ?? path }

        var issues = plan.cannot.map { RestoreIssue(path: $0.path, reason: $0.description) }
        var actions = plan.actions
        if !confirmation.unlockLocked {
            for action in actions where action.locked {
                issues.append(RestoreIssue(path: action.path, reason: "it or its folder is locked, or its ACL denies deleting it; confirm unlocking to restore it"))
            }
            actions.removeAll(where: \.locked)
        }
        Self.dropOrphans(&actions, &issues)

        let directories = Array(Set(actions.map { Self.parentPath($0.path) } + (actions.compactMap(\.current).map { Self.parentPath($0.path) })))
            .sorted()
        let pending = try await journal.beginRestore(folder: folder.id, target: plan.targetSnapshot, targetTime: plan.targetTime,
                                                     initiator: confirmation.initiator, directories: directories)
        let when = ISO8601DateFormatter().string(from: plan.targetTime)
        do {
            let captureScope: CaptureScope = roots.map { .paths($0) } ?? .everything
            let before = try await copyAndRecord(
                folder, scope: captureScope, rules: rules, trigger: .beforeRestore,
                label: "Before restore to \(when) (\(confirmation.initiator.phrase))", sessionID: nil, agent: nil,
                eventID: nil, recordEmpty: true)
            guard let beforeSnapshot = before.snapshot else { throw RestoreProblem.planChanged }
            try await journal.setBeforeSnapshot(beforeSnapshot.id, restore: pending.uuid)
            if let hook = hooks.afterBeforeSnapshot { try await StoreFiles.perform { hook() } }

            // Never change an item whose current version is not saved, or that changed since the plan.
            let unsaved = Set((before.unreadable + before.dataless).map(key))
            let expected = try await journal.currentEntries(folder: folder.id, roots: roots)
            var spoiledFolders: [String] = []
            actions = actions.filter { action in
                guard let current = action.current else { return true }
                let saved = expected[key(current.path)]
                let isSaved = !unsaved.contains(key(current.path)) && saved.map { saved in
                    (saved.issue == nil || saved.issue == .metadataNotPreserved) && (saved.kind == .dir || saved.storedPath != nil)
                } == true
                let reason: String
                if !isSaved {
                    reason = "its current version could not be saved first"
                } else if let saved, current.matches(saved) {
                    return true
                } else {
                    reason = "it changed since the preview; its newer version was kept"
                }
                issues.append(RestoreIssue(path: current.path, reason: reason))
                if action.removedWithParent { spoiledFolders.append(current.path) }
                return false
            }
            // A folder swapped out with something unsaved or changed in it is kept as a whole.
            actions.removeAll { action in
                let spoiled = action.kind == .replace && action.current?.kind == .dir
                    && spoiledFolders.contains { $0.hasPrefix(action.current!.path + "/") }
                if spoiled { issues.append(RestoreIssue(path: action.path, reason: "something in it changed or could not be saved first")) }
                return spoiled
            }
            Self.dropOrphans(&actions, &issues)

            var scopeFolders: [String: Entry] = [:]
            for entry in try await journal.tree(folder: folder.id, at: plan.targetSnapshot.id) where entry.kind == .dir {
                if roots == nil || roots!.contains(where: { key(entry.relativePath) == key($0) || key(entry.relativePath).hasPrefix(key($0) + "/") }) {
                    scopeFolders[entry.pathKey] = entry
                }
            }
            let job = RestoreExecutor.Job(
                folderPath: folder.path, storeRoot: layout.root, device: storeDevice, rootInode: folder.rootInode,
                caseSensitive: caseSensitive, actions: actions, expected: expected, unlock: confirmation.unlockLocked,
                restoreUUID: pending.uuid, scopeFolders: scopeFolders, hooks: hooks)
            let result = try await StoreFiles.perform { try RestoreExecutor.runBlocking(job) }
            issues += result.issues
            if let hook = hooks.beforeRestoreRecord { try await StoreFiles.perform { hook() } }

            // The state left, recorded with the pending row's removal.
            var afterRoots = roots
            if roots != nil {
                afterRoots = try Self.outermost(roots! + actions.filter { $0.kind == .create }.map(\.path), caseSensitive: caseSensitive)
            }
            let after = try await copyAndRecord(
                folder, scope: afterRoots.map { .paths($0) } ?? .everything, rules: rules, trigger: .restore,
                label: "Restored to \(when) (\(confirmation.initiator.phrase))", sessionID: nil, agent: nil, eventID: nil,
                recordEmpty: true, finishesRestore: pending.uuid)
            guard let restoreSnapshot = after.snapshot else { throw RestoreProblem.planChanged }
            if !issues.isEmpty {
                try await journal.raiseAlert(.restoreIncomplete, details: [
                    "folder": folder.path, "target_time": when, "not_restored": issues.count,
                    "before_snapshot": beforeSnapshot.id,
                ])
            }
            return RestoreReport(targetTime: plan.targetTime, beforeSnapshot: beforeSnapshot, restoreSnapshot: restoreSnapshot,
                                 restored: result.restored, notRestored: issues, gapNotice: plan.gapNotice, notes: [RestorePlan.editorNote])
        } catch {
            // Nothing changed yet: forget the restore. Otherwise clean up as after an interruption (if
            // that fails too, the next start does it).
            do {
                if let row = try await journal.pendingRestores().first(where: { $0.uuid == pending.uuid }) {
                    if row.beforeSnapshotID == nil {
                        try await journal.removePendingRestore(pending.uuid)
                    } else {
                        _ = try await finishInterrupted(row)
                    }
                }
            } catch let cleanup {
                restoreLog.error("cleaning up a failed restore failed: \(String(describing: cleanup), privacy: .private)")
            }
            throw error
        }
    }

    /// Drops items that only go with a folder replaced by a file or symlink when that folder is not
    /// changed after all.
    private static func dropOrphans(_ actions: inout [RestoreAction], _ issues: inout [RestoreIssue]) {
        let replacedFolders = Set(actions.filter { $0.kind == .replace && $0.current?.kind == .dir && $0.target?.kind != .dir }
            .map(\.path))
        actions.removeAll { action in
            guard action.removedWithParent else { return false }
            let kept = replacedFolders.contains { action.path.hasPrefix($0 + "/") }
            if !kept { issues.append(RestoreIssue(path: action.path, reason: "a folder above it was not restored")) }
            return !kept
        }
    }

    static func parentPath(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    // MARK: Interrupted restores

    /// At start, before watching: finishes restores the agent stopped in the middle of. Removes their
    /// temporary items, raises a `restore_interrupted` alert (its "before restore" snapshot undoes
    /// it), and forgets them. Restores that had changed nothing are forgotten silently. A restore
    /// whose folder is missing now is kept for the next start. Returns the interrupted restores.
    public func finishInterruptedRestores() async throws -> [PendingRestore] {
        try await serialized { store in
            var finished: [PendingRestore] = []
            for pending in try await store.journal.pendingRestores() {
                if try await store.finishInterrupted(pending) { finished.append(pending) }
            }
            return finished
        }
    }

    private func finishInterrupted(_ pending: PendingRestore) async throws -> Bool {
        guard let beforeSnapshot = pending.beforeSnapshotID else {
            try await journal.removePendingRestore(pending.uuid)
            return false
        }
        let folder = try await folder(pending.folderID)
        let device = storeDevice
        let removed: Int
        do {
            removed = try await StoreFiles.perform {
                try RestoreExecutor.removeTemporaryItemsBlocking(folderPath: folder.path, device: device,
                                                                 rootInode: folder.rootInode,
                                                                 directories: pending.directories, restoreUUID: pending.uuid)
            }
        } catch SnapshotStore.Problem.folderMissing, SnapshotStore.Problem.folderNotOnStoreVolume,
                RestoreProblem.folderReplaced {
            return false
        }
        try await journal.raiseAlert(.restoreInterrupted, details: [
            "folder": folder.path, "target_time": ISO8601DateFormatter().string(from: pending.targetTime),
            "before_snapshot": beforeSnapshot, "initiator": pending.initiator.rawValue, "temporary_items_removed": removed,
        ])
        try await journal.removePendingRestore(pending.uuid)
        return true
    }
}

extension RestoreExecutor {
    /// Deletes every item named with the restore's temporary prefix in `directories` (folder-relative,
    /// opened without following symlinks; missing ones are skipped). Returns how many were removed.
    static func removeTemporaryItemsBlocking(folderPath: String, device: dev_t, rootInode: UInt64?,
                                             directories: [String], restoreUUID: String) throws -> Int {
        try StoreFiles.withoutMaterializing {
            let (rootFD, _) = try RestoreDisk.openRoot(folderPath, device: device, rootInode: rootInode)
            defer { close(rootFD) }
            let prefix = temporaryPrefix(restoreUUID)
            var removed = 0
            for directory in Set(directories + [""]) {
                var fd = dup(rootFD)
                var reachable = fd >= 0
                if !directory.isEmpty {
                    for component in directory.split(separator: "/") where reachable {
                        let child = openat(fd, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        close(fd)
                        fd = child
                        reachable = child >= 0
                    }
                }
                guard reachable else { continue }
                defer { close(fd) }
                let copy = dup(fd)
                guard copy >= 0, let stream = fdopendir(copy) else { continue }
                let names = StoreFiles.readNames(stream)
                closedir(stream)
                for name in names where name.hasPrefix(prefix) {
                    try removeTreeBlocking(name, in: fd, path: directory.isEmpty ? name : directory + "/" + name)
                    removed += 1
                }
            }
            return removed
        }
    }
}
