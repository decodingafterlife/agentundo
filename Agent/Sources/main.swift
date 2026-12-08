import Foundation
import os
import UndoIPC
import UndoKit

// AgentUndoAgent: launched by launchd (registered by the app with SMAppService.agent). Runs the engine
// and serves the XPC Mach service. Only code matching the client requirement may connect.

let logger = Logger(subsystem: RuntimeInfo.string("CFBundleIdentifier") ?? "agentundo.agent", category: "main")

/// Used when the configuration is unusable: accepts nothing, so a broken build fails closed.
final class RejectAllDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        false
    }
}

guard let machServiceName = RuntimeInfo.string(AgentInfoKey.machServiceName) else {
    logger.fault("No Mach service name in Info.plist; exiting")
    exit(EXIT_FAILURE)
}

let listener = NSXPCListener(machServiceName: machServiceName)
let delegate: NSXPCListenerDelegate

switch ClientRequirement.validate(RuntimeInfo.string(AgentInfoKey.clientRequirement)) {
case .success(let requirement):
    listener.setConnectionCodeSigningRequirement(requirement)
    delegate = AgentListenerDelegate(service: AgentService())
    logger.info("Agent \(UndoKitInfo.version, privacy: .public) listening")
case .failure(let problem):
    delegate = RejectAllDelegate()
    logger.fault("Client code-signing requirement unusable (\(String(describing: problem), privacy: .public)); rejecting all connections")
}

listener.delegate = delegate
listener.resume()
dispatchMain()
