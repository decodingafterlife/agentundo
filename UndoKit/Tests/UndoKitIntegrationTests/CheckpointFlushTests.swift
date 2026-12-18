import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoIPC
import UndoTestSupport

/// Engine configuration whose watcher never records on its own during a test: a checkpoint can only
/// include a change made just before it through its flush marker.
private func markerConfiguration(_ locations: EngineLocations, source: any FileEventSource = FSEventsSource(),
                                 flushWait: Duration = .seconds(2)) -> AgentEngine.Configuration {
    var configuration = engineConfiguration(locations)
    configuration.eventSource = source
    configuration.watchTiming.quiet = .seconds(60)
    configuration.watchTiming.maximumDelay = .seconds(120)
    configuration.watchTiming.flushWait = flushWait
    return configuration
}

private func writeFile(_ path: String, _ text: String) throws {
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    let bytes = Array(text.utf8)
    guard Darwin.write(fd, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
}

private func markerFiles(_ locations: EngineLocations, _ folder: Folder) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: locations.markersDirectory.appendingPathComponent(folder.uuid).path)
}

private func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
}

@Suite("Checkpoint flush markers", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct CheckpointFlushTests {
    @Test("write, then checkpoint at once with no sleep, 50 rounds: every checkpoint includes the write")
    func writeThenCheckpoint() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project").path
        let engine = AgentEngine(configuration: markerConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: watched, requestID: nil))
        let journal = try #require(await engine.currentJournal)
        for round in 0..<50 {
            try writeFile(watched + "/f\(round).txt", "round \(round)")
            guard case .checkpoint(let checkpoint) = try await engine.expect(
                .checkpoint(path: watched, label: "round \(round)", sessionID: nil, agent: "cli"))
            else { Issue.record("no checkpoint"); break }
            let history = try await journal.history(of: "f\(round).txt")
            #expect(!checkpoint.approximate, "round \(round)")
            #expect(history.count == 1 && history[0].snapshotID <= checkpoint.id, "round \(round): \(history)")
        }
        await engine.stop()
    }

    @Test("100 checkpoints: marker events never cause a rescan, and the marker directory is left empty")
    func markersNeverRescan() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            let watcher = Watcher(store: fixture.store, timing: fastTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            try await watcher.flush(folder: folder.id)  // whatever watching started with is recorded now
            let rescans = try #require(await watcher.statuses()[folder.id]).fullRescans
            let snapshots = try await fixture.journal.allSnapshots().count
            for round in 0..<100 {
                #expect(try await watcher.flush(folder: folder.id), "round \(round)")
                let checkpoint = try await watcher.checkpoint(folder: folder.id, label: nil, sessionID: nil, agent: "test")
                #expect(!checkpoint.approximate, "round \(round)")
            }
            // Late marker events (their removal) arrive too: give them time to be seen, then check again.
            try await Task.sleep(for: .milliseconds(300))
            try await watcher.flush(folder: folder.id)
            #expect(await watcher.statuses()[folder.id]?.fullRescans == rescans)
            let added = try await fixture.journal.allSnapshots().dropFirst(snapshots)
            #expect(added.count == 100 && added.allSatisfy { $0.trigger == .checkpoint })
            try await waitUntil("markers removed") { try markerFiles(fixture.locations, folder).isEmpty }
            await watcher.stop()
        }
    }

    @Test("concurrent checkpoints on one folder each wait for their own marker")
    func concurrentFlushes() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            let watcher = Watcher(store: fixture.store, timing: WatchTiming(quiet: .seconds(60), maximumDelay: .seconds(120)))
            let (folder, _) = try await watcher.watch(fixture.watched)
            try await watcher.flush(folder: folder.id)
            for round in 0..<5 {
                try fixture.write("c\(round).txt", "\(round)")
                let results = try await withThrowingTaskGroup(of: Bool.self) { group in
                    for _ in 0..<10 { group.addTask { try await watcher.flush(folder: folder.id) } }
                    return try await group.reduce(into: [Bool]()) { $0.append($1) }
                }
                #expect(results == Array(repeating: true, count: 10), "round \(round)")
                #expect(try await fixture.journal.history(of: "c\(round).txt").count == 1)
            }
            try await waitUntil("markers removed") { try markerFiles(fixture.locations, folder).isEmpty }
            await watcher.stop()
        }
    }

    @Test("a marker that never arrives: the hook's checkpoint gives up after 100 ms and is approximate; others wait flushWait")
    func boundedWait() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project").path
        let source = ScriptedEventSource()
        let engine = AgentEngine(configuration: markerConfiguration(locations, source: source, flushWait: .milliseconds(400)))
        await engine.start()
        _ = try await engine.expect(.watch(path: watched, requestID: nil))
        _ = try await engine.expect(.checkpoint(path: watched, label: "settle", sessionID: nil, agent: "cli"))
        source.withholdFlushes = true
        // An event that comes while the marker is awaited: it cannot be told to be before or after it.
        // Made the moment the marker is (a sleep raced the 100 ms wait on a loaded CI runner).
        source.onNextWithheldFlush {
            FileManager.default.createFile(atPath: watched + "/late.txt", contents: Data("late".utf8))
            source.send([.itemCreated, .itemIsFile], folder: watched, ["late.txt"])
        }

        var start = ContinuousClock.now
        guard case .checkpoint(let hook) = try await engine.expect(
            .checkpoint(path: watched, label: "before: rm -rf dist", sessionID: "s1", agent: "claude-code"))
        else { Issue.record("no checkpoint"); return }
        let hookTime = ContinuousClock.now - start
        #expect(hook.approximate)
        #expect(hook.approximatePaths == ["late.txt"] && hook.approximateReasons == ["late.txt": [.markerTimeout]], "\(hook)")
        #expect(hookTime >= .milliseconds(100))  // the 150 ms budget is checked on the startup volume below

        start = ContinuousClock.now
        guard case .checkpoint(let cli) = try await engine.expect(.checkpoint(path: watched, label: nil, sessionID: nil, agent: "cli"))
        else { Issue.record("no checkpoint"); return }
        #expect(cli.approximate)
        #expect(cli.approximateReason == .markerTimeout
                || (cli.approximateReasons?.values.allSatisfy { $0 == [.markerTimeout] } ?? false), "\(cli)")
        #expect(ContinuousClock.now - start >= .milliseconds(400))

        guard case .timeline(let timeline) = try await engine.expect(.timeline(path: watched, since: nil, until: nil, limit: 10))
        else { Issue.record("no timeline"); return }
        #expect(timeline.snapshots.first { $0.id == hook.id }?.approximate == true)
        #expect(timeline.snapshots.first { $0.id == hook.id }?.approximateReasons == ["late.txt": [.markerTimeout]])
        #expect(timeline.snapshots.filter { $0.label == "settle" }.allSatisfy { !$0.approximate })
        await engine.stop()
    }
}

/// Timings where recording costs what it costs for real: a disk image's barriers take about 10 ms
/// each (several per checkpoint), the internal SSD's well under 1 ms. Throwaway temporary folders.
@Suite("Checkpoint timing on the startup volume", .exclusiveTestWork, .timeLimit(.minutes(5)))
struct CheckpointTimingTests {
    @Test("200 rounds of write then hook-path checkpoint: marker wait with the capture, recording, total")
    func measurement() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        let journal = try await HistoryStartup.open(locations: fixture.locations, clock: SystemWallClock()).journal
        let store = try await SnapshotStore.open(journal: journal, locations: fixture.locations)
        let watcher = Watcher(store: store, timing: WatchTiming(quiet: .seconds(60), maximumDelay: .seconds(120)))
        let (folder, _) = try await watcher.watch(fixture.watched)
        try await watcher.flush(folder: folder.id)
        var flushes: [Double] = [], records: [Double] = [], totals: [Double] = [], quiet: [Double] = []
        var approximate = 0
        for round in 0..<200 {
            var start = ContinuousClock.now
            try await watcher.flush(folder: folder.id, markerWait: .milliseconds(100))
            quiet.append(milliseconds(ContinuousClock.now - start))

            try fixture.write("f\(round).txt", "round \(round)")
            start = ContinuousClock.now
            let complete = try await watcher.flush(folder: folder.id, markerWait: .milliseconds(150))
            let flushed = ContinuousClock.now
            _ = try await store.recordCheckpoint(folder: folder.id, label: nil, sessionID: "measure", agent: "claude-code",
                                                 approximate: !complete)
            records.append(milliseconds(ContinuousClock.now - flushed))
            flushes.append(milliseconds(flushed - start))

            // The hook's checkpoint as the agent records it: marker, capture, review, recording.
            try fixture.write("g\(round).txt", "round \(round)")
            start = ContinuousClock.now
            let checkpoint = try await watcher.checkpoint(folder: folder.id, label: "round \(round)", sessionID: "measure",
                                                          agent: "claude-code", markerWait: HookTiming.markerWait,
                                                          deadline: HookTiming.checkpointDeadline)
            totals.append(milliseconds(ContinuousClock.now - start))
            if !checkpoint.approximate {
                let history = try await journal.history(of: "g\(round).txt")
                #expect(history.count == 1 && history[0].snapshotID < checkpoint.id, "round \(round)")
            } else {
                approximate += 1
            }
            if complete {
                let history = try await journal.history(of: "f\(round).txt")
                #expect(history.count == 1 && history[0].snapshotID <= checkpoint.id, "round \(round)")
            } else {
                approximate += 1
            }
        }
        await watcher.stop()
        try await journal.close()
        func summary(_ values: [Double]) -> String {
            let sorted = values.sorted()
            func at(_ fraction: Double) -> String { String(format: "%.1f", sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]) }
            return "p50 \(at(0.5)) p95 \(at(0.95)) max \(at(1)) ms"
        }
        print("""
            checkpoint timing, 200 rounds, latency 0.02 s, startup volume: \(approximate) approximate
              marker only (nothing changed): \(summary(quiet))
              marker + capture of the write: \(summary(flushes))
              recording the checkpoint:      \(summary(records))
              hook checkpoint after a write: \(summary(totals))
            """)
        // The guarantee is the bound and the marking, not the count: more than 5% approximate would
        // mean the marker itself got slow.
        #expect(approximate <= 20, "\(approximate) of 400 approximate")
    }

    @Test("a marker that never arrives: the hook's checkpoint returns once the 150 ms marker wait passes, marked approximate",
          .safety("R4"))
    func budget() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        let source = ScriptedEventSource()
        let engine = AgentEngine(configuration: markerConfiguration(fixture.locations, source: source))
        await engine.start()
        _ = try await engine.expect(.watch(path: fixture.watched, requestID: nil))
        _ = try await engine.expect(.checkpoint(path: fixture.watched, label: "settle", sessionID: nil, agent: "cli"))
        source.withholdFlushes = true
        var times: [Duration] = []
        for round in 0..<10 {
            try fixture.write("f\(round).txt", "\(round)")
            let start = ContinuousClock.now
            guard case .checkpoint(let checkpoint) = try await engine.expect(
                .checkpoint(path: fixture.watched, label: "round \(round)", sessionID: "s1", agent: "claude-code"))
            else { Issue.record("no checkpoint"); break }
            times.append(ContinuousClock.now - start)
            #expect(checkpoint.approximate)
        }
        await engine.stop()
        print("withheld marker, hook checkpoints: \(times.map { String(format: "%.1f", milliseconds($0)) }.joined(separator: " ")) ms")
        #expect(times.allSatisfy { $0 >= HookTiming.markerWait && $0 < (HookTiming.markerWait + .milliseconds(50)) * timingSlack },
                "\(times)")
    }
}
