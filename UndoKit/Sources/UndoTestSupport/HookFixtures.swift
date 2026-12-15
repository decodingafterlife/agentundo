import Foundation

/// One fixture per payload shape Claude Code has sent (see the hooks reference): the hook must keep
/// reading every one of them.
public enum HookFixtures {
    public static let bash = #"""
    {"session_id":"abc123","prompt_id":"p-1","transcript_path":"/Users/u/.claude/projects/-Users-u-proj/abc123.jsonl",
     "cwd":"/Users/u/proj","scratchpad_dir":"/tmp/claude/s","permission_mode":"default","effort":"high",
     "hook_event_name":"PreToolUse","tool_name":"Bash","tool_use_id":"toolu_01",
     "tool_input":{"command":"rm -rf dist","description":"Remove build output","timeout":120000,"run_in_background":false}}
    """#
    public static let edit = #"""
    {"session_id":"abc123","transcript_path":"/t.jsonl","cwd":"/Users/u/proj","permission_mode":"acceptEdits",
     "hook_event_name":"PreToolUse","tool_name":"Edit","tool_use_id":"toolu_02",
     "tool_input":{"file_path":"/Users/u/proj/src/app.swift","old_string":"a","new_string":"b","replace_all":false}}
    """#
    public static let write = #"""
    {"session_id":"abc123","cwd":"/Users/u/proj","hook_event_name":"PreToolUse","tool_name":"Write",
     "tool_input":{"file_path":"/Users/u/proj/README.md","content":"# Hello\n"}}
    """#
    public static let notebook = #"""
    {"session_id":"abc123","cwd":"/Users/u/proj","hook_event_name":"PreToolUse","tool_name":"NotebookEdit",
     "tool_input":{"notebook_path":"/Users/u/proj/nb/analysis.ipynb","cell_id":"c1","new_source":"x = 1","edit_mode":"replace"}}
    """#
    public static let subagent = #"""
    {"session_id":"abc123","cwd":"/Users/u/proj","hook_event_name":"PreToolUse","tool_name":"Bash",
     "agent_id":"agent-7","agent_type":"Explore","tool_input":{"command":"git status"}}
    """#
    /// The earliest shape: no event name, no cwd.
    public static let early = #"""
    {"session_id":"old-1","transcript_path":"/t.jsonl","tool_name":"Bash","tool_input":{"command":"make clean"}}
    """#
    public static let sessionStart = #"""
    {"session_id":"abc123","transcript_path":"/t.jsonl","cwd":"/Users/u/proj","hook_event_name":"SessionStart",
     "source":"startup","model":"claude-opus-5-5","session_title":"Fix the build"}
    """#
    public static let sessionResume = #"""
    {"session_id":"abc123","cwd":"/Users/u/proj","hook_event_name":"SessionStart","source":"resume",
     "seconds_since_last_response":3600}
    """#
    public static let stop = #"""
    {"session_id":"abc123","prompt_id":"p-1","transcript_path":"/t.jsonl","cwd":"/Users/u/proj",
     "permission_mode":"default","hook_event_name":"Stop","stop_hook_active":false,
     "last_assistant_message":"Done.","background_tasks":[],"session_crons":[]}
    """#
    /// Fields added later, and fields of unexpected types: ignored, or read as missing.
    public static let future = #"""
    {"session_id":"abc123","cwd":17,"hook_event_name":"PreToolUse","tool_name":"Write","new_field":{"a":[1,2]},
     "tool_input":{"file_path":["not","a","string"],"content":"x"},"mcp_server":{"name":"n","source":"s"}}
    """#
}

