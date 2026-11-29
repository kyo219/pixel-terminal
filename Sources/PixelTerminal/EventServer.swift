import Darwin
import Foundation

/// Unix domain socket listener. One message per connection, framed by EOF.
/// Event-driven (DispatchSource); reads and parsing happen off the main thread.
final class EventServer {
    let path: String
    private let queue = DispatchQueue(label: "PixelTerminal.EventServer")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [Int: (fd: Int32, source: DispatchSourceRead, data: Data)] = [:]
    private var nextToken = 0
    private let onMessage: (Data) -> Void
    private static let maxMessage = 16 * 1024 * 1024
    private static let maxClients = 64

    static var runDir: URL { HookHelper.supportDir.appendingPathComponent("run") }

    /// `onMessage` is called on the server's background queue.
    init?(onMessage: @escaping (Data) -> Void) {
        self.onMessage = onMessage
        let dir = Self.runDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        Self.removeStaleSockets(in: dir)
        var p = dir.appendingPathComponent("\(getpid()).sock").path
        if p.utf8.count >= 104 {  // sun_path limit; fall back to a short per-user temp path
            p = (NSTemporaryDirectory() as NSString).appendingPathComponent("pixelterm-\(getpid()).sock")
        }
        path = p
        guard start() else { return nil }
    }

    deinit { stop() }

    /// Removes sockets left by app instances that are no longer running.
    static func removeStaleSockets(in dir: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasSuffix(".sock") {
            guard let pid = Int32(name.dropLast(5)), pid != getpid() else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                unlink(dir.appendingPathComponent(name).path)
            }
        }
    }

    private func start() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        unlink(path)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            _ = path.withCString { strncpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), $0, buf.count - 1) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0, chmod(path, 0o600) == 0, listen(fd, 32) == 0 else {
            close(fd)
            return false
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptAll() }
        src.resume()
        acceptSource = src
        return true
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        for (_, c) in clients { c.source.cancel() }
        clients.removeAll()
        unlink(path)
    }

    private func acceptAll() {
        while true {
            let c = accept(listenFD, nil, nil)
            if c < 0 { return }
            if clients.count >= Self.maxClients { close(c); continue }
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) | O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            nextToken += 1
            let token = nextToken  // fds get reused; tokens don't
            let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: queue)
            src.setEventHandler { [weak self] in self?.read(token) }
            src.setCancelHandler { close(c) }
            clients[token] = (c, src, Data())
            src.resume()
            // A client that never finishes is dropped after a few seconds.
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish(token, deliver: false) }
        }
    }

    private func read(_ token: Int) {
        guard let fd = clients[token]?.fd else { return }
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                clients[token]?.data.append(buf, count: n)
                if (clients[token]?.data.count ?? 0) > Self.maxMessage { finish(token, deliver: false); return }
                continue
            }
            if n == 0 { finish(token, deliver: true); return }
            if errno == EAGAIN || errno == EINTR { return }
            finish(token, deliver: false)
            return
        }
    }

    private func finish(_ token: Int, deliver: Bool) {
        guard let c = clients.removeValue(forKey: token) else { return }
        c.source.cancel()
        if deliver, !c.data.isEmpty { onMessage(c.data) }
    }
}
