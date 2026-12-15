import Foundation
import UndoIPC

// Test-only: `UndoHookTestHelper <spool directory> [mach service name]` runs the hook exactly as
// `agentundo hook claude-code` does (stdin in, nothing out, exit 0), with the spool in the given
// directory and, if given, the agent at that Mach service (else no agent).
let arguments = CommandLine.arguments
await HookMain.runAndExit(machServiceName: arguments.count > 2 ? arguments[2] : nil,
                          spoolDirectory: arguments.count > 1 ? URL(fileURLWithPath: arguments[1], isDirectory: true) : nil)
