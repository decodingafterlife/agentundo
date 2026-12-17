import Darwin
import Foundation
import os
import Testing
@testable import UndoCLI
import UndoIPC

// MARK: Test doubles

/// Answers agent requests from a script and records them.
final class ScriptedAgent: AgentRequesting {
    typealias Handler = @Sendable (AgentCall) async -> Result<AgentResponse, AgentCallError>
    private let handler: Handler
    private let log = OSAllocatedUnfairLock<[AgentCall]>(initialState: [])

    init(_ handler: @escaping Handler) { self.handler = handler }

    var calls: [AgentCall] { log.withLock { $0 } }

    func request(_ call: AgentCall, timeout: Duration) async throws(AgentCallError) -> AgentResponse {
        log.withLock { $0.append(call) }
        return try await handler(call).get()
    }
}

/// A terminal: what was written, and the lines to answer prompts with.
final class FakeTerminal: Sendable {
    private let state: OSAllocatedUnfairLock<(out: String, err: String, input: [String])>

    init(input: [String] = []) { state = OSAllocatedUnfairLock(initialState: ("", "", input)) }

    var out: String { state.withLock { $0.out } }
    var err: String { state.withLock { $0.err } }
    var unreadInput: Int { state.withLock { $0.input.count } }

    func context(interactive: Bool, now: Date = CLITestTimes.now, timeZone: TimeZone = CLITestTimes.zone,
                 currentDirectory: String = "/nonexistent-cwd", home: String = "/nonexistent-home") -> CLIContext {
        CLIContext(out: { line in self.state.withLock { $0.out += line + "\n" } },
                   err: { text in self.state.withLock { $0.err += text } },
                   readLine: {
                       self.state.withLock { state in state.input.isEmpty ? nil : state.input.removeFirst() }
                   },
                   isInteractive: interactive, stderrIsTerminal: interactive, now: { now }, timeZone: timeZone,
                   currentDirectory: currentDirectory, home: home, version: "1.0-test",
                   executablePath: "/nonexistent-bin/agentundo", path: "")
    }
}

enum CLITestTimes {
    static let zone = TimeZone(identifier: "America/New_York")!
    /// Friday 11 December 2026, 15:00 in New York (-05:00).
    static let now = Date(timeIntervalSince1970: 1_797_019_200)

    static func iso(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: text)!
    }
}

private func preview(actions: [RestoreActionInfo], cannot: [String] = [], locked: Int = 0) -> RestorePreviewInfo {
    RestorePreviewInfo(planHash: "hash", folderPath: "/w", targetTime: CLITestTimes.now.addingTimeInterval(-120),
                       snapshotID: 4, snapshotTime: CLITestTimes.now.addingTimeInterval(-130), actions: actions,
                       cannot: cannot, unchanged: 3, ignored: 1,
                       deletions: actions.filter { $0.kind == "delete" }.count, locked: locked, gapNotice: nil, notes: [])
}

private func action(_ kind: String, _ path: String, locked: Bool = false) -> RestoreActionInfo {
    RestoreActionInfo(kind: kind, path: path, details: [], locked: locked)
}

/// An agent that previews `plan` and applies it (completely unless `notRestored` is given).
private func restoringAgent(_ plan: RestorePreviewInfo, notRestored: [String] = [],
                            confirm: AgentCallError? = nil) -> ScriptedAgent {
    ScriptedAgent { call in
        switch call {
        case .previewRestore: return .success(.restorePreview(plan))
        case .confirmRestore:
            if let confirm { return .failure(confirm) }
            return .success(.restoreResult(RestoreResultInfo(
                targetTime: plan.targetTime, beforeSnapshotID: 9, restored: plan.actions.map(\.path),
                notRestored: notRestored, gapNotice: nil, notes: [])))
        default: return .failure(.badReply)
        }
    }
}

/// An agent that previews `plan` and applies it, answering with the notes for after a restore.
private func notedAgent(_ plan: RestorePreviewInfo, gap: String) -> ScriptedAgent {
    ScriptedAgent { call in
        switch call {
        case .previewRestore: return .success(.restorePreview(plan))
        case .confirmRestore:
            return .success(.restoreResult(RestoreResultInfo(
                targetTime: plan.targetTime, beforeSnapshotID: 9, restored: plan.actions.map(\.path),
                notRestored: [], gapNotice: gap, notes: ["Reload open files."])))
        default: return .failure(.badReply)
        }
    }
}

private func confirmations(_ agent: ScriptedAgent) -> [RestoreConfirm] {
    agent.calls.compactMap { call in
        if case .confirmRestore(let confirm) = call { confirm } else { nil }
    }
}

private func previews(_ agent: ScriptedAgent) -> [RestoreRequest] {
    agent.calls.compactMap { call in
        if case .previewRestore(let request) = call { request } else { nil }
    }
}

private func json(_ text: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

// MARK: Parsing

@Suite("CLI arguments", .timeLimit(.minutes(5)))
struct CLIArgumentTests {
    @Test("flags, options with a value or =, -- and short aliases")
    func parses() throws {
        let spec = ArgumentSpec(flags: ["--yes", "--help"], options: ["--at"])
        let parsed = try spec.parse(["a", "--at", "2 minutes ago", "--yes", "--", "--b", "-h"])
        #expect(parsed.positionals == ["a", "--b", "-h"])
        #expect(parsed.value("--at") == "2 minutes ago" && parsed.flag("--yes"))
        #expect(try spec.parse(["--at=snapshot:3", "-h"]).value("--at") == "snapshot:3")
        #expect(try spec.parse(["-h"]).flag("--help"))
        #expect(throws: CLIError.usage("unknown option --nope")) { try spec.parse(["--nope"]) }
        #expect(throws: CLIError.usage("--at needs a value")) { try spec.parse(["--at"]) }
        #expect(throws: CLIError.usage("--yes takes no value")) { try spec.parse(["--yes=1"]) }
    }
}

@Suite("CLI times", .timeLimit(.minutes(5)))
struct CLITimeTests {
    let parser = TimeParser(now: CLITestTimes.now, timeZone: CLITestTimes.zone)

    @Test("relative times, long and compact")
    func relative() throws {
        #expect(try parser.time("2 minutes ago") == CLITestTimes.now.addingTimeInterval(-120))
        #expect(try parser.time("5m ago") == CLITestTimes.now.addingTimeInterval(-300))
        #expect(try parser.time("90s ago") == CLITestTimes.now.addingTimeInterval(-90))
        #expect(try parser.time("an hour ago") == CLITestTimes.now.addingTimeInterval(-3_600))
        #expect(try parser.time("3 Days Ago") == CLITestTimes.now.addingTimeInterval(-3 * 86_400))
        #expect(try parser.time("1 week ago") == CLITestTimes.now.addingTimeInterval(-7 * 86_400))
    }

    @Test("today, yesterday and a bare time of day are local; a time still to come today is refused with a suggestion")
    func clock() throws {
        #expect(try parser.time("today 14:00") == CLITestTimes.iso("2026-12-11T19:00:00Z"))
        #expect(try parser.time("14:00:30") == CLITestTimes.iso("2026-12-11T19:00:30Z"))
        #expect(try parser.time("yesterday 16:30") == CLITestTimes.iso("2026-12-10T21:30:00Z"))
        #expect(throws: CLIError.usage("16:00 today is still to come; did you mean \"yesterday 16:00\"?")) {
            try parser.time("16:00")
        }
        let future = #expect(throws: CLIError.self) { try parser.time("today 16:00") }
        #expect(future?.message.contains("in the future") == true && future?.exit == .usage)
        #expect(throws: CLIError.usage("\"yesterday\" needs a time of day, such as \"yesterday 14:00\"")) {
            try parser.time("yesterday")
        }
        #expect(throws: CLIError.usage("\"25:00\" is not a time of day")) { try parser.time("25:00") }
    }

    @Test("dates and ISO 8601: an offset or Z is used, none means local time")
    func absolute() throws {
        #expect(try parser.time("2026-12-11 14:00") == CLITestTimes.iso("2026-12-11T19:00:00Z"))
        #expect(try parser.time("2026-12-11 14:00:05") == CLITestTimes.iso("2026-12-11T19:00:05Z"))
        #expect(try parser.time("2026-12-11T14:00:05") == CLITestTimes.iso("2026-12-11T19:00:05Z"))
        #expect(try parser.time("2026-12-11T14:00:05Z") == CLITestTimes.iso("2026-12-11T14:00:05Z"))
        #expect(try parser.time("2026-12-11T14:00:05+05:30") == CLITestTimes.iso("2026-12-11T08:30:05Z"))
        #expect(try parser.time("2026-12-11T14:00:05.250Z")
            == CLITestTimes.iso("2026-12-11T14:00:05Z").addingTimeInterval(0.25))
        // Summer: New York is at -04:00.
        #expect(try parser.time("2026-07-01 12:00") == CLITestTimes.iso("2026-07-01T16:00:00Z"))
        #expect(throws: CLIError.usage("\"2026-02-30 10:00\" is not a real date")) { try parser.time("2026-02-30 10:00") }
        let future = #expect(throws: CLIError.self) { try parser.time("2027-01-01 00:00") }
        #expect(future?.message.contains("in the future") == true)
    }

    @Test("a local time that happened twice or never is refused with the choices")
    func daylightSaving() throws {
        // 1 November 2026: clocks went back from 02:00 EDT to 01:00 EST.
        #expect(throws: CLIError.usage("2026-11-01 01:30 happened twice in America/New_York (the clocks went back). Say which with its offset: 2026-11-01T01:30-04:00 (the first) or 2026-11-01T01:30-05:00 (the second).")) {
            try parser.time("2026-11-01 01:30")
        }
        #expect(try parser.time("2026-11-01T01:30-05:00") == CLITestTimes.iso("2026-11-01T06:30:00Z"))
        // 8 March 2026: clocks went forward from 02:00 to 03:00.
        let skipped = #expect(throws: CLIError.self) { try parser.time("2026-03-08 02:30") }
        #expect(skipped?.message.contains("did not exist in America/New_York") == true)
        #expect(try parser.time("2026-03-08 03:30") == CLITestTimes.iso("2026-03-08T07:30:00Z"))
    }

    @Test("bare numbers, month and weekday names, and nonsense are refused with what is accepted")
    func refused() {
        #expect((#expect(throws: CLIError.self) { try parser.time("123") })?.message
            .hasPrefix("\"123\" is a bare number: for a snapshot write snapshot:123.") == true)
        for text in ["monday 14:00", "Dec 11", "last week", "", "1.5 hours ago"] {
            let error = #expect(throws: CLIError.self) { try parser.time(text) }
            #expect(error?.exit == .usage && error?.message.contains("Times:") == true, "\(text)")
        }
    }

    @Test("restore targets: snapshot, checkpoint and before-restore ids, or a time")
    func targets() throws {
        #expect(try parser.target("snapshot:12") == .snapshot(12))
        #expect(try parser.target("checkpoint:3") == .checkpoint(3))
        #expect(try parser.target("before-restore:9") == .beforeRestore(9))
        #expect(try parser.target("5m ago") == .time(CLITestTimes.now.addingTimeInterval(-300)))
        #expect(throws: CLIError.usage("\"snapshot:x\": the id after snapshot: must be a positive number")) {
            try parser.target("snapshot:x")
        }
        #expect(throws: CLIError.self) { try parser.target("snapshot:0") }
    }
}

@Suite("CLI paths", .timeLimit(.minutes(5)))
struct CLIPathTests {
    let scratch: String

    init() throws {
        var template = Array((NSTemporaryDirectory() + "agentundo-cli-paths-XXXXXX").utf8CString)
        let made = try #require(mkdtemp(&template))
        scratch = try #require(Session.realPath(String(cString: made)))
    }

    @Test("~ comes from the home given, ~user is refused, relative paths join the working directory, . and // go")
    func absolute() throws {
        let resolver = PathResolver(currentDirectory: "/work/dir", home: "/Users/me")
        #expect(try resolver.absolute("~") == "/Users/me")
        #expect(try resolver.absolute("~/a//b/./c") == "/Users/me/a/b/c")
        #expect(try resolver.absolute("x/y") == "/work/dir/x/y")
        #expect(try resolver.absolute("/abs/") == "/abs")
        #expect(throws: CLIError.usage("~bob/x: only ~ for your own home folder is understood")) { try resolver.absolute("~bob/x") }
        #expect(throws: CLIError.usage("an empty path")) { try resolver.absolute("") }
    }

    @Test("a missing path: the deepest existing folder is resolved, the rest kept as typed, the last component never followed")
    func maybeMissing() throws {
        defer { _ = try? FileManager.default.removeItem(atPath: scratch) }
        let real = scratch + "/real"
        #expect(mkdir(real, 0o755) == 0)
        #expect(mkdir(real + "/sub", 0o755) == 0)
        #expect(symlink(real, scratch + "/link") == 0)
        #expect(symlink(real + "/sub", real + "/sublink") == 0)
        let resolver = PathResolver(currentDirectory: scratch, home: "/nonexistent-home")
        #expect(try resolver.maybeMissing("link/gone/file.txt") == real + "/gone/file.txt")
        #expect(try resolver.maybeMissing("link/sublink") == real + "/sublink")  // the link itself
        #expect(try resolver.maybeMissing("link/sub/../sub/x") == real + "/sub/x")  // .. in the existing part
        #expect(throws: CLIError.usage("link/gone/../x: '..' below a folder that does not exist cannot be resolved")) {
            try resolver.maybeMissing("link/gone/../x")
        }
        // A name's bytes are kept: decomposed "é" stays decomposed.
        #expect(try resolver.maybeMissing("real/cafe\u{301}").utf8.elementsEqual((real + "/cafe\u{301}").utf8))
        #expect(try resolver.existing("link") == real)
        #expect((#expect(throws: CLIError.self) { try resolver.existing("link/gone") })?.exit == .refused)
    }
}

@Suite("CLI formatting", .timeLimit(.minutes(5)))
struct CLIFormatTests {
    @Test("ages, offsets, sizes and shell words")
    func formats() {
        let now = CLITestTimes.now
        #expect(Format.ago(now.addingTimeInterval(-40), now: now) == "40 s ago")
        #expect(Format.ago(now.addingTimeInterval(-125), now: now) == "2 min ago")
        #expect(Format.ago(now.addingTimeInterval(-7_980), now: now) == "2 h 13 min ago")
        #expect(Format.ago(now.addingTimeInterval(-86_400 * 3), now: now) == "3 days ago")
        #expect(Format.offset(19_800) == "+05:30" && Format.offset(-18_000) == "-05:00")
        #expect(Format.absolute(now, timeZone: CLITestTimes.zone) == "Fri 11 Dec 2026 15:00:00 EST (-05:00)")
        #expect(Format.bytes(999) == "999 bytes" && Format.bytes(1_500_000) == "1.5 MB")
        #expect(Format.shellWord("/Users/me/tmp/demo", home: "/Users/me") == "~/tmp/demo")
        #expect(Format.shellWord("/tmp/it's here", home: "/Users/me") == "'/tmp/it'\\''s here'")
    }

    @Test("paths are shown in Finder's order: numbers by value, case ignored, a folder before its contents")
    func finderOrder() {
        let paths = ["src/file10.bin", "src/lib/readme.txt", "src", "src/File2.bin", "src/file1.bin", "src/lib",
                     "src-old", "a b/x"]
        #expect(paths.sorted(by: Format.finderOrder)
                == ["a b/x", "src", "src/file1.bin", "src/File2.bin", "src/file10.bin", "src/lib", "src/lib/readme.txt", "src-old"])
        // Names that differ only in case or form still have one fixed order, and keep their bytes.
        #expect(Format.finderOrder("a/B", "a/b") != Format.finderOrder("a/b", "a/B"))
        #expect(!Format.finderOrder("a/b", "a/b"))
    }

    @Test("timeline: a gap under 2 s is one restart line, a longer one a range")
    func timelineGaps() {
        let now = CLITestTimes.now
        let timeline = TimelineInfo(folderPath: "/w", snapshots: [
            SnapshotInfo(id: 2, folderID: 1, createdAt: now.addingTimeInterval(-60), trigger: "checkpoint", label: "before: rm -rf dist",
                         sessionID: "s1", approximate: true),
            SnapshotInfo(id: 1, folderID: 1, createdAt: now.addingTimeInterval(-7_200), trigger: "baseline", label: nil, sessionID: nil),
        ], gaps: [
            GapInfo(kind: "stopped", startedAt: now.addingTimeInterval(-600), endedAt: now.addingTimeInterval(-599.5)),
            GapInfo(kind: "crashed", startedAt: now.addingTimeInterval(-3_600), endedAt: now.addingTimeInterval(-3_000)),
        ])
        let lines = TimelineText(timeline: timeline, context: FakeTerminal().context(interactive: false), limit: 50)
            .text.split(separator: "\n").map(String.init)
        #expect(lines[2] == "    ----  Fri 11 Dec 14:50:00  AgentUndo restarted: changes made meanwhile were found afterwards")
        #expect(lines[3] == "    ----  Fri 11 Dec 14:00:00 to Fri 11 Dec 14:10:00  not recorded (AgentUndo stopped unexpectedly): changes in this time were found only afterwards")
        #expect(lines[1].hasSuffix("checkpoint  \"before: rm -rf dist\"  (approximate: changes from its last moments may be in the next snapshot)"))
        #expect(lines[4].contains("first copy"))
    }

    @Test("timeline: an approximate checkpoint shows its reason codes, per path or for the whole checkpoint")
    func approximateReasons() {
        let now = CLITestTimes.now
        var withPaths = SnapshotInfo(id: 3, folderID: 1, createdAt: now - 30, trigger: "checkpoint", label: "r7", sessionID: nil,
                                     approximate: true, approximatePaths: ["a/d/h", "b.txt"],
                                     approximateReasons: ["a/d/h": [.markerTimeout], "b.txt": [.changedAfterMarker, .laterEvent]])
        var none = SnapshotInfo(id: 2, folderID: 1, createdAt: now - 60, trigger: "checkpoint", label: "r6", sessionID: nil,
                                approximate: true)
        none.approximateReason = .markerTimeout
        withPaths.missedCheckpoints = []
        let timeline = TimelineInfo(folderPath: "/w", snapshots: [withPaths, none], gaps: [])
        let text = TimelineText(timeline: timeline, context: FakeTerminal().context(interactive: false), limit: 50).text
        #expect(text.contains("  a/d/h [marker_timeout]\n"), "\(text)")
        #expect(text.contains("  b.txt [changed_after_marker,later_event])"), "\(text)")
        #expect(text.contains("\"r6\"  (approximate [marker_timeout]: changes from its last moments"), "\(text)")
    }
}

// MARK: Commands

@Suite("CLI restore flow", .timeLimit(.minutes(5)))
struct CLIRestoreTests {
    let plan = preview(actions: [action("create", "src/a.txt"), action("replace", "src/b.txt"), action("delete", "src/new.txt")])

    @Test("without a terminal, an applied restore needs --yes: exit 3, nothing applied, the preview still printed")
    func needsYesWithoutTerminal() async {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal()
        let code = await CLI.run(["restore", "/w/src", "--at", "2 minutes ago"], context: terminal.context(interactive: false), agent: agent)
        #expect(code == ExitCode.notConfirmed.rawValue)
        #expect(confirmations(agent).isEmpty)
        #expect(terminal.out.contains("Restore in /w") && terminal.out.contains("src/new.txt"))
        #expect(terminal.out.contains("to the state at  Fri 11 Dec 2026 14:58:00 EST (-05:00), 2 min ago"))
        #expect(terminal.err.contains("add --yes"))
        #expect(previews(agent).first == RestoreRequest(paths: ["/w/src"], target: .time(CLITestTimes.now.addingTimeInterval(-120)),
                                                        initiator: "cli"))
    }

    @Test("with --yes and no terminal it applies, deletions included, and prints the undo command")
    func yesWithoutTerminal() async {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal()
        let code = await CLI.run(["restore", "/w/src", "/w/other", "--at", "snapshot:4", "--yes"],
                                 context: terminal.context(interactive: false), agent: agent)
        #expect(code == 0)
        #expect(confirmations(agent) == [RestoreConfirm(planHash: "hash", allowDeletes: true, unlockLocked: false, initiator: "cli")])
        #expect(terminal.out.contains("Restored 3 items."))
        #expect(terminal.out.contains("To undo this restore: agentundo restore /w/src /w/other --at before-restore:9"))
    }

    @Test("each note is printed once: the undo note and gap warning before, the editor note and undo command after")
    func notesOnce() async {
        let gap = "AgentUndo was not running at that time."
        var plan = preview(actions: [action("create", "src/file10.bin"), action("create", "src/file2.bin"), action("create", "src")])
        plan.gapNotice = gap
        plan.notes = [gap, "Saved first."]
        let agent = notedAgent(plan, gap: gap)
        let terminal = FakeTerminal()
        let code = await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "--yes"], context: terminal.context(interactive: false), agent: agent)
        #expect(code == 0)
        let out = terminal.out
        #expect(out.components(separatedBy: gap).count == 2)
        #expect(out.components(separatedBy: "Saved first.").count == 2)
        #expect(out.components(separatedBy: "Reload open files.").count == 2)
        #expect(out.hasSuffix("Restored 3 items.\nNote: Reload open files.\nTo undo this restore: agentundo restore /w/src --at before-restore:9\n"))
        #expect(out.contains("Bring back (3):\n  src\n  src/file2.bin\n  src/file10.bin\n"))
    }

    @Test("in a terminal, --yes skips the prompts but still prints the preview and the undo command")
    func yesInTerminal() async {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal(input: ["n"])
        let code = await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "-y"], context: terminal.context(interactive: true), agent: agent)
        #expect(code == 0)
        #expect(terminal.unreadInput == 1 && !terminal.err.contains("[y/N]"))
        #expect(terminal.out.contains("Summary: 1 to create, 1 to replace, 1 to delete, 0 to metadata; 3 unchanged, 1 ignored."))
        #expect(terminal.out.contains("--at before-restore:9"))
        #expect(confirmations(agent).map(\.initiator) == ["cli"])
    }

    @Test("in a terminal: y, then the number of deletions, applies as cli_terminal")
    func promptsInTerminal() async {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal(input: ["y", "1"])
        let code = await CLI.run(["restore", "/w/src", "--at", "snapshot:4"], context: terminal.context(interactive: true), agent: agent)
        #expect(code == 0)
        #expect(terminal.err.contains("Apply 3 changes? [y/N] "))
        #expect(terminal.err.contains("This deletes 1 item that did not exist then. Type 1 to confirm: "))
        #expect(confirmations(agent) == [RestoreConfirm(planHash: "hash", allowDeletes: true, unlockLocked: false,
                                                        initiator: "cli_terminal")])
        #expect(previews(agent).map(\.initiator) == ["cli_terminal"])
    }

    @Test("in a terminal, no answer, n, or the wrong number: exit 3 and nothing applied")
    func declined() async {
        for input in [[], ["n"], ["", "1"], ["y", "2"], ["yes"]] {
            let agent = restoringAgent(plan)
            let terminal = FakeTerminal(input: input)
            let code = await CLI.run(["restore", "/w/src", "--at", "snapshot:4"], context: terminal.context(interactive: true), agent: agent)
            #expect(code == ExitCode.notConfirmed.rawValue, "\(input)")
            #expect(confirmations(agent).isEmpty, "\(input)")
        }
    }

    @Test("--json is never a terminal: without --yes it exits 3 with a JSON error")
    func jsonIsNotTerminal() async throws {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal(input: ["y", "1"])
        let code = await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "--json"], context: terminal.context(interactive: true), agent: agent)
        #expect(code == 3 && confirmations(agent).isEmpty)
        let object = try json(terminal.out)
        #expect(object["schema"] as? Int == 1 && object["ok"] as? Bool == false && object["exitCode"] as? Int == 3)
        #expect((object["error"] as? [String: Any])?["code"] as? String == "not_confirmed")
    }

    @Test("--json --yes: the preview, the result and the undo command in one object")
    func jsonResult() async throws {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal()
        let code = await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "--json", "--yes"],
                                 context: terminal.context(interactive: false), agent: agent)
        #expect(code == 0)
        let object = try json(terminal.out)
        let result = try #require(object["result"] as? [String: Any])
        #expect(object["ok"] as? Bool == true)
        #expect(result["undoCommand"] as? String == "agentundo restore /w/src --at before-restore:9")
        #expect((result["preview"] as? [String: Any])?["snapshotID"] as? Int == 4)
        #expect((result["preview"] as? [String: Any])?["targetTime"] as? String == "2026-12-11T19:58:00.000Z")
    }

    @Test("--dry-run changes nothing and exits 0; nothing to change is 'Already as it was', exit 0")
    func dryRunAndNothing() async {
        let agent = restoringAgent(plan)
        let terminal = FakeTerminal()
        #expect(await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "--dry-run"], context: terminal.context(interactive: true), agent: agent) == 0)
        #expect(confirmations(agent).isEmpty && terminal.out.contains("Dry run: nothing was changed."))

        let same = restoringAgent(preview(actions: []))
        let quiet = FakeTerminal()
        #expect(await CLI.run(["restore", "/w/src", "--at", "snapshot:4"], context: quiet.context(interactive: false), agent: same) == 0)
        #expect(quiet.out.contains("Already as it was: nothing to restore."))

        let impossible = restoringAgent(preview(actions: [], cannot: ["a.txt: dataless"]))
        #expect(await CLI.run(["restore", "/w/src", "--at", "snapshot:4"], context: FakeTerminal().context(interactive: false),
                              agent: impossible) == ExitCode.refused.rawValue)
    }

    @Test("a partial restore exits 5 and still prints the undo command; a changed or expired plan exits 6")
    func partialAndChanged() async {
        let partial = restoringAgent(plan, notRestored: ["src/b.txt: locked"])
        let terminal = FakeTerminal()
        #expect(await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "--yes"], context: terminal.context(interactive: false), agent: partial)
            == ExitCode.partial.rawValue)
        #expect(terminal.out.contains("src/b.txt: locked") && terminal.out.contains("before-restore:9"))

        for error in [AgentCallError.agent(.planChanged),
                      .agent(.refused("this preview has expired or is unknown; preview the restore again"))] {
            let changed = restoringAgent(plan, confirm: error)
            #expect(await CLI.run(["restore", "/w/src", "--at", "snapshot:4", "--yes"], context: FakeTerminal().context(interactive: false),
                                  agent: changed) == ExitCode.planChanged.rawValue)
        }
    }

    @Test("locked items are shown as skipped unless --unlock, which is passed on")
    func unlock() async {
        let agent = restoringAgent(preview(actions: [action("replace", "a.txt", locked: true)], locked: 1))
        let terminal = FakeTerminal()
        #expect(await CLI.run(["restore", "/w/a.txt", "--at", "snapshot:4", "--dry-run"], context: terminal.context(interactive: false), agent: agent) == 0)
        #expect(terminal.out.contains("[locked: skipped without --unlock]") && terminal.out.contains("add --unlock"))
        #expect(await CLI.run(["restore", "/w/a.txt", "--at", "snapshot:4", "--unlock", "--yes"], context: FakeTerminal().context(interactive: false),
                              agent: agent) == 0)
        #expect(confirmations(agent).map(\.unlockLocked) == [true])
    }

    @Test("long lists stop at 200 lines")
    func capped() async {
        let many = preview(actions: (0..<450).map { action("create", "f\($0)") })
        let terminal = FakeTerminal()
        #expect(await CLI.run(["restore", "/w", "--at", "snapshot:4", "--dry-run"], context: terminal.context(interactive: false),
                              agent: restoringAgent(many)) == 0)
        #expect(terminal.out.contains("  f199\n") && !terminal.out.contains("  f200\n"))
        #expect(terminal.out.contains("… and 250 more (--json lists them all)"))
    }

    @Test("usage mistakes exit 2 before anything is asked")
    func usage() async {
        let agent = restoringAgent(plan)
        for arguments in [["restore", "/w/src"], ["restore", "--at", "snapshot:4"], ["restore", "/w", "--at", "tomorrow"],
                          ["restore", "/w", "--at", "23:59"], ["restore", "/w", "--at", "7"], ["nope"], ["timeline"]] {
            #expect(await CLI.run(arguments, context: FakeTerminal().context(interactive: false), agent: agent) == 2, "\(arguments)")
        }
        #expect(agent.calls.isEmpty)
    }
}

@Suite("CLI commands", .timeLimit(.minutes(5)))
struct CLICommandTests {
    @Test("an unreachable agent, one that is not ready, or a different protocol: exit 7")
    func unavailable() async throws {
        for error in [AgentCallError.unavailable, .timedOut, .agent(.notReady(state: "degraded")),
                      .agent(.protocolMismatch(agent: 1, client: 2, agentVersion: "0.9"))] {
            let terminal = FakeTerminal()
            #expect(await CLI.run(["list"], context: terminal.context(interactive: false), agent: ScriptedAgent { _ in .failure(error) }) == 7)
            #expect(terminal.err.hasPrefix("agentundo: "))
        }
        let terminal = FakeTerminal()
        #expect(await CLI.run(["list", "--json"], context: terminal.context(interactive: false),
                              agent: ScriptedAgent { _ in .failure(.unavailable) }) == 7)
        let object = try json(terminal.out)
        #expect((object["error"] as? [String: Any])?["code"] as? String == "agent_unreachable")
    }

    @Test("status: running exits 0, degraded prints the state and exits 7")
    func status() async {
        func agent(_ state: String) -> ScriptedAgent {
            ScriptedAgent { _ in .success(.status(AgentStatusInfo(state: state, detail: state == "degraded" ? "a newer database" : nil,
                                                                    agentVersion: "1.0", folders: [], activeAlerts: 0,
                                                                    freeBytes: 5_000_000_000, lastSnapshotAt: nil))) }
        }
        let running = FakeTerminal()
        #expect(await CLI.run(["status"], context: running.context(interactive: false), agent: agent("running")) == 0)
        #expect(running.out.contains("Agent: running") && running.out.contains("5.0 GB"))
        let degraded = FakeTerminal()
        #expect(await CLI.run(["status"], context: degraded.context(interactive: false), agent: agent("degraded")) == 7)
        #expect(degraded.out.contains("a newer database"))
    }

    @Test("unwatch --delete-history is refused (exit 4) without asking the agent")
    func deleteHistoryRefused() async {
        let agent = ScriptedAgent { _ in .failure(.badReply) }
        let terminal = FakeTerminal()
        #expect(await CLI.run(["unwatch", "/w", "--delete-history"], context: terminal.context(interactive: true), agent: agent) == 4)
        #expect(agent.calls.isEmpty && terminal.err.contains("AgentUndo app"))
    }

    @Test("watch: the permission message after a second, then the privacy refusal with the command to run again (exit 4)")
    func watchPrivacy() async throws {
        var template = Array((NSTemporaryDirectory() + "agentundo-cli-watch-XXXXXX").utf8CString)
        let made = try #require(mkdtemp(&template))
        let folder = try #require(Session.realPath(String(cString: made)))
        defer { rmdir(folder) }
        let started = Date()
        let agent = ScriptedAgent { call in
            switch call {
            case .watch(let path, _):
                try? await Task.sleep(for: .milliseconds(1_800))
                return .failure(.agent(.privacyDenied(path: path, message: "macOS did not allow AgentUndo to read it.")))
            case .progress:
                return .success(.progress(ProgressInfo(phase: "waiting_for_permission", files: 0, bytes: 0, startedAt: started)))
            default:
                return .failure(.badReply)
            }
        }
        let terminal = FakeTerminal()
        var context = terminal.context(interactive: false, home: "/nonexistent-home")
        context.now = { Date() }
        #expect(await CLI.run(["watch", folder], context: context, agent: agent) == 4)
        #expect(terminal.err.contains("macOS is asking for permission to let AgentUndo read \(folder). Answer the dialog to continue.\n"))
        #expect(terminal.err.contains("macOS did not allow AgentUndo to read it. Then run: agentundo watch \(folder)"))
        #expect(agent.calls.contains { if case .watch(folder, _) = $0 { true } else { false } })
    }

    @Test("help lists every command and exit code; -h works on every command without asking the agent")
    func help() async {
        let terminal = FakeTerminal()
        #expect(await CLI.run(["help"], context: terminal.context(interactive: false), agent: ScriptedAgent { _ in .failure(.badReply) }) == 0)
        for command in CLI.commands { #expect(terminal.out.contains("  \(command.name) ")) }
        for code in ExitCode.allCases { #expect(terminal.out.contains("  \(code.rawValue) ")) }
        let agent = ScriptedAgent { _ in .failure(.badReply) }
        for command in CLI.commands.map(\.name) where command != "help" {
            let output = FakeTerminal()
            #expect(await CLI.run([command, "-h"], context: output.context(interactive: false), agent: agent) == 0, "\(command)")
            #expect(output.out.hasPrefix("Usage: agentundo \(command)"), "\(command)")
        }
        #expect(agent.calls.isEmpty)
    }

    @Test("--json success envelope")
    func jsonEnvelope() async throws {
        let folder = FolderInfo(id: 1, path: "/w", state: "watching", detail: nil, addedAt: CLITestTimes.now)
        let terminal = FakeTerminal()
        #expect(await CLI.run(["list", "--json"], context: terminal.context(interactive: false),
                              agent: ScriptedAgent { _ in .success(.folders([folder])) }) == 0)
        let object = try json(terminal.out)
        #expect(object["schema"] as? Int == 1 && object["ok"] as? Bool == true)
        let result = try #require(object["result"] as? [[String: Any]])
        #expect(result.first?["path"] as? String == "/w" && result.first?["addedAt"] as? String == "2026-12-11T20:00:00.000Z")
    }
}

@Suite("CLI sessions", .timeLimit(.minutes(5)))
struct CLISessionTests {
    @Test("sessions lists each with its times, hook events, checkpoints, folders and changed paths; none yet says how they appear")
    func listed() async throws {
        let now = CLITestTimes.now
        let session = SessionInfo(sessionID: "abc-123", agent: "claude-code", firstEventAt: now - 600, lastEventAt: now - 60,
                                  cwd: "/nonexistent-home/code/app", hookEvents: 12, missedEvents: 2, startSource: "startup",
                                  stoppedAt: now - 60, checkpoints: 11, folderIDs: [3], changedPaths: 1)
        let agent = ScriptedAgent { call in
            switch call {
            case .sessions(let limit): return .success(.sessions(limit == 20 ? [session] : []))
            case .listFolders:
                return .success(.folders([FolderInfo(id: 3, path: "/nonexistent-home/code/app", state: "watching",
                                                     detail: nil, addedAt: now - 9_000)]))
            default: return .failure(.badReply)
            }
        }
        let terminal = FakeTerminal()
        #expect(await CLI.run(["sessions"], context: terminal.context(interactive: false), agent: agent) == 0)
        #expect(terminal.out.contains("claude-code session abc-123"))
        #expect(terminal.out.contains("(startup)") && terminal.out.contains("in ~/code/app"))
        #expect(terminal.out.contains("12 hook events (2 missed), 11 checkpoints, 1 path changed"))
        #expect(terminal.out.contains("folders: ~/code/app"))

        let empty = FakeTerminal()
        #expect(await CLI.run(["sessions", "--limit", "5"], context: empty.context(interactive: false), agent: agent) == 0)
        #expect(empty.out.contains("No agent sessions yet"))
        let json = FakeTerminal()
        #expect(await CLI.run(["sessions", "--json"], context: json.context(interactive: false), agent: agent) == 0)
        #expect(json.out.contains("\"changedPaths\":1"))
        #expect(await CLI.run(["sessions", "--limit", "0"], context: FakeTerminal().context(interactive: false),
                              agent: agent) == ExitCode.usage.rawValue)
    }
}
