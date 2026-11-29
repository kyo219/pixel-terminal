import Darwin
import Foundation
import PixelCore

/// Owns the session model: receives hook messages, watches claude processes for exit (kqueue),
/// and forgets ended sessions after a while. Main-thread only (except the socket queue hop).
@MainActor
final class AgentHub {
    private(set) var store = SessionStore()
    private var exitWatchers: [Int32: DispatchSourceProcess] = [:]
    private var server: EventServer?
    /// Called after every change.
    var onChange: (() -> Void)?
    /// Called when a session appears for the first time (used to auto-open the office pane).
    var onSessionCreated: ((AgentSession) -> Void)?

    /// Ended sessions stay visible this long, then are removed.
    static let endedRetention: TimeInterval = 30 * 60

    var socketPath: String? { server?.path }

    private let logURL: URL? = ProcessInfo.processInfo.environment["PIXELTERM_LOG_EVENTS"].map { URL(fileURLWithPath: $0) }

    func start() {
        server = EventServer { [weak self] data in
            // Socket queue: parse here, hand the result to the main thread.
            let event = ClaudeHookAdapter.parse(message: data)
            DispatchQueue.main.async { self?.log(data, event); if let event { self?.apply(event) } }
        }
        if server == nil { NSLog("PixelTerminal: could not open the event socket") }
    }

    func stop() { server?.stop() }

    private func log(_ data: Data, _ event: AgentEvent?) {
        guard let logURL else { return }
        var line = data
        if line.last != 0x0A { line.append(0x0A) }
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    func apply(_ event: AgentEvent) {
        let existed = store.sessions[event.sessionID] != nil
        guard store.apply(event, isAlive: Self.isAlive) else { return }
        if let s = store.sessions[event.sessionID] {
            watchExit(s.pid)
            if !existed { onSessionCreated?(s) }
            if s.isEnded { scheduleRemoval(s.id) }
        }
        for s in store.orderedSessions where s.isEnded { scheduleRemoval(s.id) }
        onChange?()
    }

    func paneClosed(_ paneID: String) {
        let ended = store.endSessions(inPane: paneID)
        ended.forEach(scheduleRemoval)
        if !ended.isEmpty { onChange?() }
    }

    func dismiss(_ sessionID: String) {
        store.remove(sessionID: sessionID)
        onChange?()
    }

    static func isAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// Fallback end detection when no SessionEnd arrives (crash, kill, terminal closed).
    private func watchExit(_ pid: Int32) {
        guard pid > 0, exitWatchers[pid] == nil else { return }
        guard Self.isAlive(pid) else { processExited(pid); return }
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.processExited(pid) }
        }
        exitWatchers[pid] = src
        src.resume()
    }

    private func processExited(_ pid: Int32) {
        exitWatchers.removeValue(forKey: pid)?.cancel()
        var changed = false
        for s in store.orderedSessions where s.pid == pid && !s.isEnded {
            store.end(sessionID: s.id)
            scheduleRemoval(s.id)
            changed = true
        }
        if changed { onChange?() }
    }

    private var removalScheduled: Set<String> = []
    private func scheduleRemoval(_ id: String) {
        guard !removalScheduled.contains(id) else { return }
        removalScheduled.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.endedRetention) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.removalScheduled.remove(id)
                guard let ended = self.store.sessions[id]?.endedAt else { return }
                if Date().timeIntervalSince(ended) >= Self.endedRetention - 1 {
                    self.store.remove(sessionID: id)
                    self.onChange?()
                } else {
                    self.scheduleRemoval(id)  // revived and ended again meanwhile
                }
            }
        }
    }
}
