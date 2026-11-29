import Foundation

/// Claude Code hook payload → normalized `AgentEvent`.
/// Wire format sent by pixel-hook: {"v":1,"pane":"…","pid":123,"hook":{…raw hook JSON…}}
/// (or "hook":null + "hook_head":"<prefix>" when the payload was too large to forward).
public enum ClaudeHookAdapter {
    public static let readingTools: [String] = ["Read", "Grep", "Glob", "WebFetch", "WebSearch", "LS", "NotebookRead"]
    public static let subagentTools: [String] = ["Agent", "Task"]
    static let editTools: Set<String> = ["Edit", "MultiEdit", "Write", "NotebookEdit", "Bash", "BashOutput", "KillShell", "KillBash"]

    public static func toolKind(_ name: String) -> ToolKind {
        if subagentTools.contains(name) { return .delegate }
        if readingTools.contains(name) { return .research }
        if editTools.contains(name) { return .edit }
        return .other
    }

    /// The pixel-hook envelope: pane, claude pid and the raw hook object.
    public struct Envelope {
        public var pane: String
        public var pid: Int32
        /// The hook JSON as Claude sent it (reconstructed from a prefix when it was too large).
        public var hook: [String: Any]
        public var truncated: Bool
    }

    public static func envelope(_ data: Data) -> Envelope? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pane = obj["pane"] as? String, !pane.isEmpty
        else { return nil }
        let pid = (obj["pid"] as? NSNumber)?.int32Value ?? 0
        if let hook = obj["hook"] as? [String: Any] {
            return Envelope(pane: pane, pid: pid, hook: hook, truncated: false)
        }
        if let head = obj["hook_head"] as? String {
            return Envelope(pane: pane, pid: pid, hook: fieldsFromTruncated(head), truncated: true)
        }
        return nil
    }

    /// Parses one wire message. Returns nil for anything unusable.
    public static func parse(message data: Data) -> AgentEvent? {
        guard let env = envelope(data) else { return nil }
        return event(fromHook: env.hook, pane: env.pane, pid: env.pid)
    }

    /// Recovers top-level string fields from the prefix of an oversized payload.
    static func fieldsFromTruncated(_ head: String) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in ["session_id", "hook_event_name", "cwd", "tool_name", "tool_use_id", "agent_id", "agent_type", "notification_type", "source", "reason"] {
            let pattern = "\"\(key)\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\""
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
                  let r = Range(m.range(at: 1), in: head)
            else { continue }
            out[key] = String(head[r])
        }
        return out
    }

    public static func event(fromHook h: [String: Any], pane: String, pid: Int32) -> AgentEvent? {
        guard let session = h["session_id"] as? String, !session.isEmpty,
              let name = h["hook_event_name"] as? String
        else { return nil }
        let str = { (k: String) -> String? in
            guard let v = h[k] as? String, !v.isEmpty else { return nil }
            return v
        }
        let tool = str("tool_name") ?? "tool"
        let input = h["tool_input"] as? [String: Any] ?? [:]

        let kind: AgentEvent.Kind
        switch name {
        case "SessionStart": kind = .sessionStart(source: str("source"))
        case "SessionEnd": kind = .sessionEnd(reason: str("reason"))
        case "UserPromptSubmit": kind = .promptSubmitted
        case "PreToolUse":
            kind = .toolStarted(id: str("tool_use_id"), tool: tool, kind: toolKind(tool),
                                status: status(tool: tool, input: input), summary: summary(tool: tool, input: input))
        case "PostToolUse":
            kind = .toolFinished(id: str("tool_use_id"), tool: tool, failed: false, durationMs: (h["duration_ms"] as? NSNumber)?.intValue)
        case "PostToolUseFailure":
            kind = .toolFinished(id: str("tool_use_id"), tool: tool, failed: true,
                                 durationMs: (h["duration_ms"] as? NSNumber)?.intValue,
                                 error: str("error").map { String($0.prefix(200)) })
        case "PermissionRequest": kind = .needsApproval(tool: str("tool_name"))
        case "Notification":
            switch str("notification_type") {
            case "permission_prompt": kind = .needsApproval(tool: nil)
            case "idle_prompt", "elicitation_dialog": kind = .needsInput
            default: return nil
            }
        case "Stop": kind = .turnFinished
        case "StopFailure": kind = .turnFailed(error: str("error"))
        case "SubagentStart": kind = .subagentStarted
        case "SubagentStop": kind = .subagentStopped(transcriptPath: str("agent_transcript_path"))
        default: return nil
        }
        return AgentEvent(sessionID: session, paneID: pane, pid: pid, cwd: str("cwd"),
                          agentID: str("agent_id"), agentType: str("agent_type"), kind: kind)
    }

    /// Compact one-line rendering of the received tool input, for activity logs.
    public static func summary(tool: String, input: [String: Any]) -> String? {
        func s(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let raw: String?
        switch tool {
        case "Bash": raw = s("command")
        case "Read", "Edit", "MultiEdit", "Write": raw = s("file_path")
        case "NotebookEdit": raw = s("notebook_path")
        case "Grep": raw = [s("pattern"), s("path").map { "in \($0)" }, s("glob")].compactMap { $0 }.joined(separator: " ")
        case "Glob": raw = [s("pattern"), s("path").map { "in \($0)" }].compactMap { $0 }.joined(separator: " ")
        case "WebFetch": raw = s("url")
        case "WebSearch": raw = s("query")
        case "Agent", "Task": raw = [s("subagent_type"), s("description")].compactMap { $0 }.joined(separator: ": ")
        default:
            // Unknown tools: the first few scalar fields, as received.
            let parts = input.keys.sorted().compactMap { k -> String? in
                if let v = input[k] as? String { return "\(k)=\(v)" }
                if let v = input[k] as? NSNumber { return "\(k)=\(v)" }
                return nil
            }.prefix(3)
            raw = parts.isEmpty ? nil : parts.joined(separator: " ")
        }
        guard let raw, !raw.isEmpty else { return nil }
        let one = raw.replacingOccurrences(of: "\n", with: " ⏎ ")
        return one.count > 300 ? String(one.prefix(300)) + "…" : one
    }

    /// Short label from the received tool input (shown above the character).
    public static func status(tool: String, input: [String: Any]) -> String {
        func base(_ k: String) -> String {
            guard let p = input[k] as? String else { return "" }
            return (p as NSString).lastPathComponent
        }
        func clip(_ s: String, _ n: Int = 40) -> String {
            let one = s.replacingOccurrences(of: "\n", with: " ")
            return one.count > n ? String(one.prefix(n)) + "…" : one
        }
        switch tool {
        case "Read": return "Reading \(base("file_path"))"
        case "Edit", "MultiEdit": return "Editing \(base("file_path"))"
        case "Write": return "Writing \(base("file_path"))"
        case "NotebookEdit": return "Editing \(base("notebook_path"))"
        case "Bash":
            if let d = input["description"] as? String, !d.isEmpty { return "Running: \(clip(d))" }
            return "Running: \(clip(input["command"] as? String ?? ""))"
        case "Glob": return "Searching files"
        case "Grep": return "Searching code"
        case "WebFetch": return "Fetching web content"
        case "WebSearch": return "Searching the web"
        case "Agent", "Task":
            if let d = input["description"] as? String, !d.isEmpty { return "Subtask: \(clip(d))" }
            return "Running subtask"
        default: return "Using \(AgentActivity.shortToolName(tool))"
        }
    }
}
