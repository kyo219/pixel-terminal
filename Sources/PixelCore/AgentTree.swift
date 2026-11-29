import Foundation

/// The sidebar tree: plain terminals, then agent sessions with their subagents. Pure model.
public enum AgentTree {
    public enum Node: Equatable {
        case terminal(paneID: String, title: String)
        case session(sessionID: String, paneID: String, name: String, activity: AgentActivity, subagentCount: Int)
        case subagent(sessionID: String, agentID: String, type: String, activity: AgentActivity)
    }

    public struct Sections: Equatable {
        public var terminals: [Node]
        /// Each session with its subagent rows.
        public var agents: [(session: Node, children: [Node])]

        public static func == (a: Sections, b: Sections) -> Bool {
            a.terminals == b.terminals && a.agents.count == b.agents.count
                && zip(a.agents, b.agents).allSatisfy { $0.session == $1.session && $0.children == $1.children }
        }
    }

    /// `panes` in tab order. A pane is a plain terminal when no live session runs in it.
    /// Sessions are listed while the store keeps them (ended ones show as ended).
    public static func build(panes: [(id: String, title: String)], sessions: [AgentSession]) -> Sections {
        let livePanes = Set(sessions.filter { !$0.isEnded }.map(\.paneID))
        let terminals = panes.filter { !livePanes.contains($0.id) }.map { Node.terminal(paneID: $0.id, title: $0.title) }
        let agents = sessions.map { s in
            (session: Node.session(sessionID: s.id, paneID: s.paneID, name: s.name, activity: s.activity, subagentCount: s.subagents.count),
             children: s.subagents.map { Node.subagent(sessionID: s.id, agentID: $0.id, type: $0.type, activity: $0.activity) })
        }
        return Sections(terminals: terminals, agents: agents)
    }
}

/// Grid for tiling N views: 1 → 1×1, 2 → 2×1, 3–4 → 2×2, more → ⌈√n⌉ columns.
public func tileGrid(_ n: Int) -> (columns: Int, rows: Int) {
    guard n > 0 else { return (0, 0) }
    if n == 1 { return (1, 1) }
    if n == 2 { return (2, 1) }
    let cols = Int(Double(n).squareRoot().rounded(.up))
    return (cols, (n + cols - 1) / cols)
}

/// One activity-log line, as plain text. Only received facts: no prompt text, no tool output.
public func formatLogEntry(_ e: LogEntry, timeZone: TimeZone = .current) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let c = cal.dateComponents([.hour, .minute, .second], from: e.time)
    let t = String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    switch e.kind {
    case let .started(source): return "\(t)  ● started" + (source.map { " (\($0))" } ?? "")
    case .prompt: return "\(t)  ✎ prompt received"
    case .tool:
        var line = "\(t)  ▸ \(e.tool ?? "tool")"
        if let s = e.summary { line += "  \(s)" }
        switch e.outcome {
        case .running: line += "  … running"
        case .ok: line += "  ✓"
        case let .failed(err): line += "  ✗ failed" + (err.map { ": \($0)" } ?? "")
        case .none: break
        }
        if let d = e.durationMs, e.outcome != .running { line += d >= 1000 ? String(format: " (%.1fs)", Double(d) / 1000) : " (\(d)ms)" }
        return line
    case let .permission(tool): return "\(t)  ⏸ waiting for approval" + (tool.map { " (\($0))" } ?? "")
    case .waitingInput: return "\(t)  ⏸ waiting for input"
    case .turnDone: return "\(t)  ✓ turn finished"
    case let .turnFailed(err): return "\(t)  ✗ turn failed" + (err.map { ": \($0)" } ?? "")
    case let .ended(reason): return "\(t)  ■ ended" + (reason.map { " (\($0))" } ?? "")
    }
}
