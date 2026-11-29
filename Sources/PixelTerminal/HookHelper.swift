import AppKit
import PixelCore

/// Places the pixel-hook helper at a stable path (settings.json must never point inside a movable .app)
/// and drives the Claude Code settings install/uninstall UI.
enum HookHelper {
    static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PixelTerminal")
    }

    static var installedPath: URL { supportDir.appendingPathComponent("bin/pixel-hook") }

    /// The helper shipped next to the app binary (Contents/MacOS/pixel-hook, or .build/<cfg>/pixel-hook).
    static var bundledPath: URL? {
        let url = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("pixel-hook")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Copies the bundled helper to the stable path when missing or different. Atomic (write + rename).
    static func installHelperBinary() {
        guard let src = bundledPath, let data = try? Data(contentsOf: src) else { return }
        let dst = installedPath
        if let existing = try? Data(contentsOf: dst), existing == data { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = dst.deletingLastPathComponent().appendingPathComponent(".pixel-hook.\(getpid())")
            try data.write(to: tmp)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
            _ = rename(tmp.path, dst.path)
        } catch {
            NSLog("PixelTerminal: could not install pixel-hook: \(error)")
        }
    }

    static var settingsURL: URL { ClaudeSettingsInstaller.settingsURL() }

    static var status: ClaudeSettingsInstaller.Status {
        ClaudeSettingsInstaller.fileStatus(settingsURL, helperPath: installedPath.path)
    }

    static var statusText: String {
        switch status {
        case .installed: return "状態: インストール済み"
        case .notInstalled: return "状態: 未インストール"
        case .partial: return "状態: 一部のみ（再インストールで更新）"
        case .invalidJSON: return "状態: settings.json が不正な JSON のため操作できません"
        }
    }

    @MainActor
    static func install() {
        let url = settingsURL
        do {
            let backup = try ClaudeSettingsInstaller.installFile(url, helperPath: installedPath.path)
            var info = "\(url.path) に Pixel Terminal のフックを追加しました。既存の設定はそのまま残っています。"
            if let backup { info += "\n\nバックアップ: \(backup.path)" }
            info += "\n\n実行中の Claude Code セッションには、再起動後に反映されます。"
            alert("Claude Code 連携をインストールしました", info)
        } catch {
            alert("インストールできませんでした", failureText(error, url))
        }
    }

    @MainActor
    static func uninstall() {
        let url = settingsURL
        do {
            let backup = try ClaudeSettingsInstaller.uninstallFile(url, helperPath: installedPath.path)
            var info = "\(url.path) から Pixel Terminal のフックだけを削除しました。"
            if let backup { info += "\n\nバックアップ: \(backup.path)" }
            alert("Claude Code 連携をアンインストールしました", info)
        } catch {
            alert("アンインストールできませんでした", failureText(error, url))
        }
    }

    private static func failureText(_ error: Error, _ url: URL) -> String {
        switch error as? ClaudeSettingsInstaller.InstallError {
        case .invalidJSON?:
            return "\(url.path) が有効な JSON ではないため、変更しませんでした。ファイルを修正してから再度お試しください。"
        case let .unexpectedStructure(why)?:
            return "\(url.path) の構造が想定外のため変更しませんでした（\(why)）。"
        case nil:
            return "\(url.path): \(error.localizedDescription)"
        }
    }

    /// One-time consent prompt on first launch. Never installs without the user's click.
    @MainActor
    static func promptOnceIfNeeded() {
        let key = "hooksPromptShown"
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: key), env["PIXELTERM_SKIP_HOOK_PROMPT"] == nil else { return }
        guard status == .notInstalled else { return }
        UserDefaults.standard.set(true, forKey: key)
        let a = NSAlert()
        a.messageText = "Claude Code と連携しますか？"
        a.informativeText = """
        連携すると、このアプリのタブで動く Claude Code の状態（作業中・承認待ち・完了など）をオフィス表示に反映します。

        \(settingsURL.path) の "hooks" に、小さなヘルパー（\(installedPath.path)）を呼ぶエントリを追加します。既存の設定は保持され、変更前にバックアップを作成します。このアプリの外で起動した Claude Code では何もしません。

        あとからメニュー「Claude Code 連携」でいつでもインストール／アンインストールできます。
        """
        a.addButton(withTitle: "インストール")
        a.addButton(withTitle: "今はしない")
        if a.runModal() == .alertFirstButtonReturn { install() }
    }

    @MainActor
    static func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
