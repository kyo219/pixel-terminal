import AppKit
import GhosttyTerminal
import PixelCore

/// One tab in the tab area.
@MainActor
enum TabContent {
    case terminal(TerminalPane)
    case activity(ActivityLogView)    // one sub-agent's live log
    case tiles(SubagentTilesView)     // all sub-agents of a session

    var view: NSView {
        switch self {
        case let .terminal(p): return p.view
        case let .activity(v): return v
        case let .tiles(v): return v
        }
    }

    var pane: TerminalPane? {
        if case let .terminal(p) = self { return p }
        return nil
    }
}

/// The single window: a split of [tree | tab bar + tab area | office]
/// (office on the left: [tree | office | tabs]). Tree and office are independently collapsible.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate {
    private let hub: AgentHub
    private let controller = TerminalController()
    private let tabBar = TabBarView()
    private let split = NSSplitView()
    private let center = NSView()
    private let tabArea = NSView()
    let tree = AgentTreeView()
    let office = OfficeView()

    private var tabs: [TabContent] = []
    private var selected = 0

    private let defaults = UserDefaults.standard
    private var officeOnLeft: Bool {
        get { defaults.bool(forKey: "officeOnLeft") }
        set { defaults.set(newValue, forKey: "officeOnLeft") }
    }
    private func width(_ key: String, _ fallback: CGFloat) -> CGFloat {
        let w = defaults.double(forKey: key)
        return w > 0 ? CGFloat(w) : fallback
    }
    /// Set when the user collapses a pane; auto-open is suppressed until they reopen it.
    private var officeUserCollapsed: Bool {
        get { defaults.bool(forKey: "officeUserCollapsed") }
        set { defaults.set(newValue, forKey: "officeUserCollapsed") }
    }
    private var treeUserCollapsed: Bool {
        get { defaults.bool(forKey: "treeUserCollapsed") }
        set { defaults.set(newValue, forKey: "treeUserCollapsed") }
    }
    private(set) var officeVisible = false
    private(set) var treeVisible = false
    private var arranging = false

    init(hub: AgentHub) {
        self.hub = hub
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Pixel Terminal"
        window.minSize = NSSize(width: 480, height: 300)
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        buildLayout()
        window.center()
        window.setFrameAutosaveName("PixelTerminalMain")

        tabBar.onSelect = { [weak self] in self?.selectTab($0) }
        tabBar.onClose = { [weak self] in self?.closeTab($0) }
        tabBar.onNewTab = { [weak self] in self?.newTab() }
        tabBar.onToggleOffice = { [weak self] in self?.toggleOffice() }
        tabBar.onToggleTree = { [weak self] in self?.toggleTree() }
        tabBar.officeOnLeft = officeOnLeft
        office.onFocusSession = { [weak self] in self?.focusSession($0) }
        office.onFocusSubagent = { [weak self] sid, parentTool in self?.openSubagent(sessionID: sid, parentToolID: parentTool) }
        office.sessions = { [weak hub] in hub?.store.orderedSessions ?? [] }
        office.terminalBackground = { [controller] in
            let c = controller.backgroundColor
            return NSColor(srgbRed: CGFloat(c.red) / 255, green: CGFloat(c.green) / 255, blue: CGFloat(c.blue) / 255, alpha: 1)
        }
        tree.onSelect = { [weak self] in self?.select(node: $0) }
        tree.onTile = { [weak self] in self?.openTiles(sessionID: $0) }

        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private func buildLayout() {
        guard let content = window?.contentView else { return }
        split.frame = content.bounds
        split.autoresizingMask = [.width, .height]
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        let b = split.bounds
        center.frame = b
        tabBar.frame = NSRect(x: 0, y: b.height - TabBarView.height, width: b.width, height: TabBarView.height)
        tabBar.autoresizingMask = [.width, .minYMargin]
        tabArea.frame = NSRect(x: 0, y: 0, width: b.width, height: b.height - TabBarView.height)
        tabArea.autoresizingMask = [.width, .height]
        center.addSubview(tabArea)
        center.addSubview(tabBar)
        split.addArrangedSubview(center)
        content.addSubview(split)
    }

    // MARK: - Tabs

    var currentPane: TerminalPane? { tabs.indices.contains(selected) ? tabs[selected].pane : nil }
    private var panes: [TerminalPane] { tabs.compactMap(\.pane) }

    func newTab() {
        let cwd = currentPane?.workingDirectory ?? panes.last?.workingDirectory
        let pane = TerminalPane(controller: controller, socketPath: hub.socketPath, workingDirectory: cwd)
        pane.onTitleChange = { [weak self] in self?.refreshTabs() }
        pane.onClose = { [weak self, weak pane] in
            guard let self, let pane, let i = self.tabs.firstIndex(where: { $0.pane === pane }) else { return }
            self.removeTab(at: i)
        }
        add(.terminal(pane))
    }

    private func add(_ tab: TabContent) {
        let v = tab.view
        v.frame = tabArea.bounds
        v.autoresizingMask = [.width, .height]
        tabArea.addSubview(v)
        tabs.append(tab)
        selectTab(tabs.count - 1)
    }

    func selectTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        selected = i
        for (j, t) in tabs.enumerated() {
            if let p = t.pane { p.setVisible(j == i) } else { t.view.isHidden = j != i }
        }
        refreshTabs()
        refreshVisibleActivity()
        if let p = tabs[i].pane { p.focus() } else { window?.makeFirstResponder(tabs[i].view) }
    }

    func selectNext(_ delta: Int) {
        guard !tabs.isEmpty else { return }
        selectTab((selected + delta + tabs.count) % tabs.count)
    }

    func closeCurrentTab() { closeTab(selected) }

    func closeTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        if let pane = tabs[i].pane {
            let live = hub.store.orderedSessions.filter { $0.paneID == pane.id && !$0.isEnded }
            if !live.isEmpty {
                let a = NSAlert()
                a.messageText = "このタブを閉じますか？"
                a.informativeText = "Claude Code（\(live.map(\.name).joined(separator: ", "))）が実行中です。閉じるとシェルごと終了します。"
                a.addButton(withTitle: "閉じる")
                a.addButton(withTitle: "キャンセル")
                guard a.runModal() == .alertFirstButtonReturn else { return }
            }
        }
        removeTab(at: i)
    }

    private func removeTab(at i: Int) {
        let tab = tabs.remove(at: i)
        tab.view.removeFromSuperview()  // a terminal's surface (and its shell) is freed with the view
        if let pane = tab.pane { hub.paneClosed(pane.id) }
        if panes.isEmpty {
            window?.close()
            return
        }
        selectTab(min(i, tabs.count - 1))
        refreshTree()
    }

    private func refreshTabs() {
        let sessions = hub.store.orderedSessions
        tabBar.tabs = tabs.map { t in
            switch t {
            case let .terminal(p):
                // The pane's most recent session, ended ones included: "ended/done" stays until a new one starts.
                let s = sessions.last { $0.paneID == p.id }
                return TabBarView.Tab(title: p.title, agent: s.map { TabBarView.AgentMark($0.activity) })
            case let .activity(v):
                return TabBarView.Tab(title: v.title, agent: v.last.map { TabBarView.AgentMark($0.activity) })
            case let .tiles(v):
                return TabBarView.Tab(title: v.title, agent: nil)
            }
        }
        tabBar.selectedIndex = selected
        if tabs.indices.contains(selected), let p = tabs[selected].pane { window?.title = p.title } else { window?.title = "Pixel Terminal" }
        refreshTree()
    }

    /// Only the visible activity/tiles tab re-renders.
    private func refreshVisibleActivity() {
        guard tabs.indices.contains(selected) else { return }
        switch tabs[selected] {
        case let .activity(v):
            let s = hub.store.sessions[v.sessionID]
            v.update(s?.subagents.first { $0.id == v.agentID }, parentName: s?.name ?? "")
        case let .tiles(v):
            v.update(hub.store.sessions[v.sessionID])
        case .terminal:
            break
        }
    }

    // MARK: - Agents

    func agentsChanged() {
        // Activity tabs keep their own copy of the last state, so update all titles' sources first.
        for t in tabs {
            if case let .activity(v) = t, let s = hub.store.sessions[v.sessionID], let sub = s.subagents.first(where: { $0.id == v.agentID }) {
                v.update(sub, parentName: s.name)  // cheap unless visible (rendering is skipped when hidden)
            }
        }
        refreshTabs()
        refreshVisibleActivity()
        office.refresh()
        tabBar.officeBadge = !officeVisible && hub.store.orderedSessions.contains { !$0.isEnded }
    }

    func sessionStarted() {
        if !officeVisible && !officeUserCollapsed { setOfficeVisible(true) }
        if !treeVisible && !treeUserCollapsed { setTreeVisible(true) }
    }

    func focusSession(_ id: String) {
        guard let s = hub.store.sessions[id], let i = tabs.firstIndex(where: { $0.pane?.id == s.paneID }) else { return }
        selectTab(i)
    }

    /// Opens (or selects) the activity tab of a sub-agent.
    func openSubagent(sessionID: String, agentID: String) {
        if let i = tabs.firstIndex(where: { if case let .activity(v) = $0 { return v.sessionID == sessionID && v.agentID == agentID }; return false }) {
            selectTab(i)
            return
        }
        let v = ActivityLogView(sessionID: sessionID, agentID: agentID)
        let s = hub.store.sessions[sessionID]
        v.update(s?.subagents.first { $0.id == agentID }, parentName: s?.name ?? "")
        add(.activity(v))
    }

    /// A helper character in the office is keyed by its parent's tool id (or "agent:<id>").
    func openSubagent(sessionID: String, parentToolID: String) {
        guard let s = hub.store.sessions[sessionID] else { return }
        let sub = s.subagents.last { $0.parentToolID == parentToolID || "agent:\($0.id)" == parentToolID }
        if let sub { openSubagent(sessionID: sessionID, agentID: sub.id) } else { focusSession(sessionID) }
    }

    func openTiles(sessionID: String) {
        if let i = tabs.firstIndex(where: { if case let .tiles(v) = $0 { return v.sessionID == sessionID }; return false }) {
            selectTab(i)
            return
        }
        let v = SubagentTilesView(sessionID: sessionID)
        v.update(hub.store.sessions[sessionID])
        add(.tiles(v))
    }

    private func select(node: AgentTree.Node) {
        switch node {
        case let .terminal(paneID, _):
            if let i = tabs.firstIndex(where: { $0.pane?.id == paneID }) { selectTab(i) }
        case let .session(sessionID, _, _, _, _):
            focusSession(sessionID)
            office.highlight(sessionID: sessionID)
        case let .subagent(sessionID, agentID, _, _):
            openSubagent(sessionID: sessionID, agentID: agentID)
        }
    }

    private func refreshTree() {
        guard treeVisible else { return }
        tree.update(AgentTree.build(panes: panes.map { ($0.id, $0.title) }, sessions: hub.store.orderedSessions),
                    selectedPaneID: currentPane?.id)
    }

    // MARK: - Side panes

    /// Menu / button toggles are user actions, so they also decide the auto-open rule.
    func toggleOffice() {
        officeUserCollapsed = officeVisible
        setOfficeVisible(!officeVisible)
    }

    func toggleTree() {
        treeUserCollapsed = treeVisible
        setTreeVisible(!treeVisible)
    }

    func toggleOfficeSide() {
        officeOnLeft.toggle()
        tabBar.officeOnLeft = officeOnLeft
        arrange()
    }

    var isOfficeOnLeft: Bool { officeOnLeft }

    private func setOfficeVisible(_ visible: Bool) {
        guard visible != officeVisible else { return }
        officeVisible = visible
        arrange()
        updateOfficeLiveness()
        agentsChanged()
    }

    private func setTreeVisible(_ visible: Bool) {
        guard visible != treeVisible else { return }
        treeVisible = visible
        tabBar.treeVisible = visible
        arrange()
        refreshTree()
    }

    /// Lays out [tree] [office-left] center [office-right] with the persisted widths.
    private func arrange() {
        arranging = true
        defer { arranging = false }
        var order: [NSView] = []
        if treeVisible { order.append(tree) }
        if officeVisible && officeOnLeft { order.append(office) }
        order.append(center)
        if officeVisible && !officeOnLeft { order.append(office) }
        for v in split.arrangedSubviews where !order.contains(v) {
            split.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        for (i, v) in order.enumerated() where split.arrangedSubviews.firstIndex(of: v) != i {
            if v.superview === split { split.removeArrangedSubview(v); v.removeFromSuperview() }
            split.insertArrangedSubview(v, at: i)
        }
        split.adjustSubviews()
        // Divider positions from the left, using the persisted side-pane widths.
        let total = split.bounds.width, t = split.dividerThickness
        var widths = order.map { v -> CGFloat in v === tree ? width("treeWidth", 220) : v === office ? width("officeWidth", 380) : 0 }
        let side = widths.reduce(0, +)
        if side > total - 300 - CGFloat(order.count - 1) * t {  // keep the tab area usable
            let k = max(0.2, (total - 300) / max(side, 1))
            widths = widths.map { $0 * k }
        }
        let centerW = total - widths.reduce(0, +) - CGFloat(order.count - 1) * t
        var x: CGFloat = 0
        for i in 0..<(order.count - 1) {
            x += (order[i] === center ? centerW : widths[i])
            split.setPosition(x, ofDividerAt: i)
            x += t
        }
        currentPane?.focus()
    }

    func splitViewDidResizeSubviews(_: Notification) {
        guard !arranging else { return }
        // Persist only widths the user set by dragging a divider (not window resizes).
        let t = NSApp.currentEvent?.type
        guard t == .leftMouseDragged || t == .leftMouseUp, window?.inLiveResize == false else { return }
        if treeVisible, tree.frame.width > 0 { defaults.set(Double(tree.frame.width), forKey: "treeWidth") }
        if officeVisible, office.frame.width > 0 { defaults.set(Double(office.frame.width), forKey: "officeWidth") }
    }

    /// Window resizes go to the tab area; side panes keep their widths.
    func splitView(_: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool { view === center }

    func splitView(_ sv: NSSplitView, constrainSplitPosition p: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        if arranging { return p }  // our own placement; frames are mid-update
        let views = sv.arrangedSubviews
        guard views.indices.contains(i + 1) else { return p }
        let left = views[i], right = views[i + 1]
        let leftMinX = left.frame.minX, rightMaxX = right.frame.maxX
        let minFor = { (v: NSView) -> CGFloat in v === self.center ? 300 : v === self.tree ? 140 : 200 }
        return min(max(p, leftMinX + minFor(left)), rightMaxX - minFor(right) - sv.dividerThickness)
    }

    @objc private func occlusionChanged() { updateOfficeLiveness() }

    /// The office may only animate while it is actually visible.
    private func updateOfficeLiveness() {
        let visible = window?.occlusionState.contains(.visible) ?? false
        office.isLive = officeVisible && visible
    }

    // MARK: - Window

    func windowWillClose(_: Notification) {
        for p in panes { hub.paneClosed(p.id) }
        tabs.removeAll()
        NSApp.terminate(nil)
    }
}
