/// Time limits of the Claude Code hook (`agentundo hook claude-code`) and of the agent's answer to
/// it. The hook never waits indefinitely: it always exits 0 and prints nothing.
public enum HookTiming {
    /// How long the agent waits for a hook checkpoint's flush marker: the event that follows every
    /// change made before the checkpoint. Usually about 20 ms.
    public static let markerWait: Duration = .milliseconds(150)
    /// How long the agent waits, marker included, for every change before the marker to be recorded.
    /// Past it the checkpoint is recorded at once as approximate, listing what was not recorded.
    public static let checkpointDeadline: Duration = .seconds(2)
    /// How long the hook waits for the agent's answer: the deadline above plus time to record and
    /// reply. Without an answer by then, it spools a missed checkpoint.
    public static let replyDeadline: Duration = .milliseconds(2_250)
    /// Most the hook may spend writing to the missed-checkpoint spool.
    public static let spoolBudget: Duration = .milliseconds(50)
    /// The longest the hook runs: no answer, then the spool write.
    public static var limit: Duration { replyDeadline + spoolBudget }
}
