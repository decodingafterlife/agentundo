import Darwin
import Foundation
import UndoIPC

// Test-only: runs the hook exactly as `agentundo hook claude-code` does (stdin in, nothing on
// stdout, exit 0), with the spool and breaker in the given directory.
//   UndoHookTestHelper <spool directory>                      no agent
//   UndoHookTestHelper <spool directory> <mach service name>  the agent at that service
//   UndoHookTestHelper <spool directory> --timeout-transport <ms> <calls file>
//       a transport that appends a line to <calls file> for each call, waits <ms> (at most the
//       deadline) and reports a timeout, as a hung agent does
// After its work it writes "OUTCOME <outcome> <seconds>" to stderr (the hook itself never writes
// to stderr either; this is the helper's report).

/// Counts each call in a file (one line, a single O_APPEND write), then times out.
struct TimingOutTransport: AgentRequesting {
    var delay: Duration
    var callsFile: String

    func request(_ call: AgentCall, timeout: Duration) async throws(AgentCallError) -> AgentResponse {
        let fd = open(callsFile, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        if fd >= 0 {
            _ = Darwin.write(fd, "call\n", 5)
            close(fd)
        }
        try? await Task.sleep(for: min(delay, timeout))
        throw .timedOut
    }
}

let arguments = CommandLine.arguments
let spool = arguments.count > 1 ? URL(fileURLWithPath: arguments[1], isDirectory: true) : nil
let report: @Sendable (HookOutcome, Duration) -> Void = { outcome, elapsed in
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    FileHandle.standardError.write(Data("OUTCOME \(outcome) \(seconds)\n".utf8))
}
if arguments.count > 4, arguments[2] == "--timeout-transport", let milliseconds = Int(arguments[3]) {
    await HookMain.runAndExit(transport: TimingOutTransport(delay: .milliseconds(milliseconds), callsFile: arguments[4]),
                              spoolDirectory: spool, report: report)
}
await HookMain.runAndExit(transport: arguments.count > 2 ? AgentClient(machServiceName: arguments[2]) : nil,
                          spoolDirectory: spool, report: report)
