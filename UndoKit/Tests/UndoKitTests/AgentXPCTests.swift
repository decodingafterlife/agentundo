import Foundation
import Testing
import UndoIPC
import UndoTestSupport
@testable import UndoKit

/// Exports any `AgentXPCProtocol` object on an in-process anonymous listener.
private final class TestListener: NSObject, NSXPCListenerDelegate {
    let listener = NSXPCListener.anonymous()
    private let exported: AgentXPCProtocol

    private let interface: NSXPCInterface

    init(exporting exported: AgentXPCProtocol) {
        self.exported = exported
        interface = AgentXPCInterface.make()
        super.init()
        listener.delegate = self
        listener.resume()
    }

    /// Exports an object with another interface (an older agent).
    init(exporting exported: AgentXPCProtocol, interface: NSXPCInterface) {
        self.exported = exported
        self.interface = interface
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = interface
        connection.exportedObject = exported
        connection.resume()
        return true
    }

    deinit { listener.invalidate() }
}

/// Never replies, to exercise the client deadline.
private final class SilentService: NSObject, AgentXPCProtocol {
    func ping(withReply reply: @escaping @Sendable (String) -> Void) {}
    func call(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) {}
}

/// The interface of an agent built before `call` existed: only `ping`.
@objc private protocol OldAgentXPC {
    func ping(withReply reply: @escaping @Sendable (String) -> Void)
}

@Suite("Agent XPC", .timeLimit(.minutes(5)))
struct AgentXPCTests {
    @Test("ping round-trips through the agent service")
    func pingRoundTrip() async throws {
        let server = TestListener(exporting: AgentService())
        let client = AgentClient(endpoint: server.listener.endpoint)
        let version = try await client.ping(timeout: .seconds(2))
        #expect(version == UndoKitInfo.version)
    }

    @Test("the production delegate exports the service")
    func productionDelegate() async throws {
        let listener = NSXPCListener.anonymous()
        let delegate = AgentListenerDelegate(service: AgentService())
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }
        let version = try await AgentClient(endpoint: listener.endpoint).ping(timeout: .seconds(2))
        #expect(version == UndoKitInfo.version)
    }

    @Test("a request with another protocol version is refused with both versions, and nothing runs")
    func protocolMismatch() async throws {
        let service = AgentService()
        let request = try AgentProtocol.encode(AgentRequest(.watch(path: "/nowhere", requestID: nil), protocolVersion: AgentProtocol.version + 1))
        let data: Data = await withCheckedContinuation { continuation in
            service.call(request) { continuation.resume(returning: $0) }
        }
        let reply = try AgentProtocol.decode(AgentReply.self, from: data)
        #expect(reply.result == .failure(.protocolMismatch(agent: AgentProtocol.version,
                                                           client: AgentProtocol.version + 1,
                                                           agentVersion: UndoKitInfo.version)))
        #expect(AgentError.protocolMismatch(agent: 1, client: 2, agentVersion: "1.0").description.contains("reinstall"))
    }

    @Test("an agent too old to have requests is reported as a version mismatch, not as not running")
    func oldAgentIsMismatch() async throws {
        let server = TestListener(exporting: AgentService(), interface: NSXPCInterface(with: OldAgentXPC.self))
        let client = AgentClient(endpoint: server.listener.endpoint)
        await #expect(throws: AgentCallError.agent(.protocolMismatch(agent: 0, client: AgentProtocol.version,
                                                                    agentVersion: UndoKitInfo.version))) {
            _ = try await client.request(.hello, timeout: .seconds(2))
        }
    }

    @Test("requests round-trip; without an engine they are refused as not ready")
    func requestWithoutEngine() async throws {
        let server = TestListener(exporting: AgentService())
        let client = AgentClient(endpoint: server.listener.endpoint)
        await #expect(throws: AgentCallError.agent(.notReady(state: "no engine"))) {
            _ = try await client.request(.status, timeout: .seconds(2))
        }
    }

    /// How long awaiting a plain 200 ms Dispatch timer takes right now. Resuming after any wait needs
    /// a cooperative thread, and when the run starts every test starts at once: on CI's 3-core
    /// runners the synchronous ones hold the threads, and resuming waited 0.3-0.6 s (macos-15,
    /// xcode-27). A client's deadline is measured against this control taken beside it, so the
    /// check measures the client, not the test run's load.
    private static func timerControl(_ clock: ContinuousClock) async -> Duration {
        let start = clock.now
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) { continuation.resume() }
        }
        return clock.now - start
    }

    @Test("a silent agent times out within the deadline", .exclusiveTestWork)
    func silentAgentTimesOut() async {
        let server = TestListener(exporting: SilentService())
        let client = AgentClient(endpoint: server.listener.endpoint)
        let clock = ContinuousClock()
        // Timed: measured while no heavy test section runs beside it.
        let (elapsed, control) = await ExclusiveTestWork.run {
            async let control = Self.timerControl(clock)
            let start = clock.now
            await #expect(throws: AgentCallError.timedOut) {
                _ = try await client.ping(timeout: .milliseconds(200))
            }
            return (clock.now - start, await control)
        }
        #expect(elapsed >= .milliseconds(200), "returned before its deadline")
        #expect(elapsed < control + .milliseconds(200), "a 200 ms timer took \(control) beside it")
    }

    @Test("an unregistered Mach service fails fast")
    func missingServiceFailsFast() async {
        let client = AgentClient(machServiceName: "io.github.decodingafterlife.agentundo.tests.missing")
        let clock = ContinuousClock()
        let (elapsed, control) = await ExclusiveTestWork.run {
            async let control = Self.timerControl(clock)
            let start = clock.now
            await #expect(throws: AgentCallError.self) {
                _ = try await client.ping(timeout: .milliseconds(200))
            }
            return (clock.now - start, await control)
        }
        #expect(elapsed < control + .milliseconds(200), "a 200 ms timer took \(control) beside it")
    }
}

@Suite("Client code-signing requirement", .timeLimit(.minutes(5)))
struct ClientRequirementTests {
    private let valid = #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345" and (identifier "io.github.decodingafterlife.agentundo" or identifier "io.github.decodingafterlife.agentundo.cli")"#

    @Test func acceptsValidRequirement() {
        #expect(ClientRequirement.validate(valid) == .success(valid))
    }

    @Test func rejectsMissing() {
        #expect(ClientRequirement.validate(nil) == .failure(.missing))
        #expect(ClientRequirement.validate("  ") == .failure(.missing))
    }

    @Test func rejectsPlaceholders() {
        #expect(ClientRequirement.validate(valid.replacingOccurrences(of: "ABCDE12345", with: "YOUR_TEAM_ID")) == .failure(.placeholder))
        #expect(ClientRequirement.validate(valid.replacingOccurrences(of: "ABCDE12345", with: "")) == .failure(.placeholder))
    }

    @Test func rejectsUncompilable() {
        #expect(ClientRequirement.validate("this is not a requirement (") == .failure(.invalid))
    }
}
