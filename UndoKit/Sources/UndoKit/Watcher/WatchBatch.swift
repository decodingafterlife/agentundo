import Foundation

/// How long the watcher waits before recording changes, and how it retries.
public struct WatchTiming: Sendable, Equatable {
    /// Changes are recorded once no event came for this long...
    public var quiet: Duration
    /// ...or at the latest this long after the first event of a batch, so a file written constantly
    /// (a log) cannot hold recording off.
    public var maximumDelay: Duration
    /// How long the first half of a rename waits for its second half (same inode), so both land in
    /// one capture and are recorded as a rename.
    public var renameHold: Duration
    /// Waits before retrying a capture that failed; the last one repeats.
    public var retryDelays: [Duration]
    /// How often a missing folder is looked for again.
    public var missingRecheck: Duration
    /// How long a flush waits for its marker before recording what it has (`Watcher.flush`).
    public var flushWait: Duration
    /// How long a flush waits, marker included, for every change before its marker to be recorded,
    /// when its caller gives no deadline. Past it the flush returns as not complete.
    public var flushDeadline: Duration

    public init(quiet: Duration = .milliseconds(1500), maximumDelay: Duration = .seconds(10),
                renameHold: Duration = .seconds(1), retryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(300)],
                missingRecheck: Duration = .seconds(60), flushWait: Duration = .seconds(2),
                flushDeadline: Duration = .seconds(60)) {
        self.quiet = quiet
        self.maximumDelay = maximumDelay
        self.renameHold = renameHold
        self.retryDelays = retryDelays
        self.missingRecheck = missingRecheck
        self.flushWait = flushWait
        self.flushDeadline = flushDeadline
    }

    public static let standard = WatchTiming()
}

/// What to record for a batch of events.
struct WatchFlush: Sendable, Equatable {
    /// Relative paths to capture, each with everything below it.
    var paths: [String] = []
    /// Why the whole folder must be compared with its history instead (events were lost or cannot be
    /// trusted); `paths` is then empty.
    var fullRescan: String?
    /// The folder itself was moved, deleted or replaced: check it before anything else.
    var rootChanged = false
    /// The newest event ID taken: saved once these changes are recorded.
    var eventID: UInt64?
    /// Some events were replayed history (changes made while the agent was not watching).
    var replayed = false

    var hasWork: Bool { !paths.isEmpty || fullRescan != nil || rootChanged }
}

/// Collects one folder's events until it is time to record them. Pure: no I/O, time is passed in.
///
/// Flags never decide what happened to a path (FSEvents coalesces them); a path with any event is
/// captured, and the capture compares the disk with the history. Flags decide only what else must
/// happen: a rescan when events were lost, a check of the folder itself, waiting for the second half
/// of a rename.
struct WatchBatch {
    typealias Instant = ContinuousClock.Instant

    /// More distinct paths than this in one batch are captured as their top-level folders instead...
    static let collapseThreshold = 5_000
    /// ...and more events than this in one batch mean a full rescan.
    static let rescanThreshold = 50_000

    /// The folder as FSEvents reports paths (no trailing slash).
    let folderPath: String
    var rules: IgnoreRules
    let timing: WatchTiming
    /// True from a resume until FSEvents says the replayed history is done.
    private(set) var replaying: Bool

    private var paths: [String: String] = [:]  // path key -> relative path
    private var fullRescan: String?
    private var rootChanged = false
    private var eventID: UInt64?
    private var replayed = false
    private var eventCount = 0
    private var firstEvent: Instant?
    private var lastEvent: Instant?
    /// First halves of renames still waiting for their second half, by inode.
    private var unpairedRenames: [UInt64: Instant] = [:]

    init(folderPath: String, rules: IgnoreRules, timing: WatchTiming, replaying: Bool = false) {
        self.folderPath = folderPath.count > 1 && folderPath.hasSuffix("/") ? String(folderPath.dropLast()) : folderPath
        self.rules = rules
        self.timing = timing
        self.replaying = replaying
    }

    var isEmpty: Bool { paths.isEmpty && fullRescan == nil && !rootChanged && eventID == nil }

    /// The relative paths waiting to be captured.
    var pendingPaths: [String] { Array(paths.values) }

    /// A whole-folder rescan is waiting.
    var needsFullRescan: Bool { fullRescan != nil }

    mutating func add(_ events: [FileEvent], at now: Instant) {
        for event in events { add(event, at: now) }
        if paths.count > Self.collapseThreshold { collapse() }
        if eventCount > Self.rescanThreshold { requestFullRescan("more than \(Self.rescanThreshold) events at once") }
    }

    /// Asks for a full rescan, for example after the folder's history could not be trusted.
    mutating func requestFullRescan(_ reason: String, at now: Instant? = nil) {
        if fullRescan == nil { fullRescan = reason }
        paths = [:]
        if let now { touch(now) }
    }

    private mutating func add(_ event: FileEvent, at now: Instant) {
        eventCount += 1
        if event.id != 0 { eventID = max(eventID ?? 0, event.id) }
        if replaying { replayed = true }
        let flags = event.flags
        if flags.contains(.historyDone) {
            replaying = false
            if eventID != nil { touch(now) }
            return
        }
        touch(now)
        if flags.contains(.userDropped) { return requestFullRescan("FSEvents dropped events (user space)") }
        if flags.contains(.kernelDropped) { return requestFullRescan("FSEvents dropped events (kernel)") }
        if flags.contains(.eventIDsWrapped) { return requestFullRescan("FSEvents event IDs wrapped") }
        if flags.contains(.rootChanged) {
            rootChanged = true
            return requestFullRescan("the folder itself changed")
        }
        guard let relative = relativePath(of: event.path) else {
            watcherLog.error("event outside the watched folder: \(event.path, privacy: .private)")
            return requestFullRescan("an event outside the folder")
        }
        if relative.isEmpty {
            // The folder itself has no entry; only an instruction to rescan it matters.
            if flags.contains(.mustScanSubDirs) { requestFullRescan("FSEvents asked for a rescan of the folder") }
            return
        }
        guard fullRescan == nil else { return }
        let isDirectory = flags.contains(.itemIsDir)
        // A path the rules cannot judge is kept: the capture applies the same rules and reports it.
        if (try? rules.isIgnored(relative, isDirectory: isDirectory)) == true { return }
        guard let key = try? PathKey.key(for: relative, caseSensitive: rules.caseSensitive) else {
            return requestFullRescan("an event path that is not valid")
        }
        paths[key] = relative
        if flags.contains(.itemRenamed), let inode = event.inode {
            if unpairedRenames.removeValue(forKey: inode) == nil { unpairedRenames[inode] = now }
        }
    }

    private mutating func touch(_ now: Instant) {
        if firstEvent == nil { firstEvent = now }
        lastEvent = now
    }

    /// The event's path relative to the folder ("" for the folder itself), or nil if it is outside.
    private func relativePath(of path: String) -> String? {
        if path == folderPath { return "" }
        let prefix = folderPath == "/" ? "/" : folderPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        var relative = String(path.dropFirst(prefix.count))
        while relative.hasSuffix("/") { relative.removeLast() }
        return relative
    }

    /// Replaces the paths with their top-level components, or asks for a full rescan if even those
    /// are too many.
    private mutating func collapse() {
        var collapsed: [String: String] = [:]
        for path in paths.values {
            let top = String(path.split(separator: "/", maxSplits: 1)[0])
            guard let key = try? PathKey.key(for: top, caseSensitive: rules.caseSensitive) else {
                return requestFullRescan("an event path that is not valid")
            }
            collapsed[key] = top
        }
        if collapsed.count > Self.collapseThreshold {
            requestFullRescan("more than \(Self.collapseThreshold) changed top-level items")
        } else {
            paths = collapsed
        }
    }

    /// When the batch should be recorded: after `quiet` without events and once no rename half has
    /// waited less than `renameHold`, but never later than `maximumDelay` after its first event.
    /// Nil when there is nothing to record.
    func deadline() -> Instant? {
        guard !isEmpty, let firstEvent, let lastEvent else { return nil }
        var due = lastEvent + timing.quiet
        if let oldestRename = unpairedRenames.values.min() { due = max(due, oldestRename + timing.renameHold) }
        return min(due, firstEvent + timing.maximumDelay)
    }

    /// Takes everything collected so far and starts an empty batch.
    mutating func take() -> WatchFlush {
        let flush = WatchFlush(paths: paths.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map(\.value),
                               fullRescan: fullRescan, rootChanged: rootChanged, eventID: eventID, replayed: replayed)
        self = WatchBatch(folderPath: folderPath, rules: rules, timing: timing, replaying: replaying)
        return flush
    }

    /// Puts back a flush that could not be recorded, so its changes are tried again with the next one.
    mutating func restore(_ flush: WatchFlush, at now: Instant) {
        if let reason = flush.fullRescan { requestFullRescan(reason) }
        rootChanged = rootChanged || flush.rootChanged
        if fullRescan == nil {
            for path in flush.paths {
                guard let key = try? PathKey.key(for: path, caseSensitive: rules.caseSensitive) else {
                    requestFullRescan("an event path that is not valid")
                    break
                }
                paths[key] = path
            }
        }
        if let id = flush.eventID { eventID = max(eventID ?? 0, id) }
        replayed = replayed || flush.replayed
        touch(now)
    }
}
