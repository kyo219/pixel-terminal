import AppKit
import PixelCore
import UniformTypeIdentifiers
import WebKit

/// The office side pane: the unmodified Pixel Agents web UI in a WKWebView, fed from our session
/// model through `PixelAgentsBridge`. The WebView (and its WebKit processes) exists only while the
/// pane has been shown recently; a terminal-only run never creates one.
@MainActor
final class OfficeView: NSView, WKScriptMessageHandler, WKNavigationDelegate {
    /// A character was clicked.
    var onFocusSession: ((String) -> Void)?
    /// A helper (sub-agent) character was clicked: session id + the parent's tool id it is keyed by.
    var onFocusSubagent: ((String, String) -> Void)?
    private var helperClickAt: Date?
    /// Supplies the current sessions.
    var sessions: () -> [AgentSession] = { [] }
    /// The terminal's current background colour (the office blends into it).
    var terminalBackground: () -> NSColor = { .textBackgroundColor }

    private var webView: WKWebView?
    private var booted = false
    private var bridge = PixelAgentsBridge()
    private var lingerTimer: DispatchWorkItem?
    private var teardownTimer: DispatchWorkItem?
    /// Tear the WebView down after the pane has been hidden this long.
    static let teardownDelay: TimeInterval = 60

    /// Visible and unoccluded: animation runs only then.
    var isLive = false {
        didSet {
            guard isLive != oldValue else { return }
            if isLive {
                teardownTimer?.cancel()
                ensureWebView()
            } else {
                scheduleTeardown()
            }
            webView?.evaluateJavaScript("window.__ptSetPaused && window.__ptSetPaused(\(!isLive))")
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    private var backgroundHex: String {
        let c = terminalBackground().usingColorSpace(.sRGB) ?? .black
        return String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    /// Follows the terminal theme (light/dark appearance switches change it).
    func updateBackground() {
        let color = terminalBackground()
        layer?.backgroundColor = color.cgColor
        webView?.underPageBackgroundColor = color
        if booted { webView?.evaluateJavaScript("window.__ptSetBackground('\(backgroundHex)')") }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // The terminal controller re-resolves its theme on the same notification; read it after.
        DispatchQueue.main.async { [weak self] in self?.updateBackground() }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    static var resourceDir: URL? {
        let candidates = [
            Bundle.main.resourceURL,
            // `swift run` from the repo: Sources/PixelTerminal/OfficeView.swift → repo root
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
        ]
        for c in candidates.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: c.appendingPathComponent("Vendor/pixel-agents-webview/index.html").path) { return c }
            if FileManager.default.fileExists(atPath: c.appendingPathComponent("pixel-agents-webview/index.html").path) { return c }
        }
        return nil
    }

    static var webRoot: URL? {
        guard let r = resourceDir else { return nil }
        let vendored = r.appendingPathComponent("Vendor/pixel-agents-webview")
        return FileManager.default.fileExists(atPath: vendored.path) ? vendored : r.appendingPathComponent("pixel-agents-webview")
    }

    private static func resource(_ name: String) -> String? {
        guard let r = resourceDir else { return nil }
        for p in ["Resources/\(name)", name] {
            if let s = try? String(contentsOf: r.appendingPathComponent(p), encoding: .utf8) { return s }
        }
        return nil
    }

    /// Our bridge script, preceded by our portrait office layout (data in Pixel Agents' layout format).
    static var bridgeScript: String? {
        guard let bridge = resource("office-bridge.js") else { return nil }
        let custom = ProcessInfo.processInfo.environment["PIXELTERM_OFFICE_LAYOUT"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        let layout = (custom ?? resource("office-layout.json")).map { "window.__ptLayout = \($0);\n" } ?? ""
        return layout + bridge
    }

    private func ensureWebView() {
        guard webView == nil, let root = Self.webRoot, let script = Self.bridgeScript else { return }
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(SchemeHandler(root: root), forURLScheme: "pixeloffice")
        cfg.userContentController.add(WeakHandler(self), name: "pt")
        cfg.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.websiteDataStore = .nonPersistent()
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        let wv = OfficeWebView(frame: bounds, configuration: cfg)
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")  // no dark flash: our layer (terminal colour) shows through
        wv.underPageBackgroundColor = terminalBackground()
        layer?.backgroundColor = terminalBackground().cgColor
        addSubview(wv)
        webView = wv
        booted = false
        wv.load(URLRequest(url: URL(string: "pixeloffice://office/index.html")!))
    }

    private func scheduleTeardown() {
        teardownTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isLive else { return }
                self.tearDown()
            }
        }
        teardownTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.teardownDelay, execute: item)
    }

    private func tearDown() {
        guard let wv = webView else { return }
        wv.configuration.userContentController.removeScriptMessageHandler(forName: "pt")
        wv.removeFromSuperview()
        webView = nil
        booted = false
    }

    /// Sends whatever changed since the last call.
    func refresh() {
        guard booted, let wv = webView else { return }
        let now = Date()
        let list = sessions()
        let msgs = bridge.sync(list, now: now)
        if !msgs.isEmpty, let data = try? JSONSerialization.data(withJSONObject: msgs),
           let json = String(data: data, encoding: .utf8) {
            wv.evaluateJavaScript("window.__ptRecv(\(json))")
        }
        // Ended sessions linger in their finished look, then despawn: wake once for the earliest.
        lingerTimer?.cancel()
        let pendingEnds = list.compactMap { $0.endedAt }.map { $0.addingTimeInterval(PixelAgentsBridge.endedLinger) }.filter { $0 > now }
        if let next = pendingEnds.min() {
            let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
            lingerTimer = item
            DispatchQueue.main.asyncAfter(deadline: .now() + next.timeIntervalSince(now) + 0.2, execute: item)
        }
    }

    /// Highlights a session's character (no camera movement), e.g. when it is selected in the tree.
    func highlight(sessionID: String) {
        guard booted, let id = bridge.numericID(for: sessionID) else { return }
        webView?.evaluateJavaScript("window.__ptRecv([{type:'agentSelected',id:\(id)}])")
    }

    func snapshot(to url: URL, completion: @escaping (Bool) -> Void) {
        guard let wv = webView else { completion(false); return }
        wv.takeSnapshot(with: nil) { img, _ in
            guard let tiff = img?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { completion(false); return }
            completion((try? png.write(to: url)) != nil)
        }
    }

    func evaluate(_ js: String, completion: @escaping (String) -> Void) {
        guard let wv = webView else { completion("(no webview)"); return }
        wv.evaluateJavaScript(js) { r, e in completion(e.map { "error: \($0)" } ?? "\(r ?? "nil")") }
    }

    // MARK: - WebKit

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "webviewReady":
            booted = false
            bridge.reset()
            let boot: [String: Any] = [
                "readingTools": PixelAgentsBridge.readingTools,
                "subagentToolNames": PixelAgentsBridge.subagentToolNames,
                "version": "1.6.0",
                "background": backgroundHex,
            ]
            let json = String(data: try! JSONSerialization.data(withJSONObject: boot), encoding: .utf8)!
            webView?.evaluateJavaScript("window.__ptBoot(\(json))")
            if !isLive { webView?.evaluateJavaScript("window.__ptSetPaused(true)") }
        case "__ptBooted":
            booted = true
            refresh()
        case "__ptHelperClick":
            if ProcessInfo.processInfo.environment["PIXELTERM_SNAPSHOT_DIR"] != nil { NSLog("helper click \(m["id"] ?? "-") → \(String(describing: (m["id"] as? NSNumber).flatMap { bridge.subagent(forCharacter: $0.intValue) }))") }
            if let id = (m["id"] as? NSNumber)?.intValue, let sub = bridge.subagent(forCharacter: id) {
                helperClickAt = Date()
                onFocusSubagent?(sub.sessionID, sub.parentToolID)
            }
        case "focusAgent":
            // The UI reports a helper click as its parent's focusAgent; the helper click won.
            if let t = helperClickAt, Date().timeIntervalSince(t) < 0.5 { helperClickAt = nil; return }
            if let id = (m["id"] as? NSNumber)?.intValue, let sid = bridge.sessionID(forAgent: id) {
                onFocusSession?(sid)
            }
        default:
            break  // saveLayout / saveAgentSeats / settings: the office is not editable here; nothing to persist
        }
    }

    func webViewWebContentProcessDidTerminate(_ wv: WKWebView) {
        booted = false
        wv.reload()  // webviewReady arrives again and the full state is resent
    }

    func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.scheme == "pixeloffice" ? .allow : .cancel)
    }
}

/// The office takes mouse input only: it never becomes first responder, so typing always stays
/// with the terminal (a click on a character moves focus to that agent's terminal instead).
private final class OfficeWebView: WKWebView {
    override var acceptsFirstResponder: Bool { false }
}

/// Serves the vendored UI from disk on a private scheme (no network, no file:// quirks).
private final class SchemeHandler: NSObject, WKURLSchemeHandler {
    let root: URL
    init(root: URL) { self.root = root.standardizedFileURL }

    func webView(_: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file) else {
            task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)"])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_: WKWebView, stop _: WKURLSchemeTask) {}
}

/// WKUserContentController retains its handlers; this breaks the cycle.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(_ t: any WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}
