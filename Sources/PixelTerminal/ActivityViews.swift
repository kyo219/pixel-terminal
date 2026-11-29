import AppKit
import PixelCore

/// Read-only live log of one sub-agent, built only from hook events that carried its agent_id.
/// Re-renders only when its log changed and it is on screen.
final class ActivityLogView: NSView {
    let sessionID: String
    let agentID: String
    private let header = NSTextField(labelWithString: "")
    private let transcriptButton = NSButton(title: "トランスクリプトを開く", target: nil, action: nil)
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private var shownRevision = -1
    private var shownHeader = ""
    /// Last state seen, so the log stays viewable after the session is forgotten.
    private(set) var last: Subagent?
    private var transcriptPath: String?

    init(sessionID: String, agentID: String) {
        self.sessionID = sessionID
        self.agentID = agentID
        super.init(frame: .zero)
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = .secondaryLabelColor
        header.lineBreakMode = .byTruncatingTail
        transcriptButton.bezelStyle = .inline
        transcriptButton.controlSize = .small
        transcriptButton.font = .systemFont(ofSize: 10)
        transcriptButton.target = self
        transcriptButton.action = #selector(openTranscript)
        transcriptButton.isHidden = true
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        [header, transcriptButton, scroll].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let b = bounds
        let bw = transcriptButton.isHidden ? 0 : transcriptButton.fittingSize.width
        header.frame = NSRect(x: 8, y: b.height - 22, width: b.width - 16 - bw, height: 16)
        transcriptButton.frame = NSRect(x: b.width - bw - 6, y: b.height - 23, width: bw, height: 18)
        scroll.frame = NSRect(x: 0, y: 0, width: b.width, height: b.height - 26)
    }

    var title: String { last.map { "▸ \($0.type)" } ?? "▸ agent" }

    /// `parentName` = the parent session's label.
    func update(_ sub: Subagent?, parentName: String) {
        if let sub { last = sub }
        guard let s = last else { return }
        let state = s.isEnded ? "終了" : s.activity.caption
        let h = "\(s.type) — \(parentName) — \(state)"
        if h != shownHeader { header.stringValue = h; shownHeader = h }
        if s.transcriptPath != transcriptPath {
            transcriptPath = s.transcriptPath
            transcriptButton.isHidden = transcriptPath == nil
            transcriptButton.toolTip = transcriptPath
            needsLayout = true
        }
        guard s.log.revision != shownRevision, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        shownRevision = s.log.revision
        let atBottom = scroll.documentVisibleRect.maxY >= text.frame.height - 4
        text.string = s.log.entries.map { formatLogEntry($0) }.joined(separator: "\n")
        if atBottom { text.scrollToEndOfDocument(nil) }
    }

    @objc private func openTranscript() {
        guard let p = transcriptPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }
}

/// All sub-agents of one session, tiled to fill the area (updates as they start and stop).
final class SubagentTilesView: NSView {
    let sessionID: String
    private var tiles: [String: ActivityLogView] = [:]
    private var order: [String] = []
    private let empty = NSTextField(labelWithString: "サブエージェントはまだありません")
    private(set) var parentName = ""

    init(sessionID: String) {
        self.sessionID = sessionID
        super.init(frame: .zero)
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        addSubview(empty)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    var title: String { "\(parentName) のサブエージェント" }

    /// Live subagents; when none is running, the most recent finished ones (up to 4).
    func update(_ session: AgentSession?) {
        guard let session else { return }
        parentName = session.name
        var shown = session.liveSubagents
        if shown.isEmpty { shown = Array(session.subagents.suffix(4)) }
        let ids = shown.map(\.id)
        if ids != order {
            for (id, v) in tiles where !ids.contains(id) { v.removeFromSuperview(); tiles[id] = nil }
            for id in ids where tiles[id] == nil {
                let v = ActivityLogView(sessionID: sessionID, agentID: id)
                tiles[id] = v
                addSubview(v)
            }
            order = ids
            needsLayout = true
        }
        for sub in shown { tiles[sub.id]?.update(sub, parentName: session.name) }
        empty.isHidden = !order.isEmpty
    }

    override func layout() {
        super.layout()
        empty.frame = NSRect(x: 0, y: bounds.midY - 10, width: bounds.width, height: 20)
        let (cols, rows) = tileGrid(order.count)
        guard cols > 0 else { return }
        let w = bounds.width / CGFloat(cols), h = bounds.height / CGFloat(rows)
        for (i, id) in order.enumerated() {
            let c = i % cols, r = i / cols
            tiles[id]?.frame = NSRect(x: CGFloat(c) * w, y: bounds.height - CGFloat(r + 1) * h, width: w - 1, height: h - 1).integral
        }
    }

    override func draw(_: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}
