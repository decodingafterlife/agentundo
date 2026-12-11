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
    public static let version = 1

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
    case watch(path: String)
    /// `keepHistory: false` (deleting the history now) needs confirmation in the app; refused
    /// otherwise. With `true`, the history expires with the normal retention, and watching the
    /// folder again before then reattaches it.
    case unwatch(folderID: Int64, keepHistory: Bool)
    case listFolders
    case timeline(folderID: Int64, since: Date?, until: Date?, limit: Int)
    case previewRestore(RestoreRequest)
    case confirmRestore(RestoreConfirm)
    /// Records the changes made so far in the watched folder holding `path`, then a checkpoint.
    case checkpoint(path: String, label: String?, sessionID: String?, agent: String?)
    case ignoreRules(folderID: Int64)
    case setIgnoreRules(folderID: Int64, text: String)
    case doctor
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
    case folder(FolderInfo, reattached: Bool)
    case unwatched(at: Date)
    case folders([FolderInfo])
    case timeline([SnapshotInfo])
    case restorePreview(RestorePreviewInfo)
    case restoreResult(RestoreResultInfo)
    case checkpoint(SnapshotInfo)
    case ignoreRules(String)
    case doctor([DoctorCheck])
}

public enum AgentError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    /// The peers were built from different versions of these messages.
    case protocolMismatch(agent: Int, client: Int, agentVersion: String)
    /// The agent is starting, recovering, stopping or degraded (`state` says which, and why).
    case notReady(state: String)
    /// The request cannot be done as asked (a refused watch, a restore problem); `reason` says why.
    case refused(String)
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

    public init(state: String, detail: String?, agentVersion: String, folders: [FolderInfo], activeAlerts: Int,
                freeBytes: Int64?, lastSnapshotAt: Date?) {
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

    public init(id: Int64, folderID: Int64?, createdAt: Date, trigger: String, label: String?, sessionID: String?,
                missedCheckpoints: [MissedCheckpointInfo] = []) {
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

public struct RestoreRequest: Codable, Sendable, Equatable {
    public var folderID: Int64
    /// Folder-relative paths, each with everything below it; nil for the whole folder.
    public var paths: [String]?
    /// Restore to this time, or to `snapshotID` (exactly one of the two).
    public var at: Date?
    public var snapshotID: Int64?
    /// `cli_terminal`, `cli`, `app` (or `mcp`, reserved).
    public var initiator: String

    public init(folderID: Int64, paths: [String]?, at: Date?, snapshotID: Int64?, initiator: String) {
        self.folderID = folderID
        self.paths = paths
        self.at = at
        self.snapshotID = snapshotID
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

    public init(planHash: String, folderPath: String, targetTime: Date, actions: [RestoreActionInfo],
                cannot: [String], unchanged: Int, ignored: Int, deletions: Int, locked: Int, gapNotice: String?,
                notes: [String]) {
        self.planHash = planHash
        self.folderPath = folderPath
        self.targetTime = targetTime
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

    public init(name: String, ok: Bool, detail: String) {
        self.name = name
        self.ok = ok
        self.detail = detail
    }
}
