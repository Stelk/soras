// The phone's side: two loopback servers that stand in for the Soras video and input taps.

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

final class ProofSender {
    struct Status {
        var connected = false
        var kbps = 0
        var fps = 0
        var frames: UInt64 = 0
        var bytes: UInt64 = 0
        var connections = 0
    }

    private let lock = NSLock()
    private var state = Status()
    var status: Status { lock.withLock { state } }

    private lazy var video = LoopbackServer(port: Wire.videoPort) { [weak self] fd, live in self?.sendVideo(fd, live) }
    private lazy var echo = LoopbackServer(port: Wire.echoPort) { fd, live in
        while live(), var b = Wire.readFully(fd, 8) {
            b += [UInt8](repeating: 0, count: 8)
            Wire.put(Wire.now(), into: &b, at: 8)
            if !Wire.writeFully(fd, b) { return }
        }
    }

    func start() -> String? { video.start() ?? echo.start() }
    func stop() { video.stop(); echo.stop() }

    private func sendVideo(_ fd: Int32, _ live: () -> Bool) {
        guard let ask = Wire.readFully(fd, 8) else { return }
        let kbps = Int(Wire.get(UInt32.self, from: ask, at: 0)), fps = Int(Wire.get(UInt32.self, from: ask, at: 4))
        guard (1...2_000_000).contains(kbps), (1...1000).contains(fps) else { return }
        lock.withLock {
            state.connected = true; state.kbps = kbps; state.fps = fps
            state.frames = 0; state.bytes = 0; state.connections += 1
        }
        defer { lock.withLock { state.connected = false } }

        // Key frames are larger, as in a real stream; the average still meets the bitrate.
        let cycle = kbps * 125 * Wire.keyFrameEvery / fps
        let small = max(Wire.stampBytes, cycle / (Wire.keyFrameEvery - 1 + Wire.keyFrameScale) - 5)
        let large = small * Wire.keyFrameScale
        var buf = [UInt8](repeating: 0, count: large + 5)
        for i in 21..<buf.count { buf[i] = UInt8.random(in: 0...255) }   // (incompressible, like video)

        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let start = Wire.now()
        var n: UInt64 = 0
        while live() {
            // Frames keep their due time even when the link falls behind, so waiting counts as latency.
            let due = start + n * 1_000_000_000 / UInt64(fps)
            if due > Wire.now() { mach_wait_until(due * UInt64(timebase.denom) / UInt64(timebase.numer)) }
            let key = n % UInt64(Wire.keyFrameEvery) == 0
            let size = key ? large : small
            Wire.put(UInt32(size), into: &buf, at: 0)
            buf[4] = key ? 1 : 0
            Wire.put(n, into: &buf, at: 5)
            Wire.put(due, into: &buf, at: 13)
            if !Wire.writeFully(fd, buf, count: size + 5) { return }
            n += 1
            lock.withLock { state.frames = n; state.bytes += UInt64(size + 5) }
        }
    }
}
