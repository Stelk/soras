import Foundation

/// Accepts one client at a time on 127.0.0.1:port; the newest connection replaces the older one.
final class LoopbackServer {
    private let port: UInt16
    private let serve: (_ fd: Int32, _ live: () -> Bool) -> Void
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var current: Int32 = -1
    private var generation = 0

    init(port: UInt16, serve: @escaping (Int32, () -> Bool) -> Void) {
        self.port = port
        self.serve = serve
    }

    /// nil on success, otherwise what failed
    func start() -> String? {
        stop()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket: \(String(cString: strerror(errno)))" }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = Wire.loopback(port)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0, listen(fd, 4) == 0 else {
            let why = String(cString: strerror(errno))
            close(fd)
            return "port \(port): \(why)"
        }
        lock.withLock { listener = fd }
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
        return nil
    }

    func stop() {
        lock.withLock {
            generation += 1
            if current >= 0 { shutdown(current, SHUT_RDWR) }   // its own thread closes it
            if listener >= 0 { close(listener); listener = -1 }
        }
    }

    private func acceptLoop(_ listening: Int32) {
        while true {
            let fd = accept(listening, nil, nil)
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            Wire.tune(fd)
            let mine: Int = lock.withLock {
                generation += 1
                if current >= 0 { shutdown(current, SHUT_RDWR) }
                current = fd
                return generation
            }
            let t = Thread { [self] in
                serve(fd) { self.lock.withLock { self.generation == mine } }
                lock.withLock {
                    if current == fd { current = -1 }
                    close(fd)
                }
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
    }
}
