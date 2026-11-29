import Foundation

/// Merges / removes Pixel Terminal's hook entries in a Claude Code settings.json.
/// Our entries are identified solely by the helper path inside their `command`;
/// everything else in the file is preserved.
public enum ClaudeSettingsInstaller {
    /// Hook events we listen to. SessionEnd is synchronous with a short timeout
    /// (async hooks may be killed at teardown); all others are async so they never block Claude.
    public static let events: [String] = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse",
        "PostToolUseFailure", "PermissionRequest", "Notification", "Stop", "StopFailure",
        "SubagentStart", "SubagentStop",
    ]

    public enum Status: Equatable {
        case notInstalled
        case installed
        case partial        // some of our events present (e.g. an older version)
        case invalidJSON    // file exists but is not a JSON object; we refuse to touch it
    }

    public enum InstallError: Error, Equatable {
        case invalidJSON(String)
        case unexpectedStructure(String)
    }

    /// `$CLAUDE_CONFIG_DIR/settings.json`, else `~/.claude/settings.json`.
    public static func settingsURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    /// The command string: the helper path, single-quoted for the shell (paths contain spaces).
    public static func command(helperPath: String) -> String {
        "'" + helperPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func entry(event: String, helperPath: String) -> [String: Any] {
        if event == "SessionEnd" {
            return ["type": "command", "command": command(helperPath: helperPath), "timeout": 1]
        }
        return ["type": "command", "command": command(helperPath: helperPath), "async": true, "timeout": 5]
    }

    /// Settings containing only our hooks (for `claude --settings <file>`).
    public static func hooksOnlySettings(helperPath: String) -> [String: Any] {
        (try? install(into: [:], helperPath: helperPath)) ?? [:]
    }

    // MARK: - Pure transforms

    public static func install(into root: [String: Any], helperPath: String) throws -> [String: Any] {
        var out = try uninstall(from: root, helperPath: helperPath)
        var hooks = out["hooks"] as? [String: Any] ?? [:]
        for event in events {
            var groups = hooks[event] as? [Any] ?? []
            groups.append(["hooks": [entry(event: event, helperPath: helperPath)]])
            hooks[event] = groups
        }
        out["hooks"] = hooks
        return out
    }

    public static func uninstall(from root: [String: Any], helperPath: String) throws -> [String: Any] {
        guard let rawHooks = root["hooks"] else { return root }
        guard var hooks = rawHooks as? [String: Any] else {
            throw InstallError.unexpectedStructure("\"hooks\" is not an object")
        }
        for (event, value) in hooks {
            guard let groups = value as? [Any] else {
                // Not an array: not ours to judge. Leave untouched.
                continue
            }
            var kept: [Any] = []
            var changed = false
            for g in groups {
                guard var group = g as? [String: Any], let handlers = group["hooks"] as? [Any] else {
                    kept.append(g)
                    continue
                }
                let remaining = handlers.filter { !isOurs($0, helperPath: helperPath) }
                if remaining.count == handlers.count {
                    kept.append(g)
                    continue
                }
                changed = true
                if !remaining.isEmpty {
                    group["hooks"] = remaining
                    kept.append(group)
                }
            }
            guard changed else { continue }
            hooks[event] = kept.isEmpty ? nil : kept
        }
        var out = root
        out["hooks"] = hooks.isEmpty ? nil : hooks
        return out
    }

    static func isOurs(_ handler: Any, helperPath: String) -> Bool {
        guard let h = handler as? [String: Any], let cmd = h["command"] as? String else { return false }
        return cmd.contains(helperPath)
    }

    public static func status(of root: [String: Any], helperPath: String) -> Status {
        guard let hooks = root["hooks"] as? [String: Any] else { return .notInstalled }
        var found = 0, exact = 0
        for event in events {
            let groups = hooks[event] as? [Any] ?? []
            let ours = groups.flatMap { g in
                ((g as? [String: Any])?["hooks"] as? [Any] ?? []).filter { isOurs($0, helperPath: helperPath) }
            }
            if !ours.isEmpty { found += 1 }
            if ours.count == 1, let h = ours[0] as? [String: Any],
               NSDictionary(dictionary: h).isEqual(to: entry(event: event, helperPath: helperPath)) {
                exact += 1
            }
        }
        if found == 0 { return .notInstalled }
        // Missing events or changed definitions read as partial; reinstalling fixes them.
        return exact == events.count ? .installed : .partial
    }

    // MARK: - File operations

    /// Reads the settings file. A missing or empty file is an empty object.
    public static func read(_ url: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw InstallError.invalidJSON(url.path)
        }
        guard let dict = obj as? [String: Any] else { throw InstallError.invalidJSON(url.path) }
        return dict
    }

    public static func fileStatus(_ url: URL, helperPath: String) -> Status {
        guard let root = try? read(url) else { return .invalidJSON }
        return status(of: root, helperPath: helperPath)
    }

    /// Installs our hooks into the file. Returns the backup URL if the file was modified
    /// (nil when nothing changed or the file did not exist before).
    @discardableResult
    public static func installFile(_ url: URL, helperPath: String, now: Date = Date()) throws -> URL? {
        let root = try read(url)
        return try write(try install(into: root, helperPath: helperPath), original: root, to: url, now: now)
    }

    @discardableResult
    public static func uninstallFile(_ url: URL, helperPath: String, now: Date = Date()) throws -> URL? {
        let root = try read(url)
        return try write(try uninstall(from: root, helperPath: helperPath), original: root, to: url, now: now)
    }

    private static func write(_ new: [String: Any], original: [String: Any], to url: URL, now: Date) throws -> URL? {
        if NSDictionary(dictionary: new).isEqual(to: original) && FileManager.default.fileExists(atPath: url.path) {
            return nil  // idempotent: nothing to change
        }
        // Write through a symlink (dotfile setups) instead of replacing it.
        let target = url.resolvingSymlinksInPath()
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        var backup: URL?
        if fm.fileExists(atPath: target.path) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"
            let b = target.deletingLastPathComponent()
                .appendingPathComponent(target.lastPathComponent + ".pixelterminal-backup-" + f.string(from: now))
            if !fm.fileExists(atPath: b.path) { try fm.copyItem(at: target, to: b) }
            backup = b
        }
        let data = try JSONSerialization.data(withJSONObject: new, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: target, options: .atomic)
        return backup
    }
}
