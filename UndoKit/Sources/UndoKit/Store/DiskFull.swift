import Darwin
import Foundation
import GRDB

/// Errors that mean the store's volume is full. A capture that fails with one is retried like any
/// failed capture, and raises a `capture_failed` alert (reason `disk_full`); nothing is recorded as
/// a degraded copy, since a full volume says nothing about the item being copied.
///
/// Measured on a full APFS volume: `clonefile` and `setxattr` fail with `ENOSPC` first, while
/// `mkdir`, creating a file, small writes and renames still succeed for a while; SQLite reports
/// `SQLITE_FULL`.
public enum DiskFull {
    public static func matches(_ error: any Error) -> Bool {
        switch error {
        case StoreFiles.Problem.system(_, _, let code): return isFull(code)
        case let error as DatabaseError: return error.resultCode == .SQLITE_FULL
        case let error as POSIXError: return isFull(error.code.rawValue)
        default:
            let error = error as NSError
            if error.domain == NSPOSIXErrorDomain { return isFull(Int32(clamping: error.code)) }
            return error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError
        }
    }

    static func isFull(_ code: Int32) -> Bool { code == ENOSPC || code == EDQUOT }
}

/// A folder was added to the watched folders, but its first copy failed: it is watched anyway, and
/// the copy is retried like any failed capture (`Watcher.watch`).
public struct BaselineFailed: Error, CustomStringConvertible {
    public let folder: Folder
    public let underlying: any Error

    public var description: String {
        if DiskFull.matches(underlying) {
            return "\(folder.path) is watched, but its first copy could not be made because the disk is full: free some space; AgentUndo tries again"
        }
        return "\(folder.path) is watched, but its first copy failed (\(underlying)); AgentUndo tries again"
    }
}
