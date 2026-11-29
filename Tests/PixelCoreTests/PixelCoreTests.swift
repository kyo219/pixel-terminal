import Foundation
import XCTest
@testable import PixelCore

final class HookAdapterTests: XCTestCase {
    func msg(_ hook: [String: Any], pane: String = "P1", pid: Int = 42) -> Data {
        try! JSONSerialization.data(withJSONObject: ["v": 1, "pane": pane, "pid": pid, "hook": hook])
    }

    func testPreToolUseBash() {
        let e = ClaudeHookAdapter.parse(message: msg([
            "session_id": "s1", "hook_event_name": "PreToolUse", "cwd": "/a/proj",
            "tool_name": "Bash", "tool_use_id": "toolu_1",
            "tool_input": ["command": "npm test", "description": "Run tests"],
        ]))
        XCTAssertEqual(e?.sessionID, "s1")
        XCTAssertEqual(e?.paneID, "P1")
        XCTAssertEqual(e?.pid, 42)
        XCTAssertEqual(e?.kind, .toolStarted(id: "toolu_1", tool: "Bash", kind: .edit, status: "Running: Run tests", summary: "npm test"))
    }

    func testToolKinds() {
        XCTAssertEqual(ClaudeHookAdapter.toolKind("Read"), .research)
        XCTAssertEqual(ClaudeHookAdapter.toolKind("Grep"), .research)
        XCTAssertEqual(ClaudeHookAdapter.toolKind("Edit"), .edit)
        XCTAssertEqual(ClaudeHookAdapter.toolKind("Agent"), .delegate)
        XCTAssertEqual(ClaudeHookAdapter.toolKind("mcp__x__y"), .other)
    }

    func testNotificationMapping() {
        func n(_ t: String) -> AgentEvent.Kind? {
            ClaudeHookAdapter.parse(message: msg(["session_id": "s", "hook_event_name": "Notification", "notification_type": t]))?.kind
        }
        XCTAssertEqual(n("permission_prompt"), .needsApproval(tool: nil))
        XCTAssertEqual(n("idle_prompt"), .needsInput)
        XCTAssertEqual(n("elicitation_dialog"), .needsInput)
        XCTAssertNil(n("auth_success"))
    }

    func testRejectsGarbage() {
        XCTAssertNil(ClaudeHookAdapter.parse(message: Data("nope".utf8)))
        XCTAssertNil(ClaudeHookAdapter.parse(message: msg(["hook_event_name": "Stop"])))  // no session
        XCTAssertNil(ClaudeHookAdapter.parse(message: msg(["session_id": "s", "hook_event_name": "Whatever"])))
    }

    func testTruncatedPayload() {
        let head = #"{"session_id":"s9","transcript_path":"/x","cwd":"/a/b","hook_event_name":"PostToolUse","tool_name":"Read","tool_use_id":"toolu_9","tool_response":{"content":"aaaa"#
        let data = try! JSONSerialization.data(withJSONObject: ["v": 1, "pane": "P", "pid": 0, "hook": NSNull(), "hook_head": head])
        let e = ClaudeHookAdapter.parse(message: data)
        XCTAssertEqual(e?.sessionID, "s9")
        XCTAssertEqual(e?.kind, .toolFinished(id: "toolu_9", tool: "Read", failed: false))
    }

    func testSubagentFields() {
        let e = ClaudeHookAdapter.parse(message: msg(["session_id": "s", "hook_event_name": "SubagentStart", "agent_id": "a1", "agent_type": "Explore"]))
        XCTAssertEqual(e?.agentID, "a1")
        XCTAssertEqual(e?.agentType, "Explore")
        XCTAssertEqual(e?.kind, .subagentStarted)
    }
}

final class SessionStoreTests: XCTestCase {
    func ev(_ kind: AgentEvent.Kind, s: String = "s1", pane: String = "P1", pid: Int32 = 10, agent: String? = nil) -> AgentEvent {
        AgentEvent(sessionID: s, paneID: pane, pid: pid, cwd: "/w/proj", agentID: agent, agentType: agent == nil ? nil : "Explore", kind: kind)
    }

    func testLifecycle() {
        var st = SessionStore()
        st.apply(ev(.sessionStart(source: "startup")))
        XCTAssertEqual(st.sessions["s1"]?.activity, .idle)
        XCTAssertEqual(st.sessions["s1"]?.name, "proj")
        st.apply(ev(.promptSubmitted))
        XCTAssertEqual(st.sessions["s1"]?.activity, .thinking)
        st.apply(ev(.toolStarted(id: "t1", tool: "Read", kind: .research, status: "Reading a")))
        XCTAssertEqual(st.sessions["s1"]?.activity, .tool("Read", .research))
        st.apply(ev(.needsApproval(tool: "Read")))
        st.apply(ev(.needsApproval(tool: nil)))  // late Notification keeps the tool
        XCTAssertEqual(st.sessions["s1"]?.activity, .waitingApproval("Read"))
        st.apply(ev(.toolFinished(id: "t1", tool: "Read", failed: false)))
        XCTAssertEqual(st.sessions["s1"]?.activity, .thinking)
        st.apply(ev(.turnFinished))
        XCTAssertEqual(st.sessions["s1"]?.activity, .done)
        st.apply(ev(.sessionEnd(reason: "prompt_input_exit")))
        XCTAssertEqual(st.sessions["s1"]?.activity, .ended)
        XCTAssertTrue(st.sessions["s1"]!.isEnded)
    }

    func testParallelTools() {
        var st = SessionStore()
        st.apply(ev(.toolStarted(id: "a", tool: "Read", kind: .research, status: "")))
        st.apply(ev(.toolStarted(id: "b", tool: "Bash", kind: .edit, status: "")))
        st.apply(ev(.toolFinished(id: "b", tool: "Bash", failed: false)))
        XCTAssertEqual(st.sessions["s1"]?.activity, .tool("Read", .research))
        XCTAssertEqual(st.sessions["s1"]?.runningTools.map(\.id), ["a"])
    }

    func testLazyCreateAndIgnoreUnknownEnd() {
        var st = SessionStore()
        XCTAssertFalse(st.apply(ev(.sessionEnd(reason: nil))))
        XCTAssertTrue(st.sessions.isEmpty)
        st.apply(ev(.toolStarted(id: "t", tool: "Edit", kind: .edit, status: "")))  // app started mid-session
        XCTAssertEqual(st.sessions["s1"]?.activity, .tool("Edit", .edit))
    }

    func testLateEventsAfterEndIgnoredButPromptRevives() {
        var st = SessionStore()
        st.apply(ev(.promptSubmitted))
        st.end(sessionID: "s1")
        XCTAssertFalse(st.apply(ev(.turnFinished)))
        XCTAssertEqual(st.sessions["s1"]?.activity, .ended)
        XCTAssertTrue(st.apply(ev(.sessionStart(source: "resume"))))
        XCTAssertEqual(st.sessions["s1"]?.activity, .idle)
        XCTAssertFalse(st.sessions["s1"]!.isEnded)
    }

    func testNewSessionOnSamePaneEndsOld() {
        var st = SessionStore()
        st.apply(ev(.sessionStart(source: "startup"), s: "old", pid: 10))
        st.apply(ev(.sessionStart(source: "clear"), s: "new", pid: 10))  // /clear: same process
        XCTAssertEqual(st.sessions["old"]?.activity, .ended)
        XCTAssertEqual(st.sessions["new"]?.activity, .idle)
        XCTAssertEqual(st.order, ["old", "new"])
    }

    func testNestedLiveProcessKeepsParentSession() {
        var st = SessionStore()
        st.apply(ev(.promptSubmitted, s: "outer", pid: 10))
        st.apply(ev(.sessionStart(source: "startup"), s: "inner", pid: 11), isAlive: { $0 == 10 })
        XCTAssertEqual(st.sessions["outer"]?.activity, .thinking)
        // …but a dead previous process is superseded.
        st.apply(ev(.sessionStart(source: "startup"), s: "third", pid: 12), isAlive: { _ in false })
        XCTAssertEqual(st.sessions["outer"]?.activity, .ended)
    }

    func testOtherPaneUntouched() {
        var st = SessionStore()
        st.apply(ev(.promptSubmitted, s: "a", pane: "P1"))
        st.apply(ev(.promptSubmitted, s: "b", pane: "P2"))
        XCTAssertEqual(st.sessions["a"]?.activity, .thinking)
        XCTAssertEqual(st.endSessions(inPane: "P2"), ["b"])
        XCTAssertEqual(st.sessions["a"]?.activity, .thinking)
    }

    func testSubagents() {
        var st = SessionStore()
        st.apply(ev(.toolStarted(id: "toolu_A", tool: "Agent", kind: .delegate, status: "Subtask: x")))
        st.apply(ev(.subagentStarted, agent: "ag1"))
        XCTAssertEqual(st.sessions["s1"]?.subagents.first?.parentToolID, "toolu_A")
        XCTAssertEqual(st.sessions["s1"]?.subagents.first?.type, "Explore")
        st.apply(ev(.toolStarted(id: "t2", tool: "Grep", kind: .research, status: "Searching code"), agent: "ag1"))
        XCTAssertEqual(st.sessions["s1"]?.subagents.first?.activity, .tool("Grep", .research))
        XCTAssertEqual(st.sessions["s1"]?.activity, .tool("Agent", .delegate), "parent state untouched by subagent tools")
        // Unknown subagent (app started late) is created lazily without a parent tool.
        st.apply(ev(.toolStarted(id: "t3", tool: "Read", kind: .research, status: ""), agent: "ag2"))
        XCTAssertNil(st.sessions["s1"]?.subagents.last?.parentToolID)
        st.apply(ev(.subagentStopped(transcriptPath: "/t/ag1.jsonl"), agent: "ag1"))
        XCTAssertEqual(st.sessions["s1"]?.liveSubagents.map(\.id), ["ag2"])
        // A stopped subagent stays listed with its log (for its activity view).
        let ag1 = st.sessions["s1"]!.subagents.first { $0.id == "ag1" }!
        XCTAssertTrue(ag1.isEnded)
        XCTAssertEqual(ag1.transcriptPath, "/t/ag1.jsonl")
        XCTAssertEqual(ag1.log.entries.map(\.kind), [.started(nil), .tool, .ended(nil)])
        st.apply(ev(.toolStarted(id: "late", tool: "Read", kind: .research, status: ""), agent: "ag1"))
        XCTAssertEqual(st.sessions["s1"]!.subagents.first { $0.id == "ag1" }!.log.entries.count, 3, "late events ignored")
        st.end(sessionID: "s1")
        XCTAssertTrue(st.sessions["s1"]!.liveSubagents.isEmpty)
    }

    func testActivityLog() {
        var st = SessionStore()
        let t0 = Date(timeIntervalSince1970: 1000)
        st.apply(ev(.sessionStart(source: "startup")), now: t0)
        st.apply(ev(.promptSubmitted), now: t0)
        st.apply(ev(.toolStarted(id: "t1", tool: "Bash", kind: .edit, status: "Running: ls", summary: "ls -la")), now: t0)
        st.apply(ev(.toolFinished(id: "t1", tool: "Bash", failed: false)), now: t0.addingTimeInterval(1.5))
        st.apply(ev(.toolStarted(id: "t2", tool: "Read", kind: .research, status: "", summary: "/a/b")), now: t0)
        st.apply(ev(.toolFinished(id: "t2", tool: "Read", failed: true, durationMs: 42, error: "nope")), now: t0)
        st.apply(ev(.needsApproval(tool: "Bash")), now: t0)
        st.apply(ev(.turnFinished), now: t0)
        let log = st.sessions["s1"]!.log.entries
        XCTAssertEqual(log.map(\.kind), [.started("startup"), .prompt, .tool, .tool, .permission("Bash"), .turnDone])
        XCTAssertEqual(log[2].summary, "ls -la")
        XCTAssertEqual(log[2].outcome, .ok)
        XCTAssertEqual(log[2].durationMs, 1500, "measured when the hook reports none")
        XCTAssertEqual(log[3].outcome, .failed("nope"))
        XCTAssertEqual(log[3].durationMs, 42)
    }

    func testLogIsBounded() {
        var st = SessionStore()
        for i in 0..<(ActivityLog.capacity + 50) {
            st.apply(ev(.toolStarted(id: "t\(i)", tool: "Read", kind: .research, status: "")))
        }
        XCTAssertEqual(st.sessions["s1"]!.log.entries.count, ActivityLog.capacity)
        XCTAssertEqual(st.sessions["s1"]!.log.entries.last?.toolID, "t\(ActivityLog.capacity + 49)")
    }

    func testCaptions() {
        XCTAssertEqual(AgentActivity.tool("Bash", .edit).caption, "Using Bash")
        XCTAssertEqual(AgentActivity.waitingApproval("mcp__gh__create_pr").caption, "Needs approval: create_pr")
        XCTAssertEqual(AgentActivity.done.caption, "Done")
    }
}

final class SettingsInstallerTests: XCTestCase {
    let helper = "/Users/x/Library/Application Support/PixelTerminal/bin/pixel-hook"

    func testInstallPreservesAndIsIdempotent() throws {
        let user: [String: Any] = [
            "model": "opus",
            "permissions": ["allow": ["Bash(ls)"]],
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "/usr/local/bin/guard"]]]]],
        ]
        let once = try ClaudeSettingsInstaller.install(into: user, helperPath: helper)
        let twice = try ClaudeSettingsInstaller.install(into: once, helperPath: helper)
        XCTAssertTrue(NSDictionary(dictionary: once).isEqual(to: twice))
        XCTAssertEqual(once["model"] as? String, "opus")
        let hooks = once["hooks"] as! [String: Any]
        XCTAssertEqual(Set(hooks.keys), Set(ClaudeSettingsInstaller.events))
        let pre = hooks["PreToolUse"] as! [[String: Any]]
        XCTAssertEqual(pre.count, 2)
        XCTAssertEqual(pre[0]["matcher"] as? String, "Bash")
        XCTAssertEqual(ClaudeSettingsInstaller.status(of: once, helperPath: helper), .installed)
        XCTAssertEqual(ClaudeSettingsInstaller.status(of: user, helperPath: helper), .notInstalled)

        let end = (hooks["SessionEnd"] as! [[String: Any]])[0]["hooks"] as! [[String: Any]]
        XCTAssertNil(end[0]["async"], "SessionEnd must be synchronous")
        let stop = (hooks["Stop"] as! [[String: Any]])[0]["hooks"] as! [[String: Any]]
        XCTAssertEqual(stop[0]["async"] as? Bool, true)
        XCTAssertEqual(stop[0]["command"] as? String, "'\(helper)'")
    }

    func testUninstallRemovesOnlyOurs() throws {
        let user: [String: Any] = [
            "hooks": [
                "Stop": [["hooks": [["type": "command", "command": "say done"]]]],
                "PreToolUse": [["hooks": [
                    ["type": "command", "command": "other"],
                    ["type": "command", "command": "'\(helper)'"],  // ours mixed into a user group
                ]]],
            ],
        ]
        let installed = try ClaudeSettingsInstaller.install(into: user, helperPath: helper)
        let removed = try ClaudeSettingsInstaller.uninstall(from: installed, helperPath: helper)
        let hooks = removed["hooks"] as! [String: Any]
        XCTAssertEqual(Set(hooks.keys), ["Stop", "PreToolUse"])
        XCTAssertEqual(((hooks["PreToolUse"] as! [[String: Any]])[0]["hooks"] as! [Any]).count, 1)
        XCTAssertEqual((hooks["Stop"] as! [Any]).count, 1)

        let onlyOurs = try ClaudeSettingsInstaller.uninstall(from: ClaudeSettingsInstaller.install(into: ["a": 1], helperPath: helper), helperPath: helper)
        XCTAssertNil(onlyOurs["hooks"])
        XCTAssertEqual(onlyOurs["a"] as? Int, 1)
    }

    func testFileRoundTripBackupAndInvalidJSON() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pt-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = ClaudeSettingsInstaller.settingsURL(environment: ["CLAUDE_CONFIG_DIR": dir.path])
        XCTAssertEqual(url.path, dir.appendingPathComponent("settings.json").path)

        // Missing file: created, no backup.
        XCTAssertNil(try ClaudeSettingsInstaller.installFile(url, helperPath: helper))
        XCTAssertEqual(ClaudeSettingsInstaller.fileStatus(url, helperPath: helper), .installed)
        // Unchanged: no write, no backup.
        XCTAssertNil(try ClaudeSettingsInstaller.installFile(url, helperPath: helper))
        // Uninstall: backup made.
        let backup = try ClaudeSettingsInstaller.uninstallFile(url, helperPath: helper)
        XCTAssertNotNil(backup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup!.path))
        XCTAssertEqual(ClaudeSettingsInstaller.fileStatus(url, helperPath: helper), .notInstalled)

        // Invalid JSON: refused, file untouched.
        try Data("{ not json".utf8).write(to: url)
        XCTAssertThrowsError(try ClaudeSettingsInstaller.installFile(url, helperPath: helper))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ not json")
        XCTAssertEqual(ClaudeSettingsInstaller.fileStatus(url, helperPath: helper), .invalidJSON)
    }

    func testSymlinkPreserved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pt-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = dir.appendingPathComponent("real.json")
        try Data(#"{"theme":"dark"}"#.utf8).write(to: real)
        let link = dir.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try ClaudeSettingsInstaller.installFile(link, helperPath: helper)
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(try ClaudeSettingsInstaller.read(real)["theme"] as? String, "dark")
        XCTAssertEqual(ClaudeSettingsInstaller.fileStatus(link, helperPath: helper), .installed)
    }
}

final class PixelAgentsBridgeTests: XCTestCase {
    func ev(_ kind: AgentEvent.Kind, agent: String? = nil) -> AgentEvent {
        AgentEvent(sessionID: "s1", paneID: "P", pid: 1, cwd: "/w/proj", agentID: agent, agentType: agent == nil ? nil : "Explore", kind: kind)
    }
    func types(_ m: [[String: Any]]) -> [String] { m.map { $0["type"] as! String } }

    func testMainFlow() {
        var st = SessionStore(), b = PixelAgentsBridge()
        let t0 = Date()
        st.apply(ev(.sessionStart(source: "startup")), now: t0)
        var m = b.sync(st.orderedSessions, now: t0)
        XCTAssertEqual(types(m), ["agentCreated"])
        XCTAssertEqual(m[0]["directoryName"] as? String, "proj")
        XCTAssertEqual(b.sessionID(forAgent: m[0]["id"] as! Int), "s1")
        XCTAssertTrue(b.sync(st.orderedSessions, now: t0).isEmpty, "no diff, no messages")

        st.apply(ev(.promptSubmitted), now: t0)
        st.apply(ev(.toolStarted(id: "t1", tool: "Bash", kind: .edit, status: "Running: npm test")), now: t0)
        m = b.sync(st.orderedSessions, now: t0)
        XCTAssertEqual(types(m), ["agentToolStart", "agentStatus"])
        XCTAssertEqual(m[0]["status"] as? String, "Running: npm test")
        XCTAssertEqual(m[1]["status"] as? String, "active")

        st.apply(ev(.needsApproval(tool: "Bash")), now: t0)
        XCTAssertEqual(types(b.sync(st.orderedSessions, now: t0)), ["agentToolPermission"])
        st.apply(ev(.toolFinished(id: "t1", tool: "Bash", failed: false)), now: t0)
        XCTAssertEqual(types(b.sync(st.orderedSessions, now: t0)), ["agentToolDone", "agentToolPermissionClear"])
        st.apply(ev(.turnFinished), now: t0)
        m = b.sync(st.orderedSessions, now: t0)
        XCTAssertEqual(types(m), ["agentStatus"])
        XCTAssertEqual(m[0]["status"] as? String, "waiting")

        st.apply(ev(.sessionEnd(reason: "other")), now: t0)
        XCTAssertTrue(b.sync(st.orderedSessions, now: t0).isEmpty, "ended keeps its inactive look while lingering")
        XCTAssertEqual(types(b.sync(st.orderedSessions, now: t0.addingTimeInterval(PixelAgentsBridge.endedLinger + 1))), ["agentClosed"])
    }

    func testTurnEndClearsToolsAndReset() {
        var st = SessionStore(), b = PixelAgentsBridge()
        st.apply(ev(.toolStarted(id: "t1", tool: "Read", kind: .research, status: "Reading a")))
        _ = b.sync(st.orderedSessions)
        st.apply(ev(.turnFinished))
        XCTAssertEqual(types(b.sync(st.orderedSessions)), ["agentToolsClear", "agentStatus"])
        b.reset()  // web view reloaded
        XCTAssertEqual(types(b.sync(st.orderedSessions)), ["agentCreated", "agentStatus"])
    }

    func testSubagentKeyedByParentTool() {
        var st = SessionStore(), b = PixelAgentsBridge()
        st.apply(ev(.toolStarted(id: "toolu_A", tool: "Agent", kind: .delegate, status: "Subtask: x")))
        st.apply(ev(.subagentStarted, agent: "ag1"))
        st.apply(ev(.toolStarted(id: "g1", tool: "Grep", kind: .research, status: "Searching code"), agent: "ag1"))
        let m = b.sync(st.orderedSessions)
        let sub = m.first { $0["type"] as? String == "subagentToolStart" }!
        XCTAssertEqual(sub["parentToolId"] as? String, "toolu_A")
        XCTAssertEqual(sub["toolId"] as? String, "g1")
        st.apply(ev(.subagentStopped(transcriptPath: nil), agent: "ag1"))
        st.apply(ev(.toolFinished(id: "toolu_A", tool: "Agent", failed: false)))
        let m2 = b.sync(st.orderedSessions)
        XCTAssertTrue(types(m2).contains("subagentClear"))
        XCTAssertTrue(types(m2).contains("agentToolDone"))
    }

    func testUnmatchedSubagentUsesSyntheticKey() {
        var st = SessionStore(), b = PixelAgentsBridge()
        st.apply(ev(.toolStarted(id: "r1", tool: "Read", kind: .research, status: ""), agent: "ag9"))
        let sub = b.sync(st.orderedSessions).first { $0["type"] as? String == "subagentToolStart" }!
        XCTAssertEqual(sub["parentToolId"] as? String, "agent:ag9")
    }
}

final class Phase2ModelTests: XCTestCase {
    func ev(_ kind: AgentEvent.Kind, s: String = "s1", pane: String = "P1", agent: String? = nil) -> AgentEvent {
        AgentEvent(sessionID: s, paneID: pane, pid: 1, cwd: "/w/\(s)", agentID: agent, agentType: agent == nil ? nil : "Explore", kind: kind)
    }

    func testTileGrid() {
        XCTAssertTrue(tileGrid(0) == (0, 0))
        XCTAssertTrue(tileGrid(1) == (1, 1))
        XCTAssertTrue(tileGrid(2) == (2, 1))
        XCTAssertTrue(tileGrid(3) == (2, 2))
        XCTAssertTrue(tileGrid(4) == (2, 2))
        XCTAssertTrue(tileGrid(5) == (3, 2))
        XCTAssertTrue(tileGrid(9) == (3, 3))
        XCTAssertTrue(tileGrid(10) == (4, 3))
    }

    func testTreeSections() {
        var st = SessionStore()
        st.apply(ev(.promptSubmitted, s: "a", pane: "P1"))
        st.apply(ev(.subagentStarted, s: "a", pane: "P1", agent: "x1"))
        st.apply(ev(.promptSubmitted, s: "b", pane: "P2"))
        st.end(sessionID: "b")
        let t = AgentTree.build(panes: [("P1", "zsh"), ("P2", "zsh"), ("P3", "vim")], sessions: st.orderedSessions)
        XCTAssertEqual(t.terminals, [.terminal(paneID: "P2", title: "zsh"), .terminal(paneID: "P3", title: "vim")],
                       "a pane whose session ended is a plain terminal again")
        XCTAssertEqual(t.agents.count, 2)
        XCTAssertEqual(t.agents[0].session, .session(sessionID: "a", paneID: "P1", name: "a", activity: .thinking, subagentCount: 1))
        XCTAssertEqual(t.agents[0].children, [.subagent(sessionID: "a", agentID: "x1", type: "Explore", activity: .thinking)])
        if case let .session(_, _, _, activity, _) = t.agents[1].session { XCTAssertEqual(activity, .ended) } else { XCTFail() }
    }

    func testLogFormatting() {
        let utc = TimeZone(identifier: "UTC")!
        let t = Date(timeIntervalSince1970: 3600 * 9 + 61)
        var e = LogEntry(time: t, kind: .tool, tool: "Bash", summary: "npm test", toolID: "1", outcome: .running)
        XCTAssertEqual(formatLogEntry(e, timeZone: utc), "09:01:01  ▸ Bash  npm test  … running")
        e.outcome = .ok; e.durationMs = 1500
        XCTAssertEqual(formatLogEntry(e, timeZone: utc), "09:01:01  ▸ Bash  npm test  ✓ (1.5s)")
        e.outcome = .failed("exit 1"); e.durationMs = 20
        XCTAssertEqual(formatLogEntry(e, timeZone: utc), "09:01:01  ▸ Bash  npm test  ✗ failed: exit 1 (20ms)")
        XCTAssertEqual(formatLogEntry(LogEntry(time: t, kind: .permission("Bash")), timeZone: utc), "09:01:01  ⏸ waiting for approval (Bash)")
    }

    func testToolSummaries() {
        XCTAssertEqual(ClaudeHookAdapter.summary(tool: "Bash", input: ["command": "ls -la\npwd"]), "ls -la ⏎ pwd")
        XCTAssertEqual(ClaudeHookAdapter.summary(tool: "Grep", input: ["pattern": "TODO", "path": "src"]), "TODO in src")
        XCTAssertEqual(ClaudeHookAdapter.summary(tool: "Read", input: ["file_path": "/a/b.swift"]), "/a/b.swift")
        XCTAssertEqual(ClaudeHookAdapter.summary(tool: "mcp__x__y", input: ["q": "hi", "n": 3]), "n=3 q=hi")
        XCTAssertNil(ClaudeHookAdapter.summary(tool: "Read", input: [:]))
    }

    func testHelperIdMirror() {
        var st = SessionStore(), b = PixelAgentsBridge()
        st.apply(ev(.toolStarted(id: "T1", tool: "Agent", kind: .delegate, status: "Subtask: a")))
        st.apply(ev(.toolStarted(id: "T2", tool: "Agent", kind: .delegate, status: "Subtask: b")))
        _ = b.sync(st.orderedSessions)
        XCTAssertEqual(b.subagent(forCharacter: -1)?.parentToolID, "T1")
        XCTAssertEqual(b.subagent(forCharacter: -2)?.parentToolID, "T2")
        st.apply(ev(.turnFinished))  // agentToolsClear removes non-background helpers
        _ = b.sync(st.orderedSessions)
        XCTAssertNil(b.subagent(forCharacter: -1))
        st.apply(ev(.promptSubmitted))
        st.apply(ev(.toolStarted(id: "g", tool: "Grep", kind: .research, status: ""), agent: "late"))  // lazily created → -3
        _ = b.sync(st.orderedSessions)
        XCTAssertEqual(b.subagent(forCharacter: -3)?.parentToolID, "agent:late")
        XCTAssertEqual(b.subagent(forCharacter: -3)?.sessionID, "s1")
    }
}
