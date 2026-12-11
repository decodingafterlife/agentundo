import AppKit
import Foundation
import ServiceManagement
import UndoIPC

/// Entry point: a few arguments run without UI (used by the dev scripts and support), anything else
/// starts the menu-bar app.
@main
enum AppMain {
    static func main() {
        let command: (@Sendable () async -> Int32)? = switch CommandLine.arguments.dropFirst().first {
        case "--register-agent": { await AgentRegistration.register() }
        case "--unregister-agent": { await AgentRegistration.unregister() }
        case "--agent-status": { await AgentRegistration.status() }
        default: nil
        }
        guard let command else { return AgentUndoApp.main() }
        Task { exit(await command()) }
        dispatchMain()
    }
}

/// Registers the background agent with launchd through SMAppService, so it runs at login and is
/// listed under AgentUndo in System Settings > General > Login Items.
enum AgentRegistration {
    static func service() -> SMAppService? {
        RuntimeInfo.string(AgentInfoKey.launchAgentPlistName).map { SMAppService.agent(plistName: $0) }
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "waiting for approval in System Settings > General > Login Items"
        // Also what an app copy that was never registered reports.
        case .notFound: "not registered from this copy"
        @unknown default: "unknown (\(status.rawValue))"
        }
    }

    private static func say(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    private static func complain(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// 0: enabled; 3: registered but waiting for the user's approval; 1: failed.
    static func register() async -> Int32 {
        guard let service = service() else {
            complain("AgentUndo: no launch agent plist name in Info.plist")
            return 1
        }
        do {
            try service.register()
        } catch {
            // Already registered is fine; anything else is reported below with the status.
            if service.status != .enabled && service.status != .requiresApproval {
                complain("AgentUndo: registering the agent failed: \(error.localizedDescription)")
                return 1
            }
        }
        say("agent: \(describe(service.status))")
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return 3
        }
        return service.status == .enabled ? 0 : 1
    }

    static func unregister() async -> Int32 {
        guard let service = service() else {
            complain("AgentUndo: no launch agent plist name in Info.plist")
            return 1
        }
        guard service.status != .notRegistered else {
            say("agent: not registered")
            return 0
        }
        do {
            try await service.unregister()
            say("agent: unregistered")
            return 0
        } catch {
            complain("AgentUndo: unregistering the agent failed: \(error.localizedDescription)")
            return 1
        }
    }

    /// Prints the registration status and what the running agent says about itself.
    static func status() async -> Int32 {
        guard let service = service(), let machService = RuntimeInfo.string(AgentInfoKey.machServiceName) else {
            complain("AgentUndo: misconfigured build (no agent plist or service name)")
            return 1
        }
        say("registration: \(describe(service.status))")
        do {
            let response = try await AgentClient(machServiceName: machService).request(.status, timeout: .seconds(3))
            guard case .status(let info) = response else {
                complain("agent: unexpected reply")
                return 1
            }
            say("agent: \(info.state)\(info.detail.map { " (\($0))" } ?? "")")
            say("folders: \(info.folders.map { "\($0.path) [\($0.state)]" }.joined(separator: ", "))")
            say("active alerts: \(info.activeAlerts)")
            return info.state == "running" ? 0 : 2
        } catch {
            complain("agent: \(error)")
            return 1
        }
    }
}
