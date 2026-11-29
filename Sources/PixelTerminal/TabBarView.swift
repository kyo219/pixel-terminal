import AppKit
import PixelCore

/// Minimal custom tab bar: tabs, a "+" button, and the office pane toggle (with an activity badge).
final class TabBarView: NSView {
    /// Agent state shown on a tab (from the pane's most recent session).
    enum AgentMark {
        case working, approval, input, done, error, idle, ended

        init(_ a: AgentActivity) {
            switch a {
            case .thinking, .tool: self = .working
            case .waitingApproval: self = .approval
            case .waitingInput: self = .input
            case .done: self = .done
            case .error: self = .error
            case .idle: self = .idle
            case .ended: self = .ended
            }
        }

        var symbol: (name: String, color: NSColor) {
            switch self {
            case .working: return ("circle.fill", .systemGreen)
            case .approval: return ("exclamationmark.circle.fill", .systemOrange)
            case .input: return ("questionmark.circle.fill", .systemOrange)
            case .done: return ("checkmark.circle.fill", .systemBlue)
            case .error: return ("xmark.circle.fill", .systemRed)
            case .idle: return ("circle.fill", .systemGray)
            case .ended: return ("circle", .systemGray)
            }
        }

        var tooltip: String {
            switch self {
            case .working: return "Claude Code: 作業中"
            case .approval: return "Claude Code: 承認待ち"
            case .input: return "Claude Code: 入力待ち"
            case .done: return "Claude Code: 完了"
            case .error: return "Claude Code: エラー"
            case .idle: return "Claude Code: 待機中"
            case .ended: return "Claude Code: 終了"
            }
        }
    }

    struct Tab {
        var title: String
        var agent: AgentMark?
    }

    var tabs: [Tab] = [] { didSet { needsDisplay = true } }
    var selectedIndex = 0 { didSet { needsDisplay = true } }
    var officeVisible = false { didSet { needsDisplay = true } }
    var officeBadge = false { didSet { needsDisplay = true } }
    var officeOnLeft = false { didSet { needsDisplay = true } }
    var treeVisible = false { didSet { needsDisplay = true } }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNewTab: (() -> Void)?
    var onToggleOffice: (() -> Void)?
    var onToggleTree: (() -> Void)?

    static let height: CGFloat = 30
    private let buttonWidth: CGFloat = 30
    private var hoverIndex: Int?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        toolTip = nil
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    private var tabsWidth: CGFloat { max(0, bounds.width - buttonWidth * 3) }
    private func tabWidth() -> CGFloat { tabs.isEmpty ? 0 : min(220, tabsWidth / CGFloat(tabs.count)) }
    private func tabRect(_ i: Int) -> NSRect { NSRect(x: buttonWidth + CGFloat(i) * tabWidth(), y: 0, width: tabWidth(), height: bounds.height) }
    private var treeRect: NSRect { NSRect(x: 0, y: 0, width: buttonWidth, height: bounds.height) }
    private func closeRect(_ i: Int) -> NSRect {
        let r = tabRect(i)
        return NSRect(x: r.maxX - 22, y: r.midY - 8, width: 16, height: 16)
    }
    private var plusRect: NSRect { NSRect(x: buttonWidth + min(CGFloat(tabs.count) * tabWidth(), tabsWidth), y: 0, width: buttonWidth, height: bounds.height) }
    private var officeRect: NSRect { NSRect(x: bounds.width - buttonWidth, y: 0, width: buttonWidth, height: bounds.height) }

    override func draw(_: NSRect) {
        NSColor.windowBackgroundColor.blended(withFraction: 0.08, of: .black)?.setFill()
        bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]
        let selAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        for (i, tab) in tabs.enumerated() {
            let r = tabRect(i)
            if i == selectedIndex {
                NSColor.controlBackgroundColor.setFill()
                r.fill()
            }
            if tab.agent == .approval || tab.agent == .input {  // needs the user: make it obvious
                NSColor.systemOrange.withAlphaComponent(i == selectedIndex ? 0.18 : 0.28).setFill()
                r.fill(using: .sourceOver)
                NSColor.systemOrange.setFill()
                NSRect(x: r.minX, y: r.maxY - 3, width: r.width - 1, height: 3).fill()
            }
            NSColor.separatorColor.setFill()
            NSRect(x: r.maxX - 1, y: 6, width: 1, height: r.height - 12).fill()
            var x = r.minX + 10
            if let mark = tab.agent {
                let sym = mark.symbol
                drawSymbol(sym.name, in: NSRect(x: x, y: r.midY - 6, width: 12, height: 12), size: 9, color: sym.color)
                x += 15
            }
            let title = NSAttributedString(string: tab.title, attributes: (i == selectedIndex ? selAttrs : attrs).merging([.paragraphStyle: para]) { $1 })
            let textRect = NSRect(x: x, y: r.midY - 8, width: max(0, r.maxX - 26 - x), height: 16)
            title.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            if hoverIndex == i || i == selectedIndex {
                drawSymbol("xmark", in: closeRect(i), size: 9, color: .tertiaryLabelColor)
            }
        }
        drawSymbol("plus", in: plusRect, size: 12, color: .secondaryLabelColor)
        drawSymbol("list.bullet.indent", in: treeRect, size: 12, color: treeVisible ? .controlAccentColor : .secondaryLabelColor)
        drawSymbol(officeOnLeft ? "sidebar.left" : "sidebar.right", in: officeRect, size: 13,
                   color: officeVisible ? .controlAccentColor : .secondaryLabelColor)
        if officeBadge {
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: officeRect.maxX - 10, y: 6, width: 7, height: 7)).fill()
        }
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    private func drawSymbol(_ name: String, in rect: NSRect, size: CGFloat, color: NSColor) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(.init(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
        let s = img.size
        img.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height),
                 from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if officeRect.contains(p) { onToggleOffice?(); return }
        if treeRect.contains(p) { onToggleTree?(); return }
        if plusRect.contains(p) { onNewTab?(); return }
        for i in tabs.indices where tabRect(i).contains(p) {
            if closeRect(i).insetBy(dx: -3, dy: -3).contains(p) { onClose?(i) } else { onSelect?(i) }
            return
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let h = tabs.indices.first { tabRect($0).contains(p) }
        if h != hoverIndex { hoverIndex = h; needsDisplay = true }
        toolTip = treeRect.contains(p) ? "ツリー表示 (⌘B)" : officeRect.contains(p) ? "オフィス表示 (⇧⌘O)"
            : h.map { i in [tabs[i].title, tabs[i].agent?.tooltip].compactMap { $0 }.joined(separator: "\n") }
    }

    override func mouseExited(with _: NSEvent) {
        hoverIndex = nil
        needsDisplay = true
    }
}
