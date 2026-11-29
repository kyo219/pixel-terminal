import AppKit
import PixelCore

/// VS Code–style sidebar: "ターミナル" (plain shells), then "エージェント" (sessions → sub-agents).
/// A plain NSOutlineView; reloads only when the model actually changed.
@MainActor
final class AgentTreeView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    var onSelect: ((AgentTree.Node) -> Void)?
    var onTile: ((String) -> Void)?

    /// Outline items must be objects.
    final class Item {
        enum Kind { case header(String), node(AgentTree.Node) }
        let kind: Kind
        var children: [Item]
        let key: String
        init(_ kind: Kind, key: String, children: [Item] = []) { self.kind = kind; self.key = key; self.children = children }
    }

    private let scroll = NSScrollView()
    private let outline = NSOutlineView()
    private var roots: [Item] = []
    private var model: AgentTree.Sections?
    private var collapsedSessions: Set<String> = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        let col = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .small
        outline.indentationPerLevel = 12
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        outline.floatsGroupRows = false
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func update(_ sections: AgentTree.Sections, selectedPaneID: String?) {
        guard sections != model else { return }
        model = sections
        let terminals = sections.terminals.map { Item(.node($0), key: Self.key($0)) }
        let agents = sections.agents.map { a in
            Item(.node(a.session), key: Self.key(a.session), children: a.children.map { Item(.node($0), key: Self.key($0)) })
        }
        roots = [Item(.header("ターミナル"), key: "h-term", children: terminals),
                 Item(.header("エージェント"), key: "h-agents", children: agents)]
        outline.reloadData()
        for r in roots { outline.expandItem(r) }
        for a in agents where !collapsedSessions.contains(a.key) { outline.expandItem(a) }
    }

    static func key(_ n: AgentTree.Node) -> String {
        switch n {
        case let .terminal(id, _): return "t-" + id
        case let .session(id, _, _, _, _): return "s-" + id
        case let .subagent(sid, aid, _, _): return "a-" + sid + "-" + aid
        }
    }

    // MARK: Data source / delegate

    func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? roots.count
    }

    func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Item)?.children[index] ?? roots[index]
    }

    func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? Item)?.children.isEmpty ?? true) }

    func outlineView(_: NSOutlineView, isGroupItem item: Any) -> Bool {
        if case .header = (item as? Item)?.kind { return true }
        return false
    }

    func outlineView(_: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        if case .header = (item as? Item)?.kind { return false }
        return true
    }

    func outlineViewItemDidCollapse(_ n: Notification) {
        if let i = n.userInfo?["NSObject"] as? Item, i.key.hasPrefix("s-") { collapsedSessions.insert(i.key) }
    }

    func outlineViewItemDidExpand(_ n: Notification) {
        if let i = n.userInfo?["NSObject"] as? Item { collapsedSessions.remove(i.key) }
    }

    func outlineView(_ ov: NSOutlineView, viewFor _: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        switch item.kind {
        case let .header(title):
            let f = NSTextField(labelWithString: title)
            f.font = .systemFont(ofSize: 11, weight: .semibold)
            f.textColor = .secondaryLabelColor
            return f
        case let .node(node):
            let cell = TreeCell()
            cell.configure(node, onTile: { [weak self] in self?.onTile?($0) })
            return cell
        }
    }

    @objc private func clicked() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? Item, case let .node(node) = item.kind else { return }
        onSelect?(node)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? Item, case let .node(node) = item.kind else { return }
        let open = NSMenuItem(title: "開く", action: #selector(menuOpen(_:)), keyEquivalent: "")
        open.representedObject = item
        open.target = self
        menu.addItem(open)
        if case let .session(sid, _, _, _, count) = node, count > 0 {
            let tile = NSMenuItem(title: "サブエージェントを並べて表示", action: #selector(menuTile(_:)), keyEquivalent: "")
            tile.representedObject = sid
            tile.target = self
            menu.addItem(tile)
        }
    }

    @objc private func menuOpen(_ sender: NSMenuItem) {
        if let item = sender.representedObject as? Item, case let .node(node) = item.kind { onSelect?(node) }
    }

    @objc private func menuTile(_ sender: NSMenuItem) {
        if let sid = sender.representedObject as? String { onTile?(sid) }
    }
}

/// Row: state glyph + label (+ a "並べて表示" button on sessions with sub-agents).
private final class TreeCell: NSTableCellView {
    private let glyph = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let tile = NSButton()
    private var sessionID: String?
    private var onTile: ((String) -> Void)?

    init() {
        super.init(frame: .zero)
        label.lineBreakMode = .byTruncatingTail
        label.font = .systemFont(ofSize: 12)
        tile.bezelStyle = .inline
        tile.isBordered = false
        tile.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "並べて表示")
        tile.toolTip = "サブエージェントを並べて表示"
        tile.target = self
        tile.action = #selector(tileClicked)
        [glyph, label, tile].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: tile.leadingAnchor, constant: -2),
            tile.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            tile.centerYAnchor.constraint(equalTo: centerYAnchor),
            tile.widthAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func configure(_ node: AgentTree.Node, onTile: @escaping (String) -> Void) {
        self.onTile = onTile
        tile.isHidden = true
        func mark(_ a: AgentActivity) {
            let m = TabBarView.AgentMark(a)
            let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular).applying(.init(paletteColors: [m.symbol.color]))
            glyph.image = NSImage(systemSymbolName: m.symbol.name, accessibilityDescription: m.tooltip)?.withSymbolConfiguration(cfg)
            toolTip = m.tooltip
        }
        switch node {
        case let .terminal(_, title):
            glyph.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
            glyph.contentTintColor = .secondaryLabelColor
            label.stringValue = title
        case let .session(sid, _, name, activity, count):
            mark(activity)
            label.stringValue = name
            sessionID = sid
            tile.isHidden = count == 0
        case let .subagent(_, _, type, activity):
            mark(activity)
            label.stringValue = type
            label.font = .systemFont(ofSize: 11)
        }
    }

    @objc private func tileClicked() { if let sessionID { onTile?(sessionID) } }
}
