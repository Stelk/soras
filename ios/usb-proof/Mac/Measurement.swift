import Foundation

/// Receives the test stream, times every frame and reports against the design's targets.
///
/// The iPhone and the Mac have different clocks that drift apart. An echo runs beside the video; the
/// quickest echo within a few seconds of a frame gives the clock offset for it, accurate to half that
/// echo's round trip. The report prints that uncertainty.
final class Measurement {
    struct Frame { let due: UInt64, at: UInt64, bytes: Int }
    struct Ping { let at: UInt64, rtt: UInt64, offset: Int64 }

    static let latencyTargetMs = 5.0   // design document: 95th percentile

    let mbps: Int, fps: Int, seconds: Int
    let open: (UInt16) throws -> Int32
    private let lock = NSLock()
    private var pings: [Ping] = []
    private var done = false

    init(mbps: Int, fps: Int, seconds: Int, open: @escaping (UInt16) throws -> Int32) {
        self.mbps = mbps; self.fps = fps; self.seconds = seconds; self.open = open
    }

    private func pingLoop(_ fd: Int32) {
        var b = [UInt8](repeating: 0, count: 8)
        while !lock.withLock({ done }) {
            let t0 = Wire.now()
            Wire.put(t0, into: &b, at: 0)
            guard Wire.writeFully(fd, b), let r = Wire.readFully(fd, 16) else { return }
            let t1 = Wire.now(), phone = Wire.get(UInt64.self, from: r, at: 8)
            let p = Ping(at: t1, rtt: t1 - t0, offset: Int64(bitPattern: phone) - Int64(bitPattern: t0 + (t1 - t0) / 2))
            lock.withLock { pings.append(p) }
            usleep(20_000)
        }
    }

    /// The quickest echo of every one-second slot, then of the slots within 2 s around each one
    private func offsets(from start: UInt64, slots: Int) -> [Ping?] {
        var best = [Ping?](repeating: nil, count: slots)
        for p in pings where p.at >= start {
            let i = Int((p.at - start) / 1_000_000_000)
            if i < slots, best[i].map({ p.rtt < $0.rtt }) ?? true { best[i] = p }
        }
        return best.indices.map { i in
            best[max(0, i - 2)...min(slots - 1, i + 2)].compactMap { $0 }.min { $0.rtt < $1.rtt }
        }
    }

    func run() throws -> Bool {
        let echo = try open(Wire.echoPort)
        let video = try open(Wire.videoPort)
        defer { close(video) }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        for fd in [echo, video] { setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) }

        let finished = DispatchSemaphore(value: 0)
        let t = Thread { self.pingLoop(echo); close(echo); finished.signal() }
        t.qualityOfService = .userInteractive
        t.start()

        var ask = [UInt8](repeating: 0, count: 8)
        Wire.put(UInt32(mbps * 1000), into: &ask, at: 0)
        Wire.put(UInt32(fps), into: &ask, at: 4)
        guard Wire.writeFully(video, ask) else { throw MuxError(description: "the phone closed the video port") }
        print("Asking for \(mbps) Mbps at \(fps) fps for \(seconds) s")

        var frames: [Frame] = []
        frames.reserveCapacity(fps * seconds + fps)
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var problem: String?
        var start: UInt64 = 0, shown = 0, shownBytes = 0
        while true {
            guard Wire.readFully(video, 5, into: &buf) else { problem = "the stream stopped (cable, lock, or app left the screen)"; break }
            let length = Int(Wire.get(UInt32.self, from: buf, at: 0))
            guard (Wire.stampBytes...64 << 20).contains(length) else { problem = "bad frame length \(length)"; break }
            if length > buf.count { buf = [UInt8](repeating: 0, count: length) }
            guard Wire.readFully(video, length, into: &buf) else { problem = "the stream stopped (cable, lock, or app left the screen)"; break }
            let at = Wire.now()
            guard Wire.get(UInt64.self, from: buf, at: 0) == UInt64(frames.count) else { problem = "frame out of order"; break }
            if frames.isEmpty { start = at }
            frames.append(Frame(due: Wire.get(UInt64.self, from: buf, at: 8), at: at, bytes: length + 5))
            shownBytes += length + 5
            let sec = Int((at - start) / 1_000_000_000)
            if sec >= shown + 10 {
                print(String(format: "  %4d s  %6.1f Mbps", sec, Double(shownBytes) * 8 / Double(sec - shown) / 1e6))
                shown = sec; shownBytes = 0
            }
            if at - start >= UInt64(seconds) * 1_000_000_000 { break }
        }
        lock.withLock { done = true }
        finished.wait()
        return report(frames, start: start, problem: problem)
    }

    private func report(_ frames: [Frame], start: UInt64, problem: String?) -> Bool {
        if let problem { print("STOPPED EARLY: \(problem)") }
        guard frames.count > fps, let last = frames.last else { print("Too little data to report."); return false }
        let took = Double(last.at - start) / 1e9
        let rate = Double(frames.dropFirst().reduce(0) { $0 + $1.bytes }) * 8 / took / 1e6
        let offs = offsets(from: start, slots: Int(took) + 1)
        var ms: [Double] = [], uncertain = 0.0
        for f in frames {
            guard let p = offs[min(offs.count - 1, Int((f.at - start) / 1_000_000_000))] else { continue }
            ms.append(Double(Int64(bitPattern: f.at) + p.offset - Int64(bitPattern: f.due)) / 1e6)
            uncertain = max(uncertain, Double(p.rtt) / 2e6)
        }
        guard ms.count == frames.count else { print("Echo data missing for \(frames.count - ms.count) frames; latency not reported."); return false }
        ms.sort()
        func pct(_ p: Double) -> Double { ms[min(ms.count - 1, Int(Double(ms.count) * p))] }
        let late = ms.filter { $0 > 1000 / Double(fps) }.count

        print(String(format: "\nReceived    %d frames in %.1f s", frames.count, took))
        print(String(format: "Throughput  %.1f Mbps (asked for %d)", rate, mbps))
        print(String(format: "Latency     median %.2f ms, 95%% %.2f ms, 99%% %.2f ms, worst %.2f ms", pct(0.5), pct(0.95), pct(0.99), ms.last!))
        print(String(format: "            clock uncertainty up to ±%.2f ms", uncertain))
        print(String(format: "Late        %d frames took longer than one frame time (%.2f%%)", late, Double(late) * 100 / Double(ms.count)))

        let complete = problem == nil, fast = rate >= Double(mbps) * 0.98, quick = pct(0.95) + uncertain < Self.latencyTargetMs
        print("\n\(complete ? "PASS" : "FAIL")  ran the full \(seconds) s")
        print("\(fast ? "PASS" : "FAIL")  held the bitrate")
        print("\(quick ? "PASS" : "FAIL")  95% of frames under \(Int(Self.latencyTargetMs)) ms, uncertainty included")
        return complete && fast && quick
    }
}
