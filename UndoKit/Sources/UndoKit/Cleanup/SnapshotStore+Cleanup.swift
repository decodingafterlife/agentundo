import Darwin
import Foundation

/// What one cleanup pass did.
public struct CleanupReport: Sendable, Equatable {
    public var license: LicenseStatus
    public var tier: LicenseTier
    /// History before this time was removed.
    public var cutoff: Date
    public var removedEntries = 0
    public var removedSnapshots = 0
    public var deletedCopies = 0
    /// Queued copies kept because an entry refers to them again, or a folder copy that is not empty.
    public var keptCopies: [String] = []
    public var copies = CopyCheck()
    /// Unwatched folders whose history had all expired: forgotten, their emptied store folders removed.
    public var forgottenFolders: [String] = []
}

extension SnapshotStore {
    /// Copies deleted per store operation, so captures and restores run in between.
    static let deletionBatch = 500

    /// Removes history older than the license's window, deletes the store copies no entry refers to
    /// any more, then checks every remaining copy (missing or damaged ones are flagged and raise the
    /// `missing_copies` alert). Pruning and deleting run as store operations, one at a time with
    /// captures and restores, so a restore never loses a copy while it runs; a restore previewed
    /// before the prune refuses to run ("plan changed"). Never touches a watched folder.
    public func cleanup(license: LicenseStatus) async throws -> CleanupReport {
        let tier = license.retentionTier
        let prune = try await serialized { store in
            let result = try await store.journal.prune(tier: tier)
            if let hook = store.hooks.afterPrune { try await StoreFiles.perform { hook() } }
            return result
        }
        var report = CleanupReport(license: license, tier: tier, cutoff: prune.cutoff,
                                   removedEntries: prune.removedEntries, removedSnapshots: prune.removedSnapshots)
        while true {
            let batch = try await serialized { store in
                try await store.journal.completePendingDeletions(store.layout, limit: Self.deletionBatch)
            }
            report.deletedCopies += batch.deleted
            report.keptCopies += batch.kept
            if try await journal.pendingDeletions().isEmpty { break }
            // Only kept copies left: their rows are gone too, so this ends; guard against a loop anyway.
            if batch.deleted == 0 && batch.kept.isEmpty { break }
        }
        report.forgottenFolders = prune.forgottenFolders
        if !prune.forgottenFolders.isEmpty {
            let root = layout.root
            try await StoreFiles.perform { Self.removeEmptyFolderDirectoriesBlocking(prune.forgottenFolders, root: root) }
        }
        report.copies = try await journal.checkCopies(layout)
        if !report.copies.missing.isEmpty || !report.copies.damaged.isEmpty {
            try await journal.raiseAlert(.missingCopies, details: [
                "copies": report.copies.missing.count + report.copies.damaged.count,
                "damaged": report.copies.damaged.count,
                "entries": report.copies.marked,
            ])
        }
        return report
    }

    /// Removes the store folders of forgotten folders, and the empty snapshot folders in them, with
    /// `rmdir` only: anything still holding a file stays (and is reported by the startup check).
    static func removeEmptyFolderDirectoriesBlocking(_ uuids: [String], root: String) {
        for uuid in uuids where UUID(uuidString: uuid) != nil {
            let folder = URL(fileURLWithPath: root).appendingPathComponent(uuid, isDirectory: true)
            let inside = (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []
            for path in inside.sorted(by: { $0.split(separator: "/").count > $1.split(separator: "/").count }) {
                rmdir(folder.appendingPathComponent(path).path)  // fails, harmlessly, unless empty
            }
            rmdir(folder.path)
        }
    }
}
