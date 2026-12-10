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

/// What a subscription delivers: events, or a marker saying every event that happened before
/// `flush()` was called has been delivered.
public enum FileEventDelivery: Sendable, Equatable {
    case events([FileEvent])
    case flushed(UInt64)
}

/// Events for one folder. Stops when cancelled or deinitialised.
public final class FileEventSubscription: Sendable {
    public let deliveries: AsyncStream<FileEventDelivery>
    private let flushHandler: @Sendable (UInt64) -> Bool
    private let cancelHandler: @Sendable () -> Void

    /// `flush` delivers what already happened, then `.flushed(token)`; it returns false if the
    /// subscription has ended and nothing will be delivered.
    public init(deliveries: AsyncStream<FileEventDelivery>, flush: @escaping @Sendable (UInt64) -> Bool,
                cancel: @escaping @Sendable () -> Void) {
        self.deliveries = deliveries
        flushHandler = flush
        cancelHandler = cancel
    }

    deinit { cancelHandler() }

    /// Delivers every event that has already happened, then `.flushed(token)`. Returns false if the
    /// subscription has ended (nothing is delivered then). Blocks while FSEvents delivers: call it
    /// on a dedicated queue, never on Swift concurrency's threads.
    public func flushBlocking(token: UInt64) -> Bool { flushHandler(token) }

    public func cancel() { cancelHandler() }
}

/// Where file events come from: FSEvents in the agent, a source driven by the test in tests.
public protocol FileEventSource: Sendable {
    /// Events for `path` and everything below it, starting after event `since`.
    func subscribe(to path: String, since: UInt64) throws -> FileEventSubscription
    /// The newest event ID so far.
    func currentEventID() -> UInt64
    /// The FSEvents UUID of the volume holding `path`, or nil if FSEvents keeps no history for it
    /// (then events from before a subscription are never replayed).
    func deviceUUID(of path: String) -> String?
}

/// FSEvents, with file-level events, extended data (inodes) and `WatchRoot`, delivered on a private
/// serial queue.
public struct FSEventsSource: FileEventSource {
    public struct StartFailed: Error, CustomStringConvertible {
        public var path: String
        public var description: String { "FSEvents could not watch \(path)" }
    }

    /// Seconds FSEvents waits to coalesce events before delivering them.
    public var latency: Double

    public init(latency: Double = 0.05) {
        self.latency = latency
    }

    public func subscribe(to path: String, since: UInt64) throws -> FileEventSubscription {
        let stream = FSEventsStream(path: path)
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
    private let queue = DispatchQueue(label: "io.github.decodingafterlife.undokit.fsevents")
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var continuation: AsyncStream<FileEventDelivery>.Continuation?

    init(path: String) {
        self.path = path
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
        guard let created = FSEventStreamCreate(nil, fsEventsCallback, &context, [path] as CFArray,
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

    /// Called on `queue`.
    func deliver(_ events: [FileEvent]) {
        lock.lock()
        let continuation = continuation
        lock.unlock()
        continuation?.yield(.events(events))
    }

    func flushBlocking(token: UInt64) -> Bool {
        lock.lock()
        let stream = stream
        let continuation = continuation
        lock.unlock()
        guard let stream, let continuation else { return false }
        FSEventStreamFlushSync(stream)
        if case .enqueued = continuation.yield(.flushed(token)) { return true }
        return false
    }

    func stop() {
        lock.lock()
        let stream = stream
        self.stream = nil
        continuation = nil
        lock.unlock()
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
