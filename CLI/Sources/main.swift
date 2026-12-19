import Darwin
import Foundation
import os
import UndoCLI
import UndoIPC

// agentundo: the command-line tool and the Claude Code hook. An XPC client of the agent only:
// everything but the hook is in UndoCLI, which tests run in-process.

let logger = Logger(subsystem: RuntimeInfo.string("CFBundleIdentifier") ?? "agentundo.cli", category: "main")
let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.first == "hook" {
    // Claude Code's hook: always exits 0, never writes to stdout, never runs past HookTiming.limit
    // (see HookMain). Only `hook claude-code` is known; anything else exits 0 at once.
    guard arguments.count == 2, arguments[1] == "claude-code" else {
        logger.error("unknown hook: \(arguments.dropFirst().joined(separator: " "), privacy: .private)")
        exit(0)
    }
    await HookMain.runAndExit(machServiceName: RuntimeInfo.string(AgentInfoKey.machServiceName),
                              spoolDirectory: MissedCheckpointSpool.defaultDirectory())
}

/// What to say if the user presses Ctrl-C now (a long watch or restore goes on in the agent).
let interruptNote = OSAllocatedUnfairLock<String?>(initialState: nil)
signal(SIGINT, SIG_IGN)
// Top-level closures are main-actor isolated, so the source must run on the main queue.
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interrupt.setEventHandler {
    let note = interruptNote.withLock { $0 }
    FileHandle.standardError.write(Data(("\n" + (note.map { $0 + "\n" } ?? "")).utf8))
    exit(130)
}
interrupt.resume()

/// Reads standard input off the concurrency pool (a prompt can wait for minutes).
let inputQueue = DispatchQueue(label: "agentundo.stdin")
@Sendable func readInputLine() async -> String? {
    await withCheckedContinuation { continuation in
        inputQueue.async { continuation.resume(returning: Swift.readLine(strippingNewline: true)) }
    }
}

/// The text of a NUL-terminated buffer, its bytes as is.
func cString(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

let environment = ProcessInfo.processInfo.environment
let home: String = {
    if let home = environment["HOME"], home.hasPrefix("/") { return home }
    if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir { return String(cString: directory) }
    return "/"
}()
let currentDirectory: String = {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard getcwd(&buffer, buffer.count) != nil else { return "/" }
    return cString(buffer)
}()
let executablePath: String = {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size) + 1)
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return CommandLine.arguments[0] }
    return cString(buffer)
}()

var context = CLIContext(
    out: { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) },
    err: { FileHandle.standardError.write(Data($0.utf8)) },
    readLine: readInputLine,
    isInteractive: isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1,
    stderrIsTerminal: isatty(STDERR_FILENO) == 1,
    currentDirectory: currentDirectory, home: home,
    version: RuntimeInfo.string("CFBundleShortVersionString") ?? "unknown",
    executablePath: executablePath, path: environment["PATH"] ?? "",
    setInterruptNote: { note in interruptNote.withLock { $0 = note } },
    spoolDirectory: MissedCheckpointSpool.defaultDirectory())
context.environment = environment
// The user's settings live in the app's preferences (the app will show them; `defaults` sets them).
if let app = RuntimeInfo.string(AgentInfoKey.appBundleIdentifier) {
    context.claudeSessionCheckOff = "defaults write \(app) \(CLIContext.claudeSessionCheckSetting) -bool false"
    let value = CFPreferencesCopyAppValue(CLIContext.claudeSessionCheckSetting as CFString, app as CFString)
    if let enabled = value as? Bool { context.checkClaudeSessions = enabled }
}

guard let service = RuntimeInfo.string(AgentInfoKey.machServiceName) else {
    FileHandle.standardError.write(Data("agentundo: this copy has no agent service name in its Info.plist; run the agentundo inside AgentUndo.app\n".utf8))
    exit(ExitCode.agentUnavailable.rawValue)
}
exit(await CLI.run(arguments, context: context, agent: AgentClient(machServiceName: service)))
