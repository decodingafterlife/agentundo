import Darwin
import Foundation
import os

private let hookLog = Logger(subsystem: "io.github.decodingafterlife.agentundo.cli", category: "hook")

/// What one run of the hook did (for tests and the log).
public enum HookOutcome: Equatable, Sendable {
    /// The agent recorded the checkpoints (none if no watched folder applies).
    case answered(checkpoints: Int)
    /// The agent answered with an error other than "not ready": nothing more to do.
    case refused(String)
    /// The agent did not answer in time, or is not running or not ready: a missed checkpoint was
    /// written to the spool (or could not be).
    case spooled(MissedCheckpointSpool.AppendResult)
    /// The circuit breaker is open (the agent stopped answering): spooled without asking it.
    case breakerOpen(MissedCheckpointSpool.AppendResult)
    /// The input could not be used; nothing was sent.
    case ignored(String)
}

/// `agentundo hook claude-code`: Claude Code runs it before Bash, Edit, Write and NotebookEdit
/// tool calls, at session start and when Claude stops. It must never disturb Claude Code:
/// - It always exits 0 and never writes to stdout. On PreToolUse, exit 2 would block the tool; on
///   Stop it would make Claude go on; SessionStart's stdout becomes Claude's context. Standard output
///   is pointed at /dev/null before anything else runs, so nothing can reach it.
/// - It never runs longer than `HookTiming.limit` (2.3 s): reading stdin and the agent's answer share
///   `HookTiming.replyDeadline`, the spool write has `spoolBudget`, and a watchdog exits 0 just past
///   the limit whatever is still running.
/// - Errors go to the log (`os.Logger`, paths private), never to the terminal.
public enum HookMain {
    /// Runs the hook and exits 0. `machServiceName` nil: no agent to ask (the spool only).
    public static func runAndExit(machServiceName: String?, spoolDirectory: URL?) async -> Never {
        await runAndExit(transport: machServiceName.map { AgentClient(machServiceName: $0) }, spoolDirectory: spoolDirectory)
    }

    /// The same, with any transport to the agent; `report` (tests only) is told the outcome and
    /// how long the hook's work took.
    public static func runAndExit(transport: (any AgentRequesting)?, spoolDirectory: URL?,
                                  report: (@Sendable (HookOutcome, Duration) -> Void)? = nil) async -> Never {
        let start = ContinuousClock.now
        silenceStandardOutput()
        signal(SIGPIPE, SIG_IGN)
        startWatchdog()
        let deadline = start + HookTiming.replyDeadline
        let input = await readStandardInput(until: deadline)
        let work = ContinuousClock.now
        let outcome = await HookRunner.handle(input: input, client: transport, spoolDirectory: spoolDirectory,
                                              breaker: spoolDirectory.map(HookBreaker.init), now: Date(), deadline: deadline)
        report?(outcome, ContinuousClock.now - work)
        hookLog.debug("hook finished: \(String(describing: outcome), privacy: .private) in \(String(describing: ContinuousClock.now - start), privacy: .public)")
        exit(0)
    }

    private static func silenceStandardOutput() {
        let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard null >= 0 else {
            close(STDOUT_FILENO)  // nothing can be written to it then either
            return
        }
        dup2(null, STDOUT_FILENO)
        close(null)
    }

    private static let watchdogQueue = DispatchQueue(label: "agentundo.hook.watchdog")

    private static func startWatchdog() {
        watchdogQueue.asyncAfter(deadline: .now() + (HookTiming.limit + .milliseconds(50)).dispatchInterval) {
            hookLog.error("hook still running at its limit; exiting")
            _exit(0)
        }
    }

    private static let inputQueue = DispatchQueue(label: "agentundo.hook.stdin")

    /// Reads stdin to its end, at most `HookPayload.maxInputBytes`, giving up at `deadline` (Claude
    /// Code writes it at once and closes it). Nil if it was not all read.
    static func readStandardInput(until deadline: ContinuousClock.Instant) async -> Data? {
        let result = OSAllocatedUnfairLock<Data??>(initialState: nil)
        return await withCheckedContinuation { continuation in
            let finish: @Sendable (Data?) -> Void = { data in
                let first = result.withLock { state in
                    guard state == nil else { return false }
                    state = .some(data)
                    return true
                }
                if first { continuation.resume(returning: data) }
            }
            inputQueue.async {
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = read(STDIN_FILENO, &buffer, buffer.count)
                    if count == 0 { return finish(data) }
                    if count < 0 {
                        if errno == EINTR { continue }
                        return finish(nil)
                    }
                    data.append(contentsOf: buffer[0..<count])
                    if data.count > HookPayload.maxInputBytes { return finish(nil) }
                }
            }
            let remaining = max(.zero, deadline - ContinuousClock.now)
            DispatchQueue.global().asyncAfter(deadline: .now() + remaining.dispatchInterval) { finish(nil) }
        }
    }
}

/// The hook's work, apart from the process: parse, ask the agent (unless the breaker is open),
/// spool if it does not answer, and tell the breaker how the agent did.
public enum HookRunner {
    public static func handle(input: Data?, client: (any AgentRequesting)?, spoolDirectory: URL?, breaker: HookBreaker? = nil,
                              now: Date, deadline: ContinuousClock.Instant) async -> HookOutcome {
        guard let input else {
            hookLog.error("hook input not read (too large, unreadable or not closed in time)")
            return .ignored("input not read")
        }
        let payload: HookPayload
        do { payload = try HookPayload.parse(input) } catch {
            hookLog.error("hook input not used: \(error.description, privacy: .public)")
            return .ignored(error.description)
        }
        let request = payload.request(time: now)
        guard let client else { return spool(request, directory: spoolDirectory) }
        if let breaker, breaker.isOpen(at: now) {
            hookLog.notice("agent not answering (breaker open): checkpoint spooled without asking")
            guard case .spooled(let result) = spool(request, directory: spoolDirectory) else { return .breakerOpen(.failed(EIO)) }
            return .breakerOpen(result)
        }
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return spool(request, directory: spoolDirectory) }
        do {
            let response = try await client.request(.hook(request), timeout: remaining)
            breaker?.recordAnswer()
            guard case .hook(let checkpoints) = response else {
                hookLog.error("the agent answered the hook with something else")
                return .refused("unexpected answer")
            }
            return .answered(checkpoints: checkpoints.count)
        } catch .agent(.notReady(let state)) {
            breaker?.recordAnswer()
            hookLog.notice("agent not ready (\(state, privacy: .public)): checkpoint spooled")
            return spool(request, directory: spoolDirectory)
        } catch .agent(let error) {
            breaker?.recordAnswer()
            hookLog.error("the agent refused the hook's checkpoint: \(error.description, privacy: .private)")
            return .refused(error.description)
        } catch .timedOut {
            if let state = breaker?.recordTimeout(at: now), state.isOpen(at: now) {
                hookLog.error("agent did not answer \(state.consecutiveTimeouts, privacy: .public) hooks in a row: breaker open")
            }
            hookLog.notice("agent did not answer the hook in time: checkpoint spooled")
            return spool(request, directory: spoolDirectory)
        } catch {
            hookLog.notice("agent did not answer the hook (\(error.description, privacy: .public)): checkpoint spooled")
            return spool(request, directory: spoolDirectory)
        }
    }

    static func spool(_ request: HookRequest, directory: URL?) -> HookOutcome {
        guard let directory else {
            hookLog.error("no spool directory: missed checkpoint not recorded")
            return .spooled(.failed(ENOENT))
        }
        let record = MissedCheckpoint(sessionID: request.sessionID, time: request.time, label: request.label(),
                                      cwd: request.cwd)
        return .spooled(MissedCheckpointSpool.append(record, directory: directory))
    }
}
