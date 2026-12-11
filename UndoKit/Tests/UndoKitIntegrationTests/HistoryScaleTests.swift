import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// Deterministic random numbers, so a failure can be reproduced.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.up)) - 1)]
}

/// About 100,000 entries: 10,000 paths (one folder of 1,000 files, the rest three levels deep),
/// a baseline and 999 later snapshots of 90 changes each, one hour apart (about 42 days), spread
/// over 50 agent sessions. The database sits in a temporary directory on the startup disk, like the
/// production one: no clones are needed, and on a disk image every commit's barrier flush becomes a
/// full flush of the image file (10 ms instead of 0.4 ms), which would only measure the image.
@Suite("History at scale", .timeLimit(.minutes(5)))
struct HistoryScaleTests {
    static let snapshotCount = 1000
    static let changesPerSnapshot = 90

    static let paths: [String] = (0..<1000).map { String(format: "big/f%04d.txt", $0) }
        + (0..<90).flatMap { m in (0..<10).flatMap { s in (0..<10).map { f in "src/m\(m)/s\(s)/file\(f).swift" } } }

    /// Seeds a journal through its public API and returns it with the clock and folder.
    static func seed(in directory: URL) async throws -> (Journal, TestWallClock, Folder, [Snapshot]) {
        let clock = TestWallClock()
        let journal = try await Journal.open(at: directory.appendingPathComponent("history.sqlite"), clock: clock)
        let folder = try await journal.addFolder(path: "/scale/project", caseSensitive: false)
        var random = SplitMix64(state: 42)
        var exists = Array(repeating: true, count: paths.count)
        var snapshots: [Snapshot] = []

        // Stored paths follow the store layout: <folder uuid>/<snapshot uuid>/<path>.
        let baseline = UUID().uuidString
        snapshots.append(try await journal.record(SnapshotDraft(uuid: baseline, folderID: folder.id, trigger: .baseline,
            entries: paths.map { EntryDraft(relativePath: $0, kind: .file, storedPath: "\(folder.uuid)/\(baseline)/\($0)") })))
        for index in 1..<snapshotCount {
            clock.advance(by: 3600)
            let uuid = UUID().uuidString
            var chosen = Set<Int>()
            while chosen.count < changesPerSnapshot { chosen.insert(Int.random(in: 0..<paths.count, using: &random)) }
            let entries = chosen.sorted().map { i -> EntryDraft in
                if exists[i], Int.random(in: 0..<20, using: &random) == 0 {
                    exists[i] = false
                    return EntryDraft(relativePath: paths[i], kind: .deleted)
                }
                exists[i] = true
                return EntryDraft(relativePath: paths[i], kind: .file, storedPath: "\(folder.uuid)/\(uuid)/\(paths[i])")
            }
            snapshots.append(try await journal.record(SnapshotDraft(
                uuid: uuid, folderID: folder.id, trigger: .change, sessionID: "run-\(index % 50)", entries: entries)))
        }
        return (journal, clock, folder, snapshots)
    }

    @Test("restore and cleanup queries use their indexes and stay fast with 100k entries")
    func queriesStayFast() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentundo-history-scale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Seeding floods the disk and the rest measures time: neither may overlap other heavy tests.
        try await ExclusiveTestWork.run { try await measureQueries(in: directory) }
    }

    private func measureQueries(in directory: URL) async throws {
        let continuous = ContinuousClock()
        var seeded: (Journal, TestWallClock, Folder, [Snapshot])?
        let seeding = milliseconds(try await continuous.measure { seeded = try await Self.seed(in: directory) })
        let (journal, clock, folder, snapshots) = seeded!
        let entryCount = try await journal.withReader { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries")! }
        #expect(entryCount > 99_000)

        // Every query searches a range of the index meant for it; none scans a table or a whole index.
        let cutoff = DatabaseTime.nanoseconds(clock.now().addingTimeInterval(-30 * 86_400))
        let someKey = try PathKey.key(for: Self.paths[1234], caseSensitive: false)
        let plans: [(HistoryQuery, [String])] = [
            (.snapshotAt(folder: folder.id, time: cutoff), [HistorySchema.Index.snapshotsByFolderTime]),
            (.entryAt(folder: folder.id, key: someKey, snapshot: snapshots[500].id), [HistorySchema.Index.entriesByPath]),
            (.tree(folder: folder.id, snapshot: snapshots[500].id, range: PathKey.descendantRange(ofDirectoryKey: "big")),
             [HistorySchema.Index.entriesByPath]),
            (.session("run-7"), [HistorySchema.Index.snapshotsBySession, HistorySchema.Index.entriesBySnapshot]),
            (.pruneEntries(cutoff: cutoff), [HistorySchema.Index.entriesBySuperseded]),
            (.storedPathReferenced("\(folder.uuid)/\(snapshots[1].uuid)/big/f0001.txt"), [HistorySchema.Index.entriesByStoredPath]),
        ]
        for (query, indexes) in plans {
            let plan = try await journal.queryPlan(query)
            for index in indexes {
                #expect(plan.contains { $0.hasPrefix("SEARCH") && $0.contains("INDEX \(index) (") }, "\(query): \(plan)")
            }
            for line in plan {
                #expect(!line.hasPrefix("SCAN entries") && !line.hasPrefix("SCAN snapshots"), "\(query) scans: \(plan)")
            }
        }

        var random = SplitMix64(state: 7)
        var lookups: [Double] = []
        var lookupsAtTime: [Double] = []
        for _ in 0..<200 {
            let path = Self.paths[Int.random(in: 0..<Self.paths.count, using: &random)]
            let snapshot = snapshots[Int.random(in: 0..<snapshots.count, using: &random)]
            lookupsAtTime.append(milliseconds(try await continuous.measure {
                _ = try await journal.snapshot(at: snapshot.createdAt.addingTimeInterval(1800), folder: folder.id)
            }))
            lookups.append(milliseconds(try await continuous.measure {
                _ = try await journal.entry(path, folder: folder.id, at: snapshot.id)
            }))
        }
        var trees: [Double] = []
        var treeSizes: [Int] = []
        for index in [100, 400, 700, 999] {
            trees.append(milliseconds(try await continuous.measure {
                treeSizes.append(try await journal.tree(folder: folder.id, at: snapshots[index].id, under: "big").count)
            }))
        }
        var sessions: [Double] = []
        var sessionSizes: [Int] = []
        for session in ["run-0", "run-17", "run-49"] {
            sessions.append(milliseconds(try await continuous.measure {
                sessionSizes.append(try await journal.changes(inSession: session).count)
            }))
        }
        #expect(treeSizes.allSatisfy { $0 > 800 && $0 <= 1000 })
        #expect(sessionSizes.allSatisfy { $0 >= 19 * Self.changesPerSnapshot })

        // Retention must not change any restorable state: sample it before and after cleanup.
        var samples: [(String, SnapshotID)] = []
        let restorable = await journal.restorableSince(tier: .pro)
        let window = snapshots.filter { $0.createdAt >= restorable }
        for _ in 0..<300 {
            samples.append((Self.paths[Int.random(in: 0..<Self.paths.count, using: &random)],
                            window[Int.random(in: 0..<window.count, using: &random)].id))
        }
        var before: [EntryID?] = []
        for (path, snapshot) in samples { before.append(try await journal.entry(path, folder: folder.id, at: snapshot)?.id) }
        let latestBefore = try await journal.tree(folder: folder.id, at: snapshots.last!.id).map(\.id)

        // The startup check on a store holding every snapshot's directory (the per-file check runs
        // only after a recovery and in cleanup batches, not at every start).
        let store = directory.appendingPathComponent("store", isDirectory: true)
        for snapshot in snapshots {
            try FileManager.default.createDirectory(
                at: store.appendingPathComponent(folder.uuid).appendingPathComponent(snapshot.uuid),
                withIntermediateDirectories: true)
        }
        var storeReport: StoreReport?
        let startupCheck = milliseconds(try await continuous.measure {
            storeReport = try await journal.checkStore(StoreLayout(root: store))
        })
        #expect(storeReport == StoreReport())

        var result: PruneResult?
        let prune = milliseconds(try await continuous.measure { result = try await journal.prune(tier: .pro) })
        var after: [EntryID?] = []
        for (path, snapshot) in samples { after.append(try await journal.entry(path, folder: folder.id, at: snapshot)?.id) }
        #expect(after == before)
        #expect(try await journal.tree(folder: folder.id, at: snapshots.last!.id).map(\.id) == latestBefore)
        #expect((result?.removedEntries ?? 0) > 20_000)

        let report = """
            history at scale: \(entryCount) entries seeded in \(Int(seeding)) ms; p95 path lookup \(percentile(lookups, 0.95)) ms, \
            p95 time-to-snapshot \(percentile(lookupsAtTime, 0.95)) ms, 1,000-file folder \(trees.max()!) ms, \
            session \(sessions.max()!) ms (\(sessionSizes.max()!) entries), prune \(prune) ms \
            (\(result?.removedEntries ?? 0) entries, \(result?.deletableStoredPaths.count ?? 0) copies), \
            startup check \(startupCheck) ms (\(snapshots.count) snapshot directories)
            """
        FileHandle.standardError.write(Data((report + "\n").utf8))
        // The query plans above are the real guarantee and stay strict everywhere. The time limits
        // are strict on a developer Mac and 5x looser on CI (GitHub Actions sets CI=true), where
        // shared runners are slow and uneven.
        let slack: Double = ProcessInfo.processInfo.environment["CI"] == "true" ? 5 : 1
        #expect(percentile(lookups, 0.95) < 5 * slack, "\(report)")
        #expect(percentile(lookupsAtTime, 0.95) < 5 * slack, "\(report)")
        #expect(trees.max()! < 50 * slack, "\(report)")
        #expect(sessions.max()! < 50 * slack, "\(report)")
        #expect(prune < 2000 * slack, "\(report)")
        #expect(startupCheck < 1000 * slack, "\(report)")
    }
}
