import Foundation

/// Plays Pixel Agents' host ("adapter") role: turns our session model into the web UI's
/// ServerMessages (core/src/messages.ts of pixel-agents), by diffing against what was already sent.
/// Pure logic; the app owns the WKWebView and delivers the messages.
///
/// Mapping:
/// - session → character with a stable numeric id; directoryName = project dir basename
/// - running tools → agentToolStart / agentToolDone (status text built from the received tool input)
/// - active (thinking/tool) vs inactive → agentStatus active / waiting (+agentToolsClear at turn end)
/// - permission dialog → agentToolPermission / agentToolPermissionClear
/// - subagent → keyed by the parent's Agent/Task tool_use_id when SubagentStart could be matched to
///   one (the web UI spawns the helper character on that agentToolStart), else by "agent:<agent_id>"
///   (the UI creates it lazily on the first subagentToolStart); its tools → subagentToolStart/Done;
///   SubagentStop → subagentClear
/// - session end → inactive look for `endedLinger` seconds, then agentClosed
public struct PixelAgentsBridge {
    public typealias Message = [String: Any]

    public static let readingTools = ClaudeHookAdapter.readingTools
    public static let subagentToolNames = ClaudeHookAdapter.subagentTools
    /// How long an ended session's character stays (in its inactive look) before it despawns.
    public static let endedLinger: TimeInterval = 20

    struct SubSent {
        var tools: Set<String> = []
        var permission = false
    }

    struct Sent {
        var tools: [String: String] = [:]   // toolId → status
        var delegateTools: Set<String> = []
        var status: String?                 // "active" | "waiting" | nil (never sent)
        var permission = false
        var subs: [String: SubSent] = [:]   // parentToolId → state
    }

    private var ids: [String: Int] = [:]
    private var nextID = 1
    private var sent: [String: Sent] = [:]

    /// Mirror of the UI's helper-character ids. The UI numbers helpers -1, -2, … in the order it
    /// creates them (on agentToolStart of a subagent tool, or lazily on subagentToolStart, which
    /// marks them background) and never reuses an id; agentToolsClear removes non-background ones.
    /// Replaying that rule on what we send tells us which subagent a clicked helper is.
    private var uiSubs: [String: (id: Int, agent: Int, parentToolID: String, background: Bool)] = [:]
    private var nextSub = -1

    public init() {}

    /// The web content was (re)loaded: everything must be sent again.
    public mutating func reset() {
        sent = [:]
        uiSubs = [:]
        nextSub = -1
    }

    /// The session and parent tool id of a helper character (negative id), if it is one we created.
    public func subagent(forCharacter id: Int) -> (sessionID: String, parentToolID: String)? {
        guard let e = uiSubs.values.first(where: { $0.id == id }), let sid = sessionID(forAgent: e.agent) else { return nil }
        return (sid, e.parentToolID)
    }

    private mutating func mirror(_ m: Message) {
        guard let type = m["type"] as? String, let aid = m["id"] as? Int else { return }
        let key = { (p: String) in "\(aid)|\(p)" }
        switch type {
        case "agentToolStart":
            if let name = m["toolName"] as? String, Self.subagentToolNames.contains(name),
               let tid = m["toolId"] as? String, uiSubs[key(tid)] == nil {
                uiSubs[key(tid)] = (nextSub, aid, tid, false)
                nextSub -= 1
            }
        case "subagentToolStart":
            if let p = m["parentToolId"] as? String, uiSubs[key(p)] == nil {
                uiSubs[key(p)] = (nextSub, aid, p, true)
                nextSub -= 1
            }
        case "subagentClear":
            if let p = m["parentToolId"] as? String { uiSubs[key(p)] = nil }
        case "agentToolsClear":
            uiSubs = uiSubs.filter { $0.value.agent != aid || $0.value.background }
        case "agentClosed":
            uiSubs = uiSubs.filter { $0.value.agent != aid }
        default:
            break
        }
    }

    public func numericID(for sessionID: String) -> Int? { ids[sessionID] }

    public func sessionID(forAgent id: Int) -> String? {
        ids.first { $0.value == id }?.key
    }

    /// Messages that bring the UI from what it was last sent to `sessions`.
    public mutating func sync(_ sessions: [AgentSession], now: Date = Date()) -> [Message] {
        var out: [Message] = []
        let present = Set(sessions.map(\.id))
        for sid in sent.keys where !present.contains(sid) {
            out.append(["type": "agentClosed", "id": id(sid)])
            sent[sid] = nil
        }
        for s in sessions {
            if let ended = s.endedAt, now.timeIntervalSince(ended) >= Self.endedLinger {
                if sent[s.id] != nil {
                    out.append(["type": "agentClosed", "id": id(s.id)])
                    sent[s.id] = nil
                }
                continue
            }
            out += sync(session: s)
        }
        out.forEach { mirror($0) }
        return out
    }

    private mutating func id(_ sid: String) -> Int {
        if let i = ids[sid] { return i }
        let i = nextID
        nextID += 1
        ids[sid] = i
        return i
    }

    private mutating func sync(session s: AgentSession) -> [Message] {
        let aid = id(s.id)
        var out: [Message] = []
        var st = sent[s.id] ?? {
            out.append(["type": "agentCreated", "id": aid, "directoryName": s.name])
            return Sent()
        }()

        // A permission request happens mid-turn, so it keeps the active look (plus the bubble).
        let wantStatus: String? = s.activity.isActive || s.activity.isApproval
            ? "active" : (s.activity == .idle ? nil : "waiting")

        // Turn ended: clear the tool rows (and with them the helpers of foreground subtasks).
        if wantStatus == "waiting", st.status != "waiting", !st.tools.isEmpty || !st.subs.isEmpty {
            out.append(["type": "agentToolsClear", "id": aid])
            st.tools = [:]
            st.delegateTools = []
            st.subs = [:]
        }

        // Main-agent tools.
        let wanted = Dictionary(s.runningTools.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for (tid, _) in st.tools where wanted[tid] == nil {
            out.append(["type": "agentToolDone", "id": aid, "toolId": tid])
            st.tools[tid] = nil
            // A finished Agent/Task call whose subagent is gone (or was never matched): drop its helper.
            if st.delegateTools.remove(tid) != nil, !s.liveSubagents.contains(where: { $0.parentToolID == tid }) {
                out.append(["type": "subagentClear", "id": aid, "parentToolId": tid])
                st.subs[tid] = nil
            }
        }
        for t in s.runningTools where st.tools[t.id] == nil {
            out.append(["type": "agentToolStart", "id": aid, "toolId": t.id, "status": t.status, "toolName": t.name])
            st.tools[t.id] = t.status
            if t.kind == .delegate { st.delegateTools.insert(t.id) }
        }

        // Subagents.
        var wantedSubs: Set<String> = []
        for sub in s.liveSubagents {
            let parent = sub.parentToolID ?? "agent:\(sub.id)"
            wantedSubs.insert(parent)
            var ss = st.subs[parent] ?? SubSent()
            let subWanted = Set(sub.runningTools.map(\.id))
            for tid in ss.tools where !subWanted.contains(tid) {
                out.append(["type": "subagentToolDone", "id": aid, "parentToolId": parent, "toolId": tid])
                ss.tools.remove(tid)
            }
            for t in sub.runningTools where !ss.tools.contains(t.id) {
                out.append(["type": "subagentToolStart", "id": aid, "parentToolId": parent, "toolId": t.id, "status": t.status])
                ss.tools.insert(t.id)
            }
            if sub.activity.isApproval, !ss.permission {
                out.append(["type": "subagentToolPermission", "id": aid, "parentToolId": parent])
                ss.permission = true
            }
            st.subs[parent] = ss
        }
        for parent in st.subs.keys where !wantedSubs.contains(parent) && !st.delegateTools.contains(parent) {
            out.append(["type": "subagentClear", "id": aid, "parentToolId": parent])
            st.subs[parent] = nil
        }

        // Permission bubble (main agent; clearing also clears the helpers' bubbles).
        let wantPermission = s.activity.isApproval
        let anySubPermission = st.subs.values.contains { $0.permission }
        let subStillWaiting = s.liveSubagents.contains { $0.activity.isApproval }
        if wantPermission, !st.permission {
            out.append(["type": "agentToolPermission", "id": aid])
            st.permission = true
        } else if !wantPermission, st.permission || (anySubPermission && !subStillWaiting) {
            out.append(["type": "agentToolPermissionClear", "id": aid])
            st.permission = false
            for k in st.subs.keys { st.subs[k]?.permission = false }
        }

        if let wantStatus, wantStatus != st.status {
            var m: Message = ["type": "agentStatus", "id": aid, "status": wantStatus]
            if s.activity == .waitingInput { m["awaitingInput"] = true }
            out.append(m)
            st.status = wantStatus
        }
        sent[s.id] = st
        return out
    }
}

extension AgentActivity {
    var isApproval: Bool {
        if case .waitingApproval = self { return true }
        return false
    }
}
