import Foundation

// Agent-agnostic model. Adapters (see ClaudeCode/) turn agent-specific payloads
// into `AgentEvent`s; `SessionStore` folds them into per-session state.
// Everything here is a fact received from the agent — never inferred from terminal text.

public enum ToolKind: Equatable, Sendable {
    case edit       // changes things: edit/write files, run commands
    case research   // reads things: files, search, web
    case delegate   // hands work to a subagent
    case other
}

public enum AgentActivity: Equatable, Sendable {
    case idle                       // started / ready for a prompt
    case thinking                   // prompt received, between tools
    case tool(String, ToolKind)     // a tool is running
    case waitingApproval(String?)   // permission dialog shown (tool name if known)
    case waitingInput               // agent waits for the user (idle prompt, question dialog)
    case done                       // turn finished
    case error(String?)             // turn failed (API error etc.)
    case ended                      // session ended / process exited

    /// Short status caption. Only ever derived from received events.
    public var caption: String {
        switch self {
        case .idle: return "Ready"
        case .thinking: return "Thinking"
        case let .tool(name, kind):
            return kind == .delegate ? "Delegating" : "Using \(Self.shortToolName(name))"
        case let .waitingApproval(tool):
            return tool.map { "Needs approval: \(Self.shortToolName($0))" } ?? "Needs approval"
        case .waitingInput: return "Waiting for input"
        case .done: return "Done"
        case let .error(e): return e.map { "Error: \($0)" } ?? "Error"
        case .ended: return "Ended"
        }
    }

    /// `mcp__server__tool` → `tool`
    public static func shortToolName(_ name: String) -> String {
        if name.hasPrefix("mcp__"), let last = name.components(separatedBy: "__").last, !last.isEmpty {
            return last
        }
        return name
    }

    /// Executing its turn (vs. inactive: idle/done/waiting/error/ended).
    public var isActive: Bool {
        switch self {
        case .thinking, .tool: return true
        default: return false
        }
    }
}

public struct AgentEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case sessionStart(source: String?)
        case sessionEnd(reason: String?)
        case promptSubmitted
        /// `status` is a short human label built from the received tool input ("Reading foo.swift").
        /// `summary` is a compact rendering of the received tool input (command, path, pattern…).
        case toolStarted(id: String?, tool: String, kind: ToolKind, status: String, summary: String? = nil)
        case toolFinished(id: String?, tool: String, failed: Bool, durationMs: Int? = nil, error: String? = nil)
        case needsApproval(tool: String?)
        case needsInput
        case turnFinished
        case turnFailed(error: String?)
        case subagentStarted
        case subagentStopped(transcriptPath: String? = nil)
    }

    public var sessionID: String
    public var paneID: String
    public var pid: Int32
    public var cwd: String?
    /// Set when the event fired inside a subagent (or for subagent start/stop).
    public var agentID: String?
    public var agentType: String?
    public var kind: Kind

    public init(sessionID: String, paneID: String, pid: Int32, cwd: String? = nil,
                agentID: String? = nil, agentType: String? = nil, kind: Kind) {
        self.sessionID = sessionID
        self.paneID = paneID
        self.pid = pid
        self.cwd = cwd
        self.agentID = agentID
        self.agentType = agentType
        self.kind = kind
    }
}

/// One line of an agent's activity log, built only from received hook events.
public struct LogEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case started(String?)      // session start (source) / subagent start
        case prompt                // a prompt was submitted (its text is not kept)
        case tool                  // tool call; see tool/summary/outcome
        case permission(String?)   // permission dialog (tool)
        case waitingInput
        case turnDone
        case turnFailed(String?)
        case ended(String?)        // session end (reason) / subagent stop
    }

    public enum Outcome: Equatable, Sendable {
        case none, running, ok, failed(String?)
    }

    public var time: Date
    public var kind: Kind
    public var tool: String?
    public var summary: String?
    public var toolID: String?
    public var outcome: Outcome = .none
    public var durationMs: Int?
    public var finishedAt: Date?
}

/// Bounded, append-only (tool entries are completed in place).
public struct ActivityLog: Equatable, Sendable {
    public static let capacity = 300
    public private(set) var entries: [LogEntry] = []
    /// Increments on every change, so views can skip redundant redraws.
    public private(set) var revision = 0

    public init() {}

    mutating func append(_ e: LogEntry) {
        entries.append(e)
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        revision += 1
    }

    mutating func finishTool(id: String?, tool: String, failed: Bool, error: String?, durationMs: Int?, now: Date) {
        guard let i = entries.lastIndex(where: { $0.kind == .tool && $0.outcome == .running && ($0.toolID == id || (id == nil && $0.tool == tool)) })
        else { return }
        entries[i].outcome = failed ? .failed(error) : .ok
        entries[i].finishedAt = now
        entries[i].durationMs = durationMs ?? Int(now.timeIntervalSince(entries[i].time) * 1000)
        revision += 1
    }
}

public struct RunningTool: Equatable, Sendable {
    public var id: String
    public var name: String
    public var kind: ToolKind
    public var status: String
}

public struct Subagent: Equatable, Sendable {
    public var id: String
    public var type: String
    /// tool_use_id of the parent's Agent/Task call that spawned it, when it could be matched.
    public var parentToolID: String?
    public var activity: AgentActivity
    public var runningTools: [RunningTool] = []
    public var log = ActivityLog()
    public var startedAt: Date?
    /// Set on SubagentStop. Finished subagents stay listed (with their log) until the session goes.
    public var endedAt: Date?
    public var transcriptPath: String?

    public var isEnded: Bool { endedAt != nil }
}

public struct AgentSession: Equatable, Sendable {
    public var id: String
    public var paneID: String
    public var pid: Int32
    public var cwd: String?
    public var activity: AgentActivity
    public var runningTools: [RunningTool] = []
    public var subagents: [Subagent] = []
    /// Agent/Task tool calls whose subagent has not reported SubagentStart yet (FIFO).
    public var pendingDelegations: [String] = []
    public var endedAt: Date?
    public var lastError: String?
    public var log = ActivityLog()

    public var isEnded: Bool { endedAt != nil }
    public var liveSubagents: [Subagent] { subagents.filter { !$0.isEnded } }

    /// Label for the character: project directory basename.
    public var name: String {
        guard let cwd, !cwd.isEmpty else { return "claude" }
        let base = (cwd as NSString).lastPathComponent
        return base.isEmpty ? cwd : base
    }
}

public struct SessionStore: Sendable {
    public private(set) var sessions: [String: AgentSession] = [:]
    /// Creation order, for stable seating.
    public private(set) var order: [String] = []
    private var toolSeq = 0

    public init() {}

    public var orderedSessions: [AgentSession] { order.compactMap { sessions[$0] } }

    /// Applies one event. `isAlive` reports whether a pid is still running.
    /// Returns false when the event was ignored.
    @discardableResult
    public mutating func apply(_ e: AgentEvent, now: Date = Date(), isAlive: (Int32) -> Bool = { _ in true }) -> Bool {
        guard !e.sessionID.isEmpty else { return false }

        if var s = sessions[e.sessionID] {
            if s.isEnded {
                // Late async hooks of an ended session are ignored; only real new activity revives it.
                switch e.kind {
                case .sessionStart, .promptSubmitted: s.endedAt = nil
                default: return false
                }
            }
            if e.pid != 0 { s.pid = e.pid }
            if let cwd = e.cwd, !cwd.isEmpty { s.cwd = cwd }
            update(&s, with: e, now: now)
            sessions[e.sessionID] = s
            return true
        }

        if case .sessionEnd = e.kind { return false }  // nothing to show for an unknown, ending session

        // A new session on a pane supersedes that pane's previous live session when it is the
        // same process (/clear) or the old process is gone. A different live process (e.g. a
        // nested `claude -p`) keeps its own session.
        for id in order {
            guard var old = sessions[id], old.paneID == e.paneID, !old.isEnded else { continue }
            if old.pid == 0 || e.pid == 0 || old.pid == e.pid || !isAlive(old.pid) {
                Self.end(&old, now: now)
                sessions[id] = old
            }
        }

        var s = AgentSession(id: e.sessionID, paneID: e.paneID, pid: e.pid, cwd: e.cwd, activity: .idle)
        update(&s, with: e, now: now)
        sessions[e.sessionID] = s
        order.append(e.sessionID)
        return true
    }

    /// Marks a session ended (process exit, pane closed). Returns false if already ended/unknown.
    @discardableResult
    public mutating func end(sessionID: String, now: Date = Date()) -> Bool {
        guard var s = sessions[sessionID], !s.isEnded else { return false }
        Self.end(&s, now: now)
        sessions[sessionID] = s
        return true
    }

    /// Ends every live session of a pane. Returns the ended ids.
    @discardableResult
    public mutating func endSessions(inPane paneID: String, now: Date = Date()) -> [String] {
        let ids = order.filter { sessions[$0]?.paneID == paneID && sessions[$0]?.isEnded == false }
        for id in ids { end(sessionID: id, now: now) }
        return ids
    }

    public mutating func remove(sessionID: String) {
        sessions[sessionID] = nil
        order.removeAll { $0 == sessionID }
    }

    // MARK: - Transitions

    private static func end(_ s: inout AgentSession, now: Date, reason: String? = nil) {
        s.activity = .ended
        s.runningTools = []
        for i in s.subagents.indices where !s.subagents[i].isEnded {
            s.subagents[i].endedAt = now
            s.subagents[i].activity = .ended
            s.subagents[i].runningTools = []
        }
        s.pendingDelegations = []
        s.endedAt = now
        s.log.append(LogEntry(time: now, kind: .ended(reason)))
    }

    private mutating func toolID(_ id: String?) -> String {
        if let id, !id.isEmpty { return id }
        toolSeq += 1
        return "tool-\(toolSeq)"
    }

    private mutating func update(_ s: inout AgentSession, with e: AgentEvent, now: Date) {
        if let agentID = e.agentID, !agentID.isEmpty {
            updateSubagent(&s, id: agentID, type: e.agentType, kind: e.kind, now: now)
            return
        }
        switch e.kind {
        case let .sessionStart(source):
            s.activity = .idle
            s.runningTools = []
            s.log.append(LogEntry(time: now, kind: .started(source)))
        case let .sessionEnd(reason):
            Self.end(&s, now: now, reason: reason)
        case .promptSubmitted:
            s.activity = .thinking
            s.runningTools = []
            s.lastError = nil
            s.log.append(LogEntry(time: now, kind: .prompt))
        case let .toolStarted(id, tool, kind, status, summary):
            let tid = toolID(id)
            s.runningTools.removeAll { $0.id == tid }
            s.runningTools.append(RunningTool(id: tid, name: tool, kind: kind, status: status))
            if kind == .delegate { s.pendingDelegations.append(tid) }
            s.activity = .tool(tool, kind)
            s.log.append(LogEntry(time: now, kind: .tool, tool: tool, summary: summary, toolID: tid, outcome: .running))
        case let .toolFinished(id, tool, failed, duration, error):
            if let i = s.runningTools.lastIndex(where: { $0.id == id || (id == nil && $0.name == tool) }) {
                let removed = s.runningTools.remove(at: i)
                s.pendingDelegations.removeAll { $0 == removed.id }
            }
            if let last = s.runningTools.last {
                s.activity = .tool(last.name, last.kind)
            } else {
                s.activity = .thinking
            }
            s.log.finishTool(id: id, tool: tool, failed: failed, error: error, durationMs: duration, now: now)
        case let .needsApproval(tool):
            // Notification(permission_prompt) carries no tool; keep the one PermissionRequest gave.
            if tool == nil, case .waitingApproval = s.activity { return }
            s.activity = .waitingApproval(tool)
            s.log.append(LogEntry(time: now, kind: .permission(tool), tool: tool))
        case .needsInput:
            s.activity = .waitingInput
            s.log.append(LogEntry(time: now, kind: .waitingInput))
        case .turnFinished:
            s.activity = .done
            s.runningTools = []
            s.pendingDelegations = []
            s.log.append(LogEntry(time: now, kind: .turnDone))
        case let .turnFailed(error):
            s.activity = .error(error)
            s.lastError = error
            s.runningTools = []
            s.pendingDelegations = []
            s.log.append(LogEntry(time: now, kind: .turnFailed(error)))
        case .subagentStarted, .subagentStopped:
            break  // only meaningful with an agent id
        }
    }

    private mutating func updateSubagent(_ s: inout AgentSession, id: String, type: String?, kind: AgentEvent.Kind, now: Date) {
        var index = s.subagents.firstIndex { $0.id == id }
        if index == nil {
            if case .subagentStopped = kind { return }  // never saw it running: nothing to show
            // Match it to the oldest Agent/Task call still waiting for its subagent.
            let parent = s.pendingDelegations.isEmpty ? nil : s.pendingDelegations.removeFirst()
            var sub = Subagent(id: id, type: type ?? "agent", parentToolID: parent, activity: .thinking)
            sub.startedAt = now
            sub.log.append(LogEntry(time: now, kind: .started(nil)))
            s.subagents.append(sub)
            index = s.subagents.count - 1
        }
        guard let i = index else { return }
        if s.subagents[i].isEnded {
            guard case .subagentStarted = kind else { return }  // late events of a stopped subagent
            s.subagents[i].endedAt = nil
        }
        if let type, !type.isEmpty { s.subagents[i].type = type }
        switch kind {
        case .subagentStarted, .promptSubmitted, .sessionStart:
            s.subagents[i].activity = .thinking
        case let .subagentStopped(path):
            s.subagents[i].activity = .ended
            s.subagents[i].runningTools = []
            s.subagents[i].endedAt = now
            s.subagents[i].transcriptPath = path
            s.subagents[i].log.append(LogEntry(time: now, kind: .ended(nil)))
        case let .toolStarted(tid, tool, tkind, status, summary):
            let t = toolID(tid)
            s.subagents[i].runningTools.removeAll { $0.id == t }
            s.subagents[i].runningTools.append(RunningTool(id: t, name: tool, kind: tkind, status: status))
            s.subagents[i].activity = .tool(tool, tkind)
            s.subagents[i].log.append(LogEntry(time: now, kind: .tool, tool: tool, summary: summary, toolID: t, outcome: .running))
        case let .toolFinished(tid, tool, failed, duration, error):
            if let j = s.subagents[i].runningTools.lastIndex(where: { $0.id == tid || (tid == nil && $0.name == tool) }) {
                s.subagents[i].runningTools.remove(at: j)
            }
            if let last = s.subagents[i].runningTools.last {
                s.subagents[i].activity = .tool(last.name, last.kind)
            } else {
                s.subagents[i].activity = .thinking
            }
            s.subagents[i].log.finishTool(id: tid, tool: tool, failed: failed, error: error, durationMs: duration, now: now)
        case let .needsApproval(tool):
            s.subagents[i].activity = .waitingApproval(tool)
            s.subagents[i].log.append(LogEntry(time: now, kind: .permission(tool), tool: tool))
        case .needsInput:
            s.subagents[i].activity = .waitingInput
            s.subagents[i].log.append(LogEntry(time: now, kind: .waitingInput))
        case .turnFinished:
            s.subagents[i].activity = .done
            s.subagents[i].runningTools = []
        case let .turnFailed(error):
            s.subagents[i].activity = .error(error)
            s.subagents[i].runningTools = []
            s.subagents[i].log.append(LogEntry(time: now, kind: .turnFailed(error)))
        case .sessionEnd:
            break
        }
    }
}
