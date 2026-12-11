import Darwin
import Foundation
import os
import UndoIPC

private let serviceLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "xpc")

/// The object the agent exports over XPC: decodes each request, checks its protocol version, and
/// hands it to the engine. Without an engine (tests of the connection itself) only `ping` works.
public final class AgentService: NSObject, AgentXPCProtocol, Sendable {
    private let engine: AgentEngine?

    public init(engine: AgentEngine? = nil) {
        self.engine = engine
    }

    public func ping(withReply reply: @escaping @Sendable (String) -> Void) {
        reply(UndoKitInfo.version)
    }

    public func call(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
        let respond: @Sendable (Result<AgentResponse, AgentError>) -> Void = { result in
            do { reply(try AgentProtocol.encode(AgentReply(result))) } catch {
                serviceLog.error("reply not encoded: \(String(describing: error), privacy: .public)")
                reply(Data())
            }
        }
        guard let version = AgentProtocol.requestVersion(request) else {
            return respond(.failure(.failed("the request could not be read")))
        }
        guard version == AgentProtocol.version else {
            return respond(.failure(.protocolMismatch(agent: AgentProtocol.version, client: version,
                                                      agentVersion: UndoKitInfo.version)))
        }
        let call: AgentCall
        do { call = try AgentProtocol.decode(AgentRequest.self, from: request).call } catch {
            return respond(.failure(.failed("the request could not be read")))
        }
        guard let engine else { return respond(.failure(.notReady(state: "no engine"))) }
        Task { respond(await engine.handle(call)) }
    }
}

/// Configures accepted connections. Who may connect is decided before this, by the code-signing
/// requirement the agent sets on its listener (see `ClientRequirement`); connections from another
/// user are refused here as well.
public final class AgentListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service: AgentService

    public init(service: AgentService) {
        self.service = service
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else {
            serviceLog.error("refused a connection from another user")
            return false
        }
        connection.exportedInterface = AgentXPCInterface.make()
        connection.exportedObject = service
        connection.resume()
        return true
    }
}
