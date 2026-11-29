import AppKit
import PixelCore

// CLI helpers (no UI):
//   --print-hooks-settings   print a settings JSON with only our hooks (for `claude --settings <file>`)
let args = CommandLine.arguments
if args.contains("--print-hooks-settings") {
    let json = ClaudeSettingsInstaller.hooksOnlySettings(helperPath: HookHelper.installedPath.path)
    let data = try! JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    FileHandle.standardOutput.write(data + Data("\n".utf8))
    exit(0)
}

let launchStart = CFAbsoluteTimeGetCurrent()

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
