import Foundation
import UndoIPC

/// `--json` output: one object per run, `{"schema":1,"ok":true,"result":…}` or
/// `{"schema":1,"ok":false,"error":{"code","message"},"exitCode":N}`. Dates are ISO 8601 in UTC.
enum JSONOutput {
    static let schema = 1

    private struct Success<T: Encodable>: Encodable {
        var schema = JSONOutput.schema
        var ok: Bool
        var result: T
        var exitCode: Int32?
    }

    private struct Failure: Encodable {
        struct Problem: Encodable {
            var code: String
            var message: String
        }
        var schema = JSONOutput.schema
        var ok = false
        var error: Problem
        var exitCode: Int32
    }

    static func success<T: Encodable>(_ result: T, ok: Bool = true, exitCode: Int32? = nil) -> String {
        encode(Success(ok: ok, result: result, exitCode: exitCode))
    }

    static func failure(_ error: CLIError) -> String {
        encode(Failure(error: .init(code: error.code, message: error.message), exitCode: error.exit.rawValue))
    }

    private static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        guard let data = try? encoder.encode(value) else {
            return #"{"error":{"code":"encoding","message":"the result could not be written as JSON"},"exitCode":1,"ok":false,"schema":1}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The restore preview as text.
struct PreviewText {
    var preview: RestorePreviewInfo
    var target: RestoreTarget
    var context: CLIContext
    var unlock: Bool

    static let maxLines = 200

    var text: String {
        let zone = context.timeZone
        let now = context.now()
        func when(_ date: Date) -> String { "\(Format.absolute(date, timeZone: zone)), \(Format.ago(date, now: now))" }
        var lines = ["Restore in \(Format.path(preview.folderPath, home: context.home))"]
        switch target {
        case .time(let date):
            lines.append("  to the state at  \(when(date))")
            lines.append("  from snapshot    \(preview.snapshotID), taken \(when(preview.snapshotTime))")
        case .snapshot(let id):
            lines.append("  to snapshot      \(id), taken \(when(preview.snapshotTime))")
        case .checkpoint(let id):
            lines.append("  to checkpoint    \(id), taken \(when(preview.snapshotTime))")
        case .beforeRestore(let id):
            lines.append("  to snapshot      \(id), saved before a restore \(when(preview.snapshotTime)) (undoes that restore)")
        }
        if let notice = preview.gapNotice { lines.append("Warning: \(notice)") }

        let order = ["create", "replace", "delete", "metadata"]
        let titles = ["create": "Bring back", "replace": "Replace with the earlier version",
                      "delete": "Delete (did not exist then)", "metadata": "Restore permissions, dates or attributes"]
        var budget = Self.maxLines
        for kind in order {
            let actions = preview.actions.filter { $0.kind == kind }.sorted { Format.finderOrder($0.path, $1.path) }
            guard !actions.isEmpty else { continue }
            lines.append("\(titles[kind] ?? kind) (\(actions.count)):")
            for action in actions.prefix(max(0, budget)) {
                var line = "  \(action.path)"
                if !action.details.isEmpty { line += "  (\(action.details.joined(separator: ", ")))" }
                if action.locked { line += unlock ? "  [locked: will be unlocked]" : "  [locked: skipped without --unlock]" }
                lines.append(line)
            }
            if actions.count > budget { lines.append("  … and \(actions.count - max(0, budget)) more (--json lists them all)") }
            budget -= actions.count
        }
        if !preview.cannot.isEmpty {
            lines.append("Cannot restore (\(preview.cannot.count)):")
            lines += preview.cannot.sorted(by: Format.finderOrder).prefix(Self.maxLines).map { "  \($0)" }
            if preview.cannot.count > Self.maxLines { lines.append("  … and \(preview.cannot.count - Self.maxLines) more") }
        }
        let counts = order.map { kind in (kind, preview.actions.filter { $0.kind == kind }.count) }
        lines.append("Summary: " + counts.map { "\($0.1) to \($0.0)" }.joined(separator: ", ")
                     + "; \(preview.unchanged) unchanged, \(preview.ignored) ignored.")
        if preview.locked > 0 && !unlock {
            lines.append("\(Format.plural(preview.locked, "item is", "items are")) locked (or protected from deletion) and will be skipped; add --unlock to restore them too.")
        }
        // The gap notice is already shown above as a warning.
        lines += preview.notes.filter { $0 != preview.gapNotice }.map { "Note: \($0)" }
        return lines.joined(separator: "\n")
    }
}

/// The timeline and a path's history as text.
struct TimelineText {
    var timeline: TimelineInfo
    var context: CLIContext
    var limit: Int

    var text: String {
        let zone = context.timeZone
        let now = context.now()
        let folder = Format.path(timeline.folderPath, home: context.home)
        guard !timeline.snapshots.isEmpty || !timeline.gaps.isEmpty else {
            return "No snapshots of \(folder) in this range."
        }
        enum Row { case snapshot(SnapshotInfo), gap(GapInfo) }
        let rows: [(Date, Row)] = timeline.snapshots.map { ($0.createdAt, .snapshot($0)) }
            + timeline.gaps.map { ($0.endedAt, .gap($0)) }
        var lines = ["Timeline of \(folder) (newest first, times in \(zone.identifier))"]
        for (_, row) in rows.sorted(by: { $0.0 > $1.0 }) {
            switch row {
            case .snapshot(let snapshot):
                var line = String(format: "%8lld  ", snapshot.id) + Format.short(snapshot.createdAt, timeZone: zone)
                    + "  " + Format.ago(snapshot.createdAt, now: now).padding(toLength: 16, withPad: " ", startingAt: 0)
                    + Self.triggerName(snapshot.trigger)
                if let label = snapshot.label { line += "  \"\(label)\"" }
                let note = snapshot.approximate ? Format.approximateNote(snapshot.approximatePaths) : []
                if let first = note.first { line += "  " + first }
                lines.append(line)
                lines += note.dropFirst().map { "          " + $0 }
                for missed in snapshot.missedCheckpoints {
                    lines.append("          missed checkpoint \"\(missed.label)\" requested \(Format.short(missed.requestedAt, timeZone: zone)) (approximate: the agent did not answer in time)")
                    if let notice = missed.gapNotice { lines.append("          \(notice)") }
                }
            case .gap(let gap) where gap.endedAt.timeIntervalSince(gap.startedAt) < Self.briefGap:
                // A restart (or an unwatch undone at once): no time worth showing as a range.
                lines.append("    ----  " + Format.short(gap.endedAt, timeZone: zone) + "  "
                             + Self.briefGapName(gap.kind) + ": changes made meanwhile were found afterwards")
            case .gap(let gap):
                lines.append("    ----  " + Format.short(gap.startedAt, timeZone: zone) + " to "
                             + Format.short(gap.endedAt, timeZone: zone) + "  not recorded (\(Self.gapName(gap.kind))): changes in this time were found only afterwards")
            }
        }
        if timeline.snapshots.count >= limit { lines.append("(showing \(limit); use --limit or --since for more)") }
        lines.append("Restore with: agentundo restore <path> --at snapshot:<id> (or --at \"<time>\")")
        return lines.joined(separator: "\n")
    }

    static func history(_ history: PathHistoryInfo, context: CLIContext) -> String {
        let zone = context.timeZone
        let now = context.now()
        let path = Format.path(history.folderPath + "/" + history.relativePath, home: context.home)
        guard !history.versions.isEmpty else { return "No recorded versions of \(path)." }
        var lines = ["Versions of \(path) (newest first)"]
        for version in history.versions {
            var line = String(format: "%8lld  ", version.snapshotID) + Format.short(version.time, timeZone: zone)
                + "  " + Format.ago(version.time, now: now).padding(toLength: 16, withPad: " ", startingAt: 0)
            switch version.kind {
            case "deleted": line += "deleted"
            case "dir": line += "folder"
            case "symlink": line += "symbolic link"
            default: line += version.size.map { "file, \(Format.bytes($0))" } ?? "file"
            }
            if let issue = version.issue { line += "  (no copy: \(issue.replacingOccurrences(of: "_", with: " ")))" }
            lines.append(line)
        }
        lines.append("Restore a version with: agentundo restore \(Format.shellWord(history.folderPath + "/" + history.relativePath, home: context.home)) --at snapshot:<id>")
        return lines.joined(separator: "\n")
    }

    static func triggerName(_ trigger: String) -> String {
        switch trigger {
        case "baseline": "first copy"
        case "change": "changes"
        case "rescan": "changes found by a full check"
        case "checkpoint": "checkpoint"
        case "before_restore": "before a restore"
        case "restore": "restored"
        default: trigger.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// Gaps shorter than this are shown as one moment ("restarted") instead of a range.
    static let briefGap: TimeInterval = 2

    static func briefGapName(_ kind: String) -> String {
        switch kind {
        case "stopped", "crashed": "AgentUndo restarted"
        case "recovered": "the history was recovered from a backup"
        case "unwatched": "the folder was watched again"
        default: kind
        }
    }

    static func gapName(_ kind: String) -> String {
        switch kind {
        case "stopped": "AgentUndo was not running"
        case "crashed": "AgentUndo stopped unexpectedly"
        case "recovered": "the history was recovered from a backup"
        case "unwatched": "the folder was not watched"
        default: kind
        }
    }
}
