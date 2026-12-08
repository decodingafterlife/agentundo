import Foundation

/// The XPC interface the agent exports to the app and the CLI.
///
/// Every method must reply exactly once. Clients always call through `AgentClient`, which enforces a
/// timeout, so a missing reply degrades to `AgentCallError.timedOut` instead of a hang.
@objc public protocol AgentXPCProtocol {
    /// Replies with the agent's version. Used by `doctor` and the app's status check.
    func ping(withReply reply: @escaping @Sendable (String) -> Void)
}

public enum AgentXPCInterface {
    public static func make() -> NSXPCInterface {
        NSXPCInterface(with: AgentXPCProtocol.self)
    }
}
