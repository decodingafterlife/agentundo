import CoreServices
import Darwin
import Foundation
import os

let watcherLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "watcher")

/// FSEvents flags (`kFSEventStreamEventFlag...`) of one event. Several may be set at once: FSEvents
/// coalesces what happened to a path, so flags say which kinds of change happened, not their order
/// or outcome. Only the disk says what is there now.
public struct FileEventFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    private init(_ flag: Int) { rawValue = UInt32(flag) }

    public static let mustScanSubDirs = FileEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
    public static let userDropped = FileEventFlags(kFSEventStreamEventFlagUserDropped)
    public static let kernelDropped = FileEventFlags(kFSEventStreamEventFlagKernelDropped)
    public static let eventIDsWrapped = FileEventFlags(kFSEventStreamEventFlagEventIdsWrapped)
    public static let historyDone = FileEventFlags(kFSEventStreamEventFlagHistoryDone)
    public static let rootChanged = FileEventFlags(kFSEventStreamEventFlagRootChanged)
    public static let mount = FileEventFlags(kFSEventStreamEventFlagMount)
    public static let unmount = FileEventFlags(kFSEventStreamEventFlagUnmount)
    public static let itemCreated = FileEventFlags(kFSEventStreamEventFlagItemCreated)
    public static let itemRemoved = FileEventFlags(kFSEventStreamEventFlagItemRemoved)
    public static let itemInodeMetaMod = FileEventFlags(kFSEventStreamEventFlagItemInodeMetaMod)
    public static let itemRenamed = FileEventFlags(kFSEventStreamEventFlagItemRenamed)
    public static let itemModified = FileEventFlags(kFSEventStreamEventFlagItemModified)
    public static let itemXattrMod = FileEventFlags(kFSEventStreamEventFlagItemXattrMod)
    public static let itemIsFile = FileEventFlags(kFSEventStreamEventFlagItemIsFile)
    public static let itemIsDir = FileEventFlags(kFSEventStreamEventFlagItemIsDir)
    public static let itemIsSymlink = FileEventFlags(kFSEventStreamEventFlagItemIsSymlink)
}

/// One FSEvents event: an absolute path (as FSEvents reports it), its flags, its event ID and, with
/// extended data, the item's inode.
public struct FileEvent: Sendable, Equatable {
    public var path: String
    public var flags: FileEventFlags
    public var id: UInt64
    public var inode: UInt64?

    public init(path: String, flags: FileEventFlags, id: UInt64, inode: UInt64? = nil) {
        self.path = path
        self.flags = flags
        self.id = id
        self.inode = inode
    }
}

/// What a subscription delivers: events, or word that every event that happened before
/// `flushBlocking(token:)` was called has been delivered.
public enum FileEventDelivery: Sendable, Equatable {
    case events([FileEvent])
    /// A flush's marker arrived: every event before it has been delivered. `eventID` is the marker's
    /// own event ID, above every event delivered before it.
    case flushed(token: UInt64, eventID: UInt64)
}

/// Events for one folder. Stops when cancelled or deinitialised.
public final class FileEventSubscription: Sendable {
    public let deliveries: AsyncStream<FileEventDelivery>
    private let flushHandler: @Sendable (UInt64) -> FileTime?
    private let cancelHandler: @Sendable () -> Void

    /// `flush` arranges for `.flushed` to follow every event that already happened and returns the
    /// marker file's change time; it returns nil if that cannot be arranged (the subscription has
    /// ended, or its marker could not be written): then `.flushed` never comes.
    public init(deliveries: AsyncStream<FileEventDelivery>, flush: @escaping @Sendable (UInt64) -> FileTime?,
                cancel: @escaping @Sendable () -> Void) {
        self.deliveries = deliveries
        flushHandler = flush
        cancelHandler = cancel
    }

    deinit { cancelHandler() }

    /// Arranges for `.flushed` to be delivered after every event that has already happened, and
    /// returns the change time of the marker file it created: the file system's own clock, the one
    /// the change times of watched items use (the marker is on their volume). Returns nil if it
    /// cannot (the subscription has ended, or the marker could not be written): `.flushed` never
    /// comes then. Does file system work: call it on a dedicated queue, never on Swift
    /// concurrency's threads.
    public func flushBlocking(token: UInt64) -> FileTime? { flushHandler(token) }

    public func cancel() { cancelHandler() }
}

/// Where file events come from: FSEvents in the agent, a source driven by the test in tests.
public protocol FileEventSource: Sendable {
    /// Events for `path` and everything below it, starting after event `since`. `markers` is an
    /// existing directory of the engine's own, on the same volume, given to this subscription alone:
    /// a flush creates a file there and waits for its event, and no event under it is delivered.
    func subscribe(to path: String, since: UInt64, markers: String) throws -> FileEventSubscription
    /// The newest event ID so far.
    func currentEventID() -> UInt64
    /// The FSEvents UUID of the volume holding `path`, or nil if FSEvents keeps no history for it
    /// (then events from before a subscription are never replayed).
    func deviceUUID(of path: String) -> String?
}

/// FSEvents, with file-level events, extended data (inodes) and `WatchRoot`, delivered on a private
/// serial queue.
///
/// Flushing: `FSEventStreamFlushSync` delivers only what fseventsd already holds, and a change made
/// just before it reaches fseventsd later (measured: 200 of 200 writes made just before a flush
/// were missing from it, arriving about 50 ms later; reading `FSEventsGetCurrentEventId` first made
/// no difference). So each stream also watches its own marker directory: a flush creates a file
/// there with a unique name and is complete when that file's event arrives. Events of one volume
/// arrive in order, so every change made before the flush has arrived by then (200 of 200).
public struct FSEventsSource: FileEventSource {
    public struct StartFailed: Error, CustomStringConvertible {
        public var path: String
        public var description: String { "FSEvents could not watch \(path)" }
    }

    /// Seconds FSEvents waits to coalesce events before delivering them.
    public var latency: Double

    /// 0.02 s: a flush waits for its marker for about one latency (measured at 0.02 s: 15 ms median,
    /// 33 ms at most; at 0.05 s: 32 ms median, 64 ms at most, 78 ms with every core busy).
    public init(latency: Double = 0.02) {
        self.latency = latency
    }

    public func subscribe(to path: String, since: UInt64, markers: String) throws -> FileEventSubscription {
        let stream = FSEventsStream(path: path, markers: markers)
        let (deliveries, continuation) = AsyncStream.makeStream(of: FileEventDelivery.self)
        guard stream.start(since: since, latency: latency, continuation: continuation) else {
            continuation.finish()
            throw StartFailed(path: path)
        }
        continuation.onTermination = { _ in stream.stop() }
        return FileEventSubscription(deliveries: deliveries,
                                     flush: { stream.flushBlocking(token: $0) },
                                     cancel: { stream.stop(); continuation.finish() })
    }

    public func currentEventID() -> UInt64 {
        FSEventsGetCurrentEventId()
    }

    public func deviceUUID(of path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

/// One FSEvents stream.
// @unchecked Sendable: `stream` and `continuation` are only touched with `lock` held, and FSEvents
// calls back on `queue` only, before `FSEventStreamInvalidate` returns.
private final class FSEventsStream: @unchecked Sendable {
    let path: String
    /// The stream's marker directory (see `FSEventsSource`).
    let markers: String
    private let queue = DispatchQueue(label: "io.github.decodingafterlife.undokit.fsevents")
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var continuation: AsyncStream<FileEventDelivery>.Continuation?
    /// Flushes waiting for their marker: file name -> token.
    private var pending: [String: UInt64] = [:]

    init(path: String, markers: String) {
        self.path = path
        self.markers = markers
    }

    func start(since: UInt64, latency: Double, continuation: AsyncStream<FileEventDelivery>.Continuation) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.continuation = continuation
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData
            | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(nil, fsEventsCallback, &context, [path, markers] as CFArray,
                                                FSEventStreamEventId(since), latency, flags) else { return false }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return false
        }
        stream = created
        return true
    }

    /// Called on `queue`. Events under the marker directory are taken out here, whatever their
    /// flags, before anything looks at them as changes (the folder's batch would take a path outside
    /// the folder for lost events and rescan). A marker's own event completes its flush: the events
    /// before it are delivered first. Lost events reported on a marker path concern the whole
    /// stream, so they are passed on as reported on the folder.
    func deliver(_ events: [FileEvent]) {
        lock.lock()
        let continuation = continuation
        lock.unlock()
        guard let continuation else { return }
        var changes: [FileEvent] = []
        for event in events {
            guard let name = Self.marker(event.path, in: markers) else {
                changes.append(event)
                continue
            }
            let lost = event.flags.intersection([.userDropped, .kernelDropped, .eventIDsWrapped])
            if !lost.isEmpty { changes.append(FileEvent(path: path, flags: lost, id: event.id)) }
            lock.lock()
            let token = pending.removeValue(forKey: name)
            lock.unlock()
            guard let token else { continue }  // the removal of a marker, the directory itself, a late one
            if !changes.isEmpty { continuation.yield(.events(changes)) }
            changes = []
            continuation.yield(.flushed(token: token, eventID: event.id))
            if unlink(markers + "/" + name) != 0 {
                watcherLog.error("a flush marker could not be removed: errno \(errno, privacy: .public)")
            }
        }
        if !changes.isEmpty { continuation.yield(.events(changes)) }
    }

    /// The marker file name an event path names ("" for the directory itself), or nil if the path
    /// is not under the marker directory.
    static func marker(_ path: String, in markers: String) -> String? {
        if path == markers { return "" }
        guard path.hasPrefix(markers), path.utf8.dropFirst(markers.utf8.count).first == UInt8(ascii: "/") else { return nil }
        return String(path.dropFirst(markers.count + 1))
    }

    /// Creates a marker and returns its change time; `.flushed` is delivered when its event arrives.
    func flushBlocking(token: UInt64) -> FileTime? {
        lock.lock()
        let running = stream != nil && continuation != nil
        let name = "flush-\(UUID().uuidString)"
        if running { pending[name] = token }  // before the file exists, so its event finds it
        lock.unlock()
        guard running else { return nil }
        let descriptor = open(markers + "/" + name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            watcherLog.error("a flush marker could not be created: errno \(errno, privacy: .public)")
            lock.lock()
            pending[name] = nil
            lock.unlock()
            return nil
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            // The marker exists and its event will come; only its time is unknown. Time zero: every
            // change a pending checkpoint's captures find counts as later than it (held back).
            watcherLog.error("a flush marker could not be read: errno \(errno, privacy: .public)")
            return FileTime(seconds: 0, nanoseconds: 0)
        }
        return FileTime(info.st_ctimespec)
    }

    func stop() {
        lock.lock()
        let stream = stream
        self.stream = nil
        continuation = nil
        let leftover = Array(pending.keys)
        pending = [:]
        lock.unlock()
        for name in leftover { unlink(markers + "/" + name) }  // flushes that never completed
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)  // no callback runs after this returns
        FSEventStreamRelease(stream)
    }
}

private let fsEventsCallback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
    guard let info else { return }
    let stream = Unmanaged<FSEventsStream>.fromOpaque(info).takeUnretainedValue()
    let items = unsafeBitCast(paths, to: NSArray.self)
    var events: [FileEvent] = []
    events.reserveCapacity(count)
    for index in 0..<count {
        guard let item = items[index] as? NSDictionary,
              let path = item[kFSEventStreamEventExtendedDataPathKey as String] as? String else { continue }
        let inode = (item[kFSEventStreamEventExtendedFileIDKey as String] as? NSNumber)?.uint64Value
        events.append(FileEvent(path: path, flags: FileEventFlags(rawValue: flags[index]), id: ids[index], inode: inode))
    }
    stream.deliver(events)
}
