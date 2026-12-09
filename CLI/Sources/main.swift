import Foundation
import os
import UndoIPC

// agentundo: CLI and Claude Code hook. An XPC client of the agent only.
// Planned commands: watch, unwatch, list, restore, checkpoint, doctor, hook and hooks install|uninstall,
// each an XPC request to the agent.

let logger = Logger(subsystem: RuntimeInfo.string("CFBundleIdentifier") ?? "agentundo.cli", category: "main")
let arguments = Array(CommandLine.arguments.dropFirst())

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

switch arguments.first {
case "hook":
    // The hook must never block or disturb Claude Code: it always exits 0, prints nothing to stdout
    // and finishes within 200 ms. Implemented in week 2.
    exit(0)

case "--version", "version":
    print(RuntimeInfo.string("CFBundleShortVersionString") ?? "unknown")

case "ping":
    guard let service = RuntimeInfo.string(AgentInfoKey.machServiceName) else {
        printError("agentundo: no agent Mach service name in Info.plist")
        exit(1)
    }
    do {
        let version = try await AgentClient(machServiceName: service).ping(timeout: .seconds(2))
        print("agent \(version)")
    } catch {
        printError("agentundo: agent \(error == .timedOut ? "did not answer" : "is not reachable")")
        exit(1)
    }

default:
    printError("usage: agentundo version | ping")
    exit(2)
}
