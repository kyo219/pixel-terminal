import AppKit
import PixelCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let hub = AgentHub()
    private var window: MainWindowController!
    private var devSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_: Notification) {
        switch ProcessInfo.processInfo.environment["PIXELTERM_APPEARANCE"] {  // dev aid: force a theme
        case "dark"?: NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light"?: NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        HookHelper.installHelperBinary()
        hub.start()
        window = MainWindowController(hub: hub)
        hub.onChange = { [weak self] in self?.window.agentsChanged() }
        hub.onSessionCreated = { [weak self] _ in self?.window.sessionStarted() }
        NSApp.mainMenu = buildMenu()
        window.newTab()
        window.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            if ProcessInfo.processInfo.environment["PIXELTERM_LOG_LAUNCH"] != nil {
                FileHandle.standardError.write("launch-to-window \(Int((CFAbsoluteTimeGetCurrent() - launchStart) * 1000)) ms\n".data(using: .utf8)!)
            }
            HookHelper.promptOnceIfNeeded()
        }
        installDevSnapshotSignal()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }

    func applicationWillTerminate(_: Notification) { hub.stop() }

    /// Development aid: `kill -USR1 <pid>` writes an office snapshot to $PIXELTERM_SNAPSHOT_DIR and,
    /// if $PIXELTERM_OFFICE_EVAL names a JS file, prints its result to stderr. Off unless the env is set.
    private func installDevSnapshotSignal() {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["PIXELTERM_SNAPSHOT_DIR"] else { return }
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        var n = 0
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                n += 1
                FileHandle.standardError.write("state: tab=\(self.window.currentPane?.id ?? "-") office=\(self.window.officeVisible) firstResponder=\(String(describing: self.window.window?.firstResponder))\n".data(using: .utf8)!)
                let url = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "office-%03d.png", n))
                self.window.office.snapshot(to: url) { ok in
                    FileHandle.standardError.write("snapshot \(ok ? url.path : "failed")\n".data(using: .utf8)!)
                }
                if let img = self.window.currentPane?.view.snapshotImage(), let tiff = img.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "terminal-%03d.png", n)))
                }
                if let v = self.window.window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)  // native views only (Metal/WebKit content may be blank)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "window-%03d.png", n)))
                }
                if let f = env["PIXELTERM_OFFICE_EVAL"], let js = try? String(contentsOfFile: f, encoding: .utf8) {
                    self.window.office.evaluate(js) { FileHandle.standardError.write("eval: \($0)\n".data(using: .utf8)!) }
                }
            }
        }
        src.resume()
        devSignal = src
        // `kill -USR2 <pid>`: types each line of $PIXELTERM_DEV_INPUT into the current tab (text + Enter).
        if let input = env["PIXELTERM_DEV_INPUT"] {
            signal(SIGUSR2, SIG_IGN)
            let s2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
            s2.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let pane = self.window.currentPane,
                          let text = try? String(contentsOfFile: input, encoding: .utf8) else { return }
                    FileHandle.standardError.write("firstResponder: \(String(describing: self.window.window?.firstResponder))\n".data(using: .utf8)!)
                    // Lines are pasted + Enter; <ENTER>, <ESC>, <CTRL-C>, <CTRL-D>, <DOWN>, <UP>, <TAB> are keys.
                    for line in text.split(separator: "\n", omittingEmptySubsequences: false) where !line.isEmpty {
                        switch line {
                        case "<ENTER>": pane.view.sendKey(.enter)
                        case "<ESC>": pane.view.sendKey(.escape)
                        case "<CTRL-C>": pane.view.sendKey(.c, modifiers: .ctrl)
                        case "<CTRL-D>": pane.view.sendKey(.d, modifiers: .ctrl)
                        case "<DOWN>": pane.view.sendKey(.arrowDown)
                        case "<UP>": pane.view.sendKey(.arrowUp)
                        case "<TAB>": pane.view.sendKey(.tab)
                        default:
                            pane.view.paste(text: String(line))
                            pane.view.sendKey(.enter)
                        }
                    }
                }
            }
            s2.resume()
            devInput = s2
        }
    }
    private var devInput: DispatchSourceSignal?

    // MARK: - Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = m
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        let name = "Pixel Terminal"
        sub(name, [
            item("\(name) について", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("\(name) を隠す", #selector(NSApplication.hide(_:)), "h"),
            item("ほかを隠す", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("すべてを表示", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("\(name) を終了", #selector(NSApplication.terminate(_:)), "q"),
        ])
        sub("シェル", [
            item("新規タブ", #selector(newTab), "t", target: self),
            item("タブを閉じる", #selector(closeTab), "w", target: self),
        ])
        sub("編集", [
            item("コピー", #selector(NSText.copy(_:)), "c"),
            item("ペースト", #selector(NSText.paste(_:)), "v"),
            item("すべてを選択", #selector(NSText.selectAll(_:)), "a"),
        ])
        sub("表示", [
            item("ツリーを表示／隠す", #selector(toggleTree), "b", target: self),
            item("オフィスを表示／隠す", #selector(toggleOffice), "o", [.command, .shift], target: self),
            item("オフィスを左側に表示", #selector(toggleOfficeSide), target: self),
        ])
        let hooks = NSMenu(title: "Claude Code 連携")
        hooks.delegate = hookMenuDelegate
        main.addItem(withTitle: hooks.title, action: nil, keyEquivalent: "").submenu = hooks
        hookMenuDelegate.target = self

        var windowItems = [
            item("しまう", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("拡大／縮小", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("次のタブ", #selector(nextTab), "]", [.command, .shift], target: self),
            item("前のタブ", #selector(previousTab), "[", [.command, .shift], target: self),
            .separator(),
        ]
        for n in 1...9 {
            let i = item("タブ \(n)", #selector(selectTabN(_:)), "\(n)", target: self)
            i.tag = n
            windowItems.append(i)
        }
        sub("ウインドウ", windowItems)
        NSApp.windowsMenu = main.item(withTitle: "ウインドウ")?.submenu
        return main
    }

    private lazy var hookMenuDelegate = HookMenuDelegate()

    @objc func newTab() { window.newTab() }
    @objc func closeTab() { window.closeCurrentTab() }
    @objc func nextTab() { window.selectNext(1) }
    @objc func previousTab() { window.selectNext(-1) }
    @objc func selectTabN(_ sender: NSMenuItem) { window.selectTab(sender.tag - 1) }
    @objc func toggleOffice() { window.toggleOffice() }
    @objc func toggleTree() { window.toggleTree() }
    @objc func toggleOfficeSide() { window.toggleOfficeSide() }
    @objc func installHooks() { HookHelper.install() }
    @objc func uninstallHooks() { HookHelper.uninstall() }
    @objc func revealSettings() { NSWorkspace.shared.activateFileViewerSelecting([HookHelper.settingsURL]) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleOffice) { item.state = window.officeVisible ? .on : .off }
        if item.action == #selector(toggleTree) { item.state = window.treeVisible ? .on : .off }
        if item.action == #selector(toggleOfficeSide) { item.state = window.isOfficeOnLeft ? .on : .off }
        if item.action == #selector(uninstallHooks) { return HookHelper.status == .installed || HookHelper.status == .partial }
        if item.action == #selector(installHooks) { return HookHelper.status != .invalidJSON && HookHelper.status != .installed }
        return true
    }
}

/// Rebuilds the "Claude Code 連携" menu each time it opens so the status line is current.
@MainActor
final class HookMenuDelegate: NSObject, NSMenuDelegate {
    weak var target: AppDelegate?

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: HookHelper.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        let path = NSMenuItem(title: HookHelper.settingsURL.path, action: nil, keyEquivalent: "")
        path.isEnabled = false
        menu.addItem(path)
        menu.addItem(.separator())
        for (title, sel) in [("フックをインストール…", #selector(AppDelegate.installHooks)),
                             ("フックをアンインストール", #selector(AppDelegate.uninstallHooks)),
                             ("settings.json を Finder で表示", #selector(AppDelegate.revealSettings))] {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = target
            menu.addItem(i)
        }
    }
}
