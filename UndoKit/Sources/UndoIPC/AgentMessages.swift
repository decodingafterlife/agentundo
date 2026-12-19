import Foundation

/// The version of the messages below. The app, the CLI and the agent ship together in one bundle,
/// but an agent left running from an older install, or a CLI copied elsewhere, can meet a newer
/// peer: every request carries this number and the agent answers a different one with
/// `AgentError.protocolMismatch` without running anything. Bump it whenever a message changes.
///
/// Reserved for the MCP server (not built yet): the app will export a callback object on its own
/// connection (`AppCallbackXPC.requestApproval`, taking a restore preview and returning approve or
/// deny with the plan hash), registered with a `registerAppCallback` call, so the agent can ask the
/// user before running a restore an MCP client requested (initiator `mcp`). Adding them bumps this.
public enum AgentProtocol {
    public static let version = 4

    static func encoder() -> PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data { try encoder().encode(value) }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PropertyListDecoder().decode(type, from: data)
    }

    /// The version a request was made with, read before the rest (which may not decode).
    public static func requestVersion(_ data: Data) -> Int? {
        struct Header: Decodable { var protocolVersion: Int }
        return try? decode(Header.self, from: data).protocolVersion
    }
}

public struct AgentRequest: Codable, Sendable {
    public var protocolVersion: Int
    public var call: AgentCall

    public init(_ call: AgentCall, protocolVersion: Int = AgentProtocol.version) {
        self.protocolVersion = protocolVersion
        self.call = call
    }
}

/// Everything the app and the CLI can ask the agent.
public enum AgentCall: Codable, Sendable, Equatable {
    /// The agent's version and state; also checks the protocol version.
    case hello
    case status
    case alerts
    case dismissAlert(id: Int64)
    /// Watches the folder at `path` (absolute; the agent does not resolve symlinks for it). With a
    /// `requestID`, `progress(requestID:)` reports how the check and the baseline are going.
    case watch(path: String, requestID: String?)
    /// Where the `watch` with this request ID has got to; nil once it has finished (or if unknown).
    case progress(requestID: String)
    /// `path` is the watched folder itself. `keepHistory: false` (deleting the history now) needs
    /// confirmation in the app; refused otherwise. With `true`, the history expires with the normal
    /// retention, and watching the folder again before then reattaches it.
    case unwatch(path: String, keepHistory: Bool)
    case listFolders
    /// For a watched folder's own path: its snapshots and gaps, newest first (`.timeline`). For a
    /// path inside one: that path's versions (`.pathHistory`); `since` and `until` do not apply.
    case timeline(path: String, since: Date?, until: Date?, limit: Int)
    /// The recorded versions of one path inside a watched folder, newest first.
    case pathHistory(path: String, limit: Int)
    case previewRestore(RestoreRequest)
    case confirmRestore(RestoreConfirm)
    /// Records the changes made so far in the watched folder holding `path`, then a checkpoint.
    case checkpoint(path: String, label: String?, sessionID: String?, agent: String?)
    /// A Claude Code hook event: the agent picks the watched folders (the one holding the edited
    /// file, else the one holding `cwd`, else every watched folder inside `cwd`) and records a
    /// checkpoint in each within the hook's deadline. Answers `.hook` with them (empty: none applies).
    case hook(HookRequest)
    case ignoreRules(folderID: Int64)
    case setIgnoreRules(folderID: Int64, text: String)
    case doctor
    /// Agent sessions (Claude Code), the newest hook event first, each with what it did (`.sessions`).
    case sessions(limit: Int)
}

public struct AgentReply: Codable, Sendable {
    public var protocolVersion: Int
    /// Exactly one of the two is set.
    public var response: AgentResponse?
    public var error: AgentError?

    public init(_ result: Result<AgentResponse, AgentError>) {
        protocolVersion = AgentProtocol.version
        switch result {
        case .success(let response): self.response = response
        case .failure(let error): self.error = error
        }
    }

    public var result: Result<AgentResponse, AgentError> {
        if let response { return .success(response) }
        return .failure(error ?? .failed("the agent sent an empty reply"))
    }
}

public enum AgentResponse: Codable, Sendable, Equatable {
    case hello(AgentHello)
    case status(AgentStatusInfo)
    case alerts([AlertInfo])
    case done
    case watched(WatchResultInfo)
    case unwatched(at: Date)
    case folders([FolderInfo])
    case timeline(TimelineInfo)
    case pathHistory(PathHistoryInfo)
    case progress(ProgressInfo?)
    case restorePreview(RestorePreviewInfo)
    case restoreResult(RestoreResultInfo)
    case checkpoint(SnapshotInfo)
    case hook([SnapshotInfo])
    case ignoreRules(String)
    case doctor([DoctorCheck])
    case sessions([SessionInfo])
}

/// Why a checkpoint shows a path at an older version (`SnapshotInfo.approximateReasons`).
public enum ApproximateReason: String, Codable, Sendable, Comparable, CaseIterable {
    /// A flush marker did not come in time (the checkpoint's own, or the one that tells whether a
    /// deletion was before it): the change may well be older than the checkpoint.
    case markerTimeout = "marker_timeout"
    /// Events were lost after the marker: a deletion cannot be placed before or after it.
    case eventsLost = "events_lost"
    /// The path has an event after the marker.
    case laterEvent = "later_event"
    /// The item's change time is not earlier than the marker's.
    case changedAfterMarker = "changed_after_marker"
    /// The marker came but its changes were not recorded by the checkpoint's deadline.
    case notRecordedInTime = "not_recorded_in_time"
    /// The folder was not streaming events (paused, missing, unreadable) or stayed busy with
    /// another operation past the deadline.
    case notStreaming = "not_streaming"

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// An agent session, from its hook events and the history.
public struct SessionInfo: Codable, Sendable, Equatable {
    public var sessionID: String
    public var agent: String
    public var firstEventAt: Date
    public var lastEventAt: Date
    public var cwd: String?
    /// Hook events the agent learned of: answered, or later from the missed-checkpoint spool.
    public var hookEvents: Int
    public var missedEvents: Int
    /// The newest session start's source (startup, resume, clear, compact, fork).
    public var startSource: String?
    /// The newest end of a turn.
    public var stoppedAt: Date?
    /// Recorded checkpoints and missed ones placed later.
    public var checkpoints: Int
    /// The watched folders its checkpoints are in.
    public var folderIDs: [Int64]
    /// Paths recorded as changed in those folders between its first and last hook event (by
    /// anything: the history cannot tell who made a change).
    public var changedPaths: Int

    public init(sessionID: String, agent: String, firstEventAt: Date, lastEventAt: Date, cwd: String?, hookEvents: Int,
                missedEvents: Int, startSource: String?, stoppedAt: Date?, checkpoints: Int, folderIDs: [Int64],
                changedPaths: Int) {
        self.sessionID = sessionID
        self.agent = agent
        self.firstEventAt = firstEventAt
        self.lastEventAt = lastEventAt
        self.cwd = cwd
        self.hookEvents = hookEvents
        self.missedEvents = missedEvents
        self.startSource = startSource
        self.stoppedAt = stoppedAt
        self.checkpoints = checkpoints
        self.folderIDs = folderIDs
        self.changedPaths = changedPaths
    }
}

public enum AgentError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    /// The peers were built from different versions of these messages.
    case protocolMismatch(agent: Int, client: Int, agentVersion: String)
    /// The agent is starting, recovering, stopping or degraded (`state` says which, and why).
    case notReady(state: String)
    /// The request cannot be done as asked (a refused watch, a restore problem); `reason` says why.
    case refused(String)
    /// macOS's privacy settings do not let the agent read the folder (`path`); `message` says where
    /// to allow it.
    case privacyDenied(path: String, message: String)
    /// The folder changed since the restore preview: preview it again.
    case planChanged
    case notFound(String)
    case failed(String)

    public var description: String {
        switch self {
        case .protocolMismatch(let agent, let client, let version):
            "the background agent (AgentUndo \(version), protocol \(agent)) does not match this program (protocol \(client)): reinstall AgentUndo, or quit and reopen it to restart the agent"
        case .notReady(let state): "the background agent is not ready: \(state)"
        case .refused(let reason): reason
        case .privacyDenied(_, let message): message
        case .planChanged: "the folder changed since the preview; review the restore again"
        case .notFound(let what): "not found: \(what)"
        case .failed(let reason): reason
        }
    }
}

public struct AgentHello: Codable, Sendable, Equatable {
    public var agentVersion: String
    public var protocolVersion: Int
    public var state: String

    public init(agentVersion: String, protocolVersion: Int, state: String) {
        self.agentVersion = agentVersion
        self.protocolVersion = protocolVersion
        self.state = state
    }
}

public struct AgentStatusInfo: Codable, Sendable, Equatable {
    /// `starting`, `running`, `recovering`, `stopping` or `degraded`.
    public var state: String
    /// Why the agent is degraded (a newer or foreign database, an error it keeps retrying).
    public var detail: String?
    public var agentVersion: String
    public var folders: [FolderInfo]
    public var activeAlerts: Int
    public var freeBytes: Int64?
    public var lastSnapshotAt: Date?
    /// The Claude Code hook's circuit breaker, unless it is closed with no timeouts.
    public var hookBreaker: HookBreaker.State?

    public init(state: String, detail: String?, agentVersion: String, folders: [FolderInfo], activeAlerts: Int,
                freeBytes: Int64?, lastSnapshotAt: Date?, hookBreaker: HookBreaker.State? = nil) {
        self.hookBreaker = hookBreaker
        self.state = state
        self.detail = detail
        self.agentVersion = agentVersion
        self.folders = folders
        self.activeAlerts = activeAlerts
        self.freeBytes = freeBytes
        self.lastSnapshotAt = lastSnapshotAt
    }
}

public struct FolderInfo: Codable, Sendable, Equatable {
    public var id: Int64
    public var path: String
    /// `watching`, `paused`, `missing`, `replaced`, `access_denied`, `failing` or `starting`.
    public var state: String
    public var detail: String?
    public var addedAt: Date

    public init(id: Int64, path: String, state: String, detail: String?, addedAt: Date) {
        self.id = id
        self.path = path
        self.state = state
        self.detail = detail
        self.addedAt = addedAt
    }
}

public struct AlertInfo: Codable, Sendable, Equatable {
    public var id: Int64
    public var kind: String
    public var createdAt: Date
    /// JSON object with the alert's details.
    public var detail: String?

    public init(id: Int64, kind: String, createdAt: Date, detail: String?) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        self.detail = detail
    }
}

public struct SnapshotInfo: Codable, Sendable, Equatable {
    public var id: Int64
    public var folderID: Int64?
    public var createdAt: Date
    public var trigger: String
    public var label: String?
    public var sessionID: String?
    /// Checkpoints the hook could not deliver, recorded later as labels on this snapshot.
    public var missedCheckpoints: [MissedCheckpointInfo]
    /// A checkpoint recorded without waiting for every change made just before it: those may be
    /// in the next snapshot instead.
    public var approximate: Bool
    /// An approximate checkpoint's paths (each with everything below it) shown at their newest
    /// version recorded before it, not at its marker: they changed after the marker before they
    /// could be copied, or were not recorded in time. Nil when there are none.
    public var approximatePaths: [String]?
    /// Why each approximate path is approximate (kept in the history; none for checkpoints recorded
    /// before reasons were kept).
    public var approximateReasons: [String: [ApproximateReason]]?
    /// Why the checkpoint is approximate when it lists no paths (changes whose events had not come
    /// may be missing anywhere in the folder).
    public var approximateReason: ApproximateReason?

    public init(id: Int64, folderID: Int64?, createdAt: Date, trigger: String, label: String?, sessionID: String?,
                missedCheckpoints: [MissedCheckpointInfo] = [], approximate: Bool = false,
                approximatePaths: [String]? = nil, approximateReasons: [String: [ApproximateReason]]? = nil) {
        self.approximateReasons = approximateReasons
        self.approximate = approximate
        self.approximatePaths = approximatePaths
        self.id = id
        self.folderID = folderID
        self.createdAt = createdAt
        self.trigger = trigger
        self.label = label
        self.sessionID = sessionID
        self.missedCheckpoints = missedCheckpoints
    }
}

/// A missed checkpoint: its snapshot is the newest at or before `requestedAt`, so it is approximate.
public struct MissedCheckpointInfo: Codable, Sendable, Equatable {
    public var label: String
    public var sessionID: String?
    public var requestedAt: Date
    public var approximate: Bool
    /// Set when `requestedAt` was inside a gap: what restoring to it brings back.
    public var gapNotice: String?

    public init(label: String, sessionID: String?, requestedAt: Date, approximate: Bool, gapNotice: String?) {
        self.label = label
        self.sessionID = sessionID
        self.requestedAt = requestedAt
        self.approximate = approximate
        self.gapNotice = gapNotice
    }
}

/// What a restore goes back to.
public enum RestoreTarget: Codable, Sendable, Equatable {
    /// The state at this time (the newest snapshot at or before it).
    case time(Date)
    /// Any snapshot of the folder (ids from the timeline).
    case snapshot(Int64)
    /// A checkpoint: refused if that snapshot is not one.
    case checkpoint(Int64)
    /// The "before restore" snapshot a restore saved: undoes that restore. Refused if that snapshot
    /// is not one.
    case beforeRestore(Int64)
}

public struct RestoreRequest: Codable, Sendable, Equatable {
    /// Absolute paths, all in one watched folder, each restored with everything below it; the
    /// folder's own path restores the whole folder. The agent finds the folder (compared as its
    /// volume compares names, then by device and inode along the path).
    public var paths: [String]
    public var target: RestoreTarget
    /// `cli_terminal`, `cli`, `app` (or `mcp`, reserved).
    public var initiator: String

    public init(paths: [String], target: RestoreTarget, initiator: String) {
        self.paths = paths
        self.target = target
        self.initiator = initiator
    }
}

public struct RestoreConfirm: Codable, Sendable, Equatable {
    public var planHash: String
    public var allowDeletes: Bool
    public var unlockLocked: Bool
    public var initiator: String

    public init(planHash: String, allowDeletes: Bool, unlockLocked: Bool, initiator: String) {
        self.planHash = planHash
        self.allowDeletes = allowDeletes
        self.unlockLocked = unlockLocked
        self.initiator = initiator
    }
}

public struct RestoreActionInfo: Codable, Sendable, Equatable {
    /// `create`, `replace`, `delete` or `metadata`.
    public var kind: String
    public var path: String
    public var details: [String]
    public var locked: Bool

    public init(kind: String, path: String, details: [String], locked: Bool) {
        self.kind = kind
        self.path = path
        self.details = details
        self.locked = locked
    }
}

public struct RestorePreviewInfo: Codable, Sendable, Equatable {
    public var planHash: String
    public var folderPath: String
    public var targetTime: Date
    /// The snapshot whose state is restored (for a time: the newest at or before it).
    public var snapshotID: Int64
    public var snapshotTime: Date
    public var actions: [RestoreActionInfo]
    /// Paths that cannot be restored, with the reason.
    public var cannot: [String]
    public var unchanged: Int
    public var ignored: Int
    public var deletions: Int
    public var locked: Int
    /// The warning for a time when changes were not recorded as they happened.
    public var gapNotice: String?
    public var notes: [String]

    public init(planHash: String, folderPath: String, targetTime: Date, snapshotID: Int64, snapshotTime: Date,
                actions: [RestoreActionInfo],
                cannot: [String], unchanged: Int, ignored: Int, deletions: Int, locked: Int, gapNotice: String?,
                notes: [String]) {
        self.planHash = planHash
        self.folderPath = folderPath
        self.targetTime = targetTime
        self.snapshotID = snapshotID
        self.snapshotTime = snapshotTime
        self.actions = actions
        self.cannot = cannot
        self.unchanged = unchanged
        self.ignored = ignored
        self.deletions = deletions
        self.locked = locked
        self.gapNotice = gapNotice
        self.notes = notes
    }
}

public struct RestoreResultInfo: Codable, Sendable, Equatable {
    public var targetTime: Date
    /// Restoring to this snapshot undoes the restore.
    public var beforeSnapshotID: Int64
    public var restored: [String]
    /// Paths not restored, with the reason.
    public var notRestored: [String]
    public var gapNotice: String?
    public var notes: [String]

    public var isComplete: Bool { notRestored.isEmpty }

    public init(targetTime: Date, beforeSnapshotID: Int64, restored: [String], notRestored: [String],
                gapNotice: String?, notes: [String]) {
        self.targetTime = targetTime
        self.beforeSnapshotID = beforeSnapshotID
        self.restored = restored
        self.notRestored = notRestored
        self.gapNotice = gapNotice
        self.notes = notes
    }
}

public struct DoctorCheck: Codable, Sendable, Equatable {
    public var name: String
    public var ok: Bool
    public var detail: String
    /// Worth a look, but not a failure: shown as a warning, `ok` stays true and `doctor` still
    /// succeeds. Absent in older agents' answers (false).
    public var warning: Bool

    public init(name: String, ok: Bool, detail: String, warning: Bool = false) {
        self.name = name
        self.ok = ok
        self.detail = detail
        self.warning = warning
    }

    private enum CodingKeys: String, CodingKey { case name, ok, detail, warning }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        ok = try container.decode(Bool.self, forKey: .ok)
        detail = try container.decode(String.self, forKey: .detail)
        warning = try container.decodeIfPresent(Bool.self, forKey: .warning) ?? false
    }
}

/// A folder's timeline: snapshots and the gaps in the same range, each newest first.
public struct TimelineInfo: Codable, Sendable, Equatable {
    public var folderPath: String
    public var snapshots: [SnapshotInfo]
    public var gaps: [GapInfo]

    public init(folderPath: String, snapshots: [SnapshotInfo], gaps: [GapInfo]) {
        self.folderPath = folderPath
        self.snapshots = snapshots
        self.gaps = gaps
    }
}

/// A time when changes were not recorded as they happened.
public struct GapInfo: Codable, Sendable, Equatable {
    /// `stopped`, `crashed`, `recovered` or `unwatched`.
    public var kind: String
    public var startedAt: Date
    public var endedAt: Date

    public init(kind: String, startedAt: Date, endedAt: Date) {
        self.kind = kind
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

/// The recorded versions of one path.
public struct PathHistoryInfo: Codable, Sendable, Equatable {
    public var folderPath: String
    /// As recorded (the newest spelling), relative to the folder.
    public var relativePath: String
    public var versions: [PathVersionInfo]

    public init(folderPath: String, relativePath: String, versions: [PathVersionInfo]) {
        self.folderPath = folderPath
        self.relativePath = relativePath
        self.versions = versions
    }
}

public struct PathVersionInfo: Codable, Sendable, Equatable {
    public var snapshotID: Int64
    public var time: Date
    /// `file`, `dir`, `symlink` or `deleted`.
    public var kind: String
    public var size: Int64?
    /// Why this version has no usable copy (`dataless`, `unreadable`, `missing_copy`), if so.
    public var issue: String?

    public init(snapshotID: Int64, time: Date, kind: String, size: Int64?, issue: String?) {
        self.snapshotID = snapshotID
        self.time = time
        self.kind = kind
        self.size = size
        self.issue = issue
    }
}

/// How a `watch` is going.
public struct ProgressInfo: Codable, Sendable, Equatable {
    /// `checking`, `waiting_for_permission`, `copying` or `recording`.
    public var phase: String
    public var files: Int
    public var bytes: Int64
    public var startedAt: Date

    public init(phase: String, files: Int, bytes: Int64, startedAt: Date) {
        self.phase = phase
        self.files = files
        self.bytes = bytes
        self.startedAt = startedAt
    }
}

/// What a `watch` did.
public struct WatchResultInfo: Codable, Sendable, Equatable {
    public var folder: FolderInfo
    /// The folder was watched before and its history was still kept: it continues.
    public var reattached: Bool
    /// Files copied by the baseline (or, when reattached, by the comparison with the history).
    public var files: Int
    public var bytes: Int64
    public var seconds: Double

    public init(folder: FolderInfo, reattached: Bool, files: Int, bytes: Int64, seconds: Double) {
        self.folder = folder
        self.reattached = reattached
        self.files = files
        self.bytes = bytes
        self.seconds = seconds
    }
}
