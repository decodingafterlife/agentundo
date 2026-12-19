import Foundation
import os
import Testing
import UndoIPC
import UndoTestSupport
@testable import UndoKit

@Suite("Claude Code hook: payloads, labels and the hook's run", .timeLimit(.minutes(5)))
struct HookTests {
    private func parse(_ text: String) throws -> HookPayload {
        try HookPayload.parse(Data(text.utf8))
    }

    @Test("every known payload shape is read: event, session, prompt, cwd, tool, command or file")
    func fixtures() throws {
        #expect(try parse(HookFixtures.bash) == HookPayload(
            event: .preToolUse, sessionID: "abc123", promptID: "p-1", cwd: "/Users/u/proj",
            transcriptPath: "/Users/u/.claude/projects/-Users-u-proj/abc123.jsonl", toolName: "Bash", command: "rm -rf dist"))
        let edit = try parse(HookFixtures.edit)
        #expect(edit.toolName == "Edit" && edit.filePath == "/Users/u/proj/src/app.swift" && edit.command == nil)
        #expect(try parse(HookFixtures.write).filePath == "/Users/u/proj/README.md")
        let notebook = try parse(HookFixtures.notebook)
        #expect(notebook.toolName == "NotebookEdit" && notebook.filePath == "/Users/u/proj/nb/analysis.ipynb")
        let subagent = try parse(HookFixtures.subagent)
        #expect(subagent.agentType == "Explore" && subagent.command == "git status")
        let early = try parse(HookFixtures.early)
        #expect(early.event == .preToolUse && early.cwd == nil && early.command == "make clean")
        #expect(try parse(HookFixtures.sessionStart) == HookPayload(
            event: .sessionStart, sessionID: "abc123", cwd: "/Users/u/proj", transcriptPath: "/t.jsonl", source: "startup"))
        #expect(try parse(HookFixtures.sessionResume).source == "resume")
        let stop = try parse(HookFixtures.stop)
        #expect(stop.event == .stop && stop.promptID == "p-1" && stop.toolName == nil)
        let future = try parse(HookFixtures.future)
        #expect(future.cwd == nil && future.filePath == nil && future.toolName == "Write")
    }

    @Test("input that is not a usable payload is refused with the reason, never guessed at")
    func unusable() {
        let cases: [(String, HookPayload.Problem)] = [
            ("", .notJSONObject), ("{", .notJSONObject), ("[1]", .notJSONObject), ("null", .notJSONObject),
            (#"{"hook_event_name":"Stop"}"#, .missing("session_id")),
            (#"{"session_id":"s"}"#, .missing("hook_event_name")),
            (#"{"session_id":"","hook_event_name":"Stop"}"#, .missing("session_id")),
            (#"{"session_id":"s","hook_event_name":"PostToolUse"}"#, .unknownEvent("PostToolUse")),
        ]
        for (text, problem) in cases {
            #expect(throws: problem, "\(text)") { _ = try HookPayload.parse(Data(text.utf8)) }
        }
    }

    @Test("a Write of a 20 MB file is read well within the hook's budget", .exclusiveTestWork)
    func largeWrite() async throws {
        try await TimingBudget.check(["20 MB Write payload parsed": .init(cpu: .seconds(1))]) { meter in
            try await ExclusiveTestWork.run {
                try await offPool {
                    let content = String(repeating: "let x = \"a long line of source code\"\n", count: 540_000)
                    let json = try JSONSerialization.data(withJSONObject: [
                        "session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Write", "cwd": "/p",
                        "tool_input": ["file_path": "/p/big.swift", "content": content]])
                    #expect(json.count > 20_000_000)
                    let payload = try meter.measureOnThread("20 MB Write payload parsed") { try HookPayload.parse(json) }
                    #expect(payload.filePath == "/p/big.swift")
                }
            }
        }
    }

    @Test("labels: the command's first line, shortened at a character boundary; the edited file relative to its folder; session start and turn end")
    func labels() {
        func request(_ event: HookEvent, tool: String? = nil, command: String? = nil, file: String? = nil,
                     source: String? = nil) -> HookRequest {
            HookRequest(event: event, sessionID: "s", toolName: tool, command: command, filePath: file, source: source, time: Date())
        }
        #expect(request(.preToolUse, tool: "Bash", command: "rm -rf dist").label() == "before: rm -rf dist")
        #expect(request(.preToolUse, tool: "Bash", command: "  npm   run\tbuild  ").label() == "before: npm run build")
        #expect(request(.preToolUse, tool: "Bash", command: "\n\ncd app\nmake clean").label() == "before: cd app …")
        #expect(request(.preToolUse, tool: "Bash", command: "   ").label() == "before: (empty command)")
        let long = String(repeating: "é", count: 199) + "👩‍💻👩‍💻"
        #expect(request(.preToolUse, tool: "Bash", command: long).label() == "before: " + String(repeating: "é", count: 199) + "👩‍💻…")
        let edit = request(.preToolUse, tool: "Edit", file: "/p/src/a.swift")
        #expect(edit.label(relativePath: "src/a.swift") == "before: Edit src/a.swift")
        #expect(edit.label() == "before: Edit /p/src/a.swift")
        #expect(request(.preToolUse, tool: "Write").label() == "before: Write")
        #expect(request(.sessionStart, source: "resume").label() == "session started (resume)")
        #expect(request(.sessionStart).label() == "session started")
        #expect(request(.stop).label() == "after turn")
    }

    // MARK: The hook's run against fake agents

    private static func spoolLines(_ directory: URL) throws -> [MissedCheckpoint] {
        let url = directory.appendingPathComponent(MissedCheckpointSpool.fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
        return try data.split(separator: UInt8(ascii: "\n")).map { try MissedCheckpointSpool.decode(Data($0)) }
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("the agent answers: nothing is spooled, and the request carries what the payload gave")
    func answered() async throws {
        let agent = FakeAgent { _ in .success(.hook([])) }
        let server = FakeListener(exporting: agent)
        let spool = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let outcome = await HookRunner.handle(input: Data(HookFixtures.bash.utf8), client: AgentClient(endpoint: server.listener.endpoint),
                                              spoolDirectory: spool, now: Date(timeIntervalSince1970: 1_000),
                                              deadline: .now + .seconds(2))
        #expect(outcome == .answered(checkpoints: 0))
        #expect(try Self.spoolLines(spool).isEmpty)
        let call = try #require(agent.calls.first)
        guard case .hook(let request) = call else { Issue.record("not a hook call: \(call)"); return }
        #expect(request.event == .preToolUse && request.sessionID == "abc123" && request.command == "rm -rf dist"
                && request.cwd == "/Users/u/proj" && request.time == Date(timeIntervalSince1970: 1_000))
    }

    @Test("a silent agent: the hook gives up at its deadline and spools the missed checkpoint")
    func silentAgent() async throws {
        let server = FakeListener(exporting: FakeAgent(silent: true))
        let spool = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let start = ContinuousClock.now
        let outcome = await HookRunner.handle(input: Data(HookFixtures.stop.utf8), client: AgentClient(endpoint: server.listener.endpoint),
                                              spoolDirectory: spool, now: Date(timeIntervalSince1970: 2_000),
                                              deadline: start + .milliseconds(300))
        #expect(outcome == .spooled(.appended))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(try Self.spoolLines(spool) == [MissedCheckpoint(sessionID: "abc123", time: Date(timeIntervalSince1970: 2_000),
                                                                label: "after turn", cwd: "/Users/u/proj")])
    }

    @Test("an agent that is not ready, or none at all: spooled; an agent that refuses: logged, not spooled; bad input: nothing")
    func otherAnswers() async throws {
        let spool = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let input = Data(HookFixtures.edit.utf8)
        let notReady = FakeListener(exporting: AgentService())  // no engine: not ready
        #expect(await HookRunner.handle(input: input, client: AgentClient(endpoint: notReady.listener.endpoint),
                                        spoolDirectory: spool, now: Date(), deadline: .now + .seconds(2)) == .spooled(.appended))
        #expect(await HookRunner.handle(input: input, client: nil, spoolDirectory: spool, now: Date(),
                                        deadline: .now + .seconds(2)) == .spooled(.appended))
        #expect(try Self.spoolLines(spool).map(\.label) == ["before: Edit /Users/u/proj/src/app.swift",
                                                            "before: Edit /Users/u/proj/src/app.swift"])
        let refusing = FakeListener(exporting: FakeAgent { _ in .failure(.refused("no")) })
        #expect(await HookRunner.handle(input: input, client: AgentClient(endpoint: refusing.listener.endpoint),
                                        spoolDirectory: spool, now: Date(), deadline: .now + .seconds(2)) == .refused("no"))
        #expect(await HookRunner.handle(input: Data("{".utf8), client: nil, spoolDirectory: spool, now: Date(),
                                        deadline: .now + .seconds(2)) == .ignored(HookPayload.Problem.notJSONObject.description))
        #expect(await HookRunner.handle(input: nil, client: nil, spoolDirectory: spool, now: Date(),
                                        deadline: .now + .seconds(2)) == .ignored("input not read"))
        #expect(try Self.spoolLines(spool).count == 2)
    }
}

/// An agent that answers every request with `answer` (or never, if silent), recording the calls.
final class FakeAgent: NSObject, AgentXPCProtocol, Sendable {
    private let answer: @Sendable (AgentCall) -> Result<AgentResponse, AgentError>
    private let silent: Bool
    private let received = OSAllocatedUnfairLock<[AgentCall]>(initialState: [])

    init(silent: Bool = false, answer: @escaping @Sendable (AgentCall) -> Result<AgentResponse, AgentError> = { _ in .success(.done) }) {
        self.silent = silent
        self.answer = answer
    }

    var calls: [AgentCall] { received.withLock { $0 } }

    func ping(withReply reply: @escaping @Sendable (String) -> Void) { if !silent { reply("fake") } }

    func call(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
        guard !silent, let call = try? AgentProtocol.decode(AgentRequest.self, from: request).call else { return }
        received.withLock { $0.append(call) }
        if let data = try? AgentProtocol.encode(AgentReply(answer(call))) { reply(data) }
    }
}

/// Exports an object on an in-process anonymous listener.
final class FakeListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    // @unchecked: set once in init, then used only by XPC.
    let listener = NSXPCListener.anonymous()
    private let exported: AgentXPCProtocol

    init(exporting exported: AgentXPCProtocol) {
        self.exported = exported
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = AgentXPCInterface.make()
        connection.exportedObject = exported
        connection.resume()
        return true
    }

    deinit { listener.invalidate() }
}
