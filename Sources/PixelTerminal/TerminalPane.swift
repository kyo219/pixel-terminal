import AppKit
import GhosttyTerminal

/// Terminal view that lets the app's menu shortcuts (⌘T, ⌘W, ⌘1…) win over Ghostty's own
/// default bindings for the same keys. Everything else goes to Ghostty unchanged.
final class PaneTerminalView: TerminalView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.contains(.command),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// One tab: a shell running in a libghostty surface.
@MainActor
final class TerminalPane: NSObject {
    let id = UUID().uuidString
    let view: PaneTerminalView
    private(set) var title = "shell"
    private(set) var workingDirectory: String?
    var onTitleChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(controller: TerminalController, socketPath: String?, workingDirectory: String?) {
        view = PaneTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        self.workingDirectory = workingDirectory
        super.init()
        var env = ["PIXELTERM_PANE": id]
        if let socketPath { env["PIXELTERM_SOCK"] = socketPath }
        view.delegate = self
        view.configuration = TerminalSurfaceOptions(backend: .exec, workingDirectory: workingDirectory, envVars: env)
        view.controller = controller
    }

    func focus() { view.window?.makeFirstResponder(view) }

    func setVisible(_ visible: Bool) {
        view.isHidden = !visible
        view.setSurfaceVisible(visible)
    }
}

extension TerminalPane: TerminalSurfaceTitleDelegate, TerminalSurfaceCloseDelegate,
    TerminalSurfaceClipboardConfirmationDelegate, TerminalSurfaceOpenURLHandlingDelegate, TerminalSurfacePwdDelegate {
    func terminalDidChangeTitle(_ title: String) {
        self.title = title.isEmpty ? "shell" : title
        onTitleChange?()
    }

    func terminalDidClose(processAlive _: Bool) { onClose?() }

    func terminalDidChangeWorkingDirectory(_ path: String) {
        // OSC 7 may send a file:// URL or a plain path.
        if let url = URL(string: path), url.isFileURL { workingDirectory = url.path } else { workingDirectory = path }
    }

    func terminalShouldHandleOpenURL(_ url: String, kind _: TerminalOpenURLKind) -> Bool {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased() else { return true }
        if ["http", "https", "mailto"].contains(scheme) {
            NSWorkspace.shared.open(u)
        } else if scheme == "file", FileManager.default.fileExists(atPath: u.path) {
            NSWorkspace.shared.activateFileViewerSelecting([u])
        }
        return true  // never fall back to Ghostty's opener
    }

    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        let a = NSAlert()
        switch request.kind {
        case .paste:
            a.messageText = "このテキストを貼り付けますか？"
            a.informativeText = "改行や制御文字を含むため、貼り付けるとコマンドが実行される可能性があります。\n\n" + String(request.contents.prefix(500))
        case .osc52Read:
            a.messageText = "プログラムがクリップボードの読み取りを要求しています"
            a.informativeText = "許可すると、クリップボードの内容がターミナル内のプログラムに渡されます。"
        case .osc52Write:
            a.messageText = "プログラムがクリップボードへの書き込みを要求しています"
            a.informativeText = String(request.contents.prefix(500))
        }
        a.addButton(withTitle: "許可")
        a.addButton(withTitle: "拒否")
        if let w = view.window {
            a.beginSheetModal(for: w) { request.respond(allow: $0 == .alertFirstButtonReturn) }
        } else {
            request.respond(allow: a.runModal() == .alertFirstButtonReturn)
        }
    }
}
