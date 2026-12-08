import Foundation
import UndoIPC

/// The object the agent exports over XPC. Engine actors are wired in by later plan items.
public final class AgentService: NSObject, AgentXPCProtocol {
    override public init() {}

    public func ping(withReply reply: @escaping @Sendable (String) -> Void) {
        reply(UndoKitInfo.version)
    }
}

/// Configures accepted connections. Who may connect is decided before this, by the code-signing
/// requirement the agent sets on its listener (see `ClientRequirement`).
public final class AgentListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service: AgentService

    public init(service: AgentService) {
        self.service = service
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = AgentXPCInterface.make()
        connection.exportedObject = service
        connection.resume()
        return true
    }
}
