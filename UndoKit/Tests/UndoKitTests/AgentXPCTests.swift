import Foundation
import Testing
import UndoIPC
import UndoTestSupport
@testable import UndoKit

/// Exports any `AgentXPCProtocol` object on an in-process anonymous listener.
private final class TestListener: NSObject, NSXPCListenerDelegate {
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

/// Never replies, to exercise the client deadline.
private final class SilentService: NSObject, AgentXPCProtocol {
    func ping(withReply reply: @escaping @Sendable (String) -> Void) {}
}

@Suite("Agent XPC")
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

    @Test("a silent agent times out within the deadline")
    func silentAgentTimesOut() async {
        let server = TestListener(exporting: SilentService())
        let client = AgentClient(endpoint: server.listener.endpoint)
        let clock = ContinuousClock()
        // Timed: measured while no heavy test section runs beside it.
        let elapsed = await ExclusiveTestWork.run {
            let start = clock.now
            await #expect(throws: AgentCallError.timedOut) {
                _ = try await client.ping(timeout: .milliseconds(200))
            }
            return clock.now - start
        }
        #expect(elapsed < .milliseconds(400))
    }

    @Test("an unregistered Mach service fails fast")
    func missingServiceFailsFast() async {
        let client = AgentClient(machServiceName: "io.github.decodingafterlife.agentundo.tests.missing")
        let clock = ContinuousClock()
        let elapsed = await ExclusiveTestWork.run {
            let start = clock.now
            await #expect(throws: AgentCallError.self) {
                _ = try await client.ping(timeout: .milliseconds(200))
            }
            return clock.now - start
        }
        #expect(elapsed < .milliseconds(400))
    }
}

@Suite("Client code-signing requirement")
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
