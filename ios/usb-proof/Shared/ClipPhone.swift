// The phone's side of Soras's three links, with a recorded clip in place of a PC's stream.
// The messages are those of the Android app (InputTap.java, MacBrowse.java, RemoteSettings.java) and of
// selucid/tools/fake_phone.py: one pretend computer, with one app that "streams" the clip in a loop.

import Foundation

final class ClipPhone {
    struct Status {
        var linked = false, streaming = false, video = false, audio = false
        var frames = 0, skipped = 0, keys = 0, clicks = 0, moves = 0
        var last = ""
    }

    static let hostID = "5A0C1109-0000-4000-8000-000000000001"
    static let appID = 1

    private let clip: Clip
    private let lock = NSLock()
    private var state = Status()
    private var input: Int32 = -1
    private let out = NSLock()   // one whole message at a time on the input link
    private var servers: [LoopbackServer] = []
    var status: Status { lock.withLock { state } }

    init(clip: Clip, portBase: UInt16 = Wire.videoPort) {
        self.clip = clip
        servers = [
            LoopbackServer(port: portBase) { [weak self] fd, live in self?.video(fd, live) },
            LoopbackServer(port: portBase + 1) { [weak self] fd, live in self?.audio(fd, live) },
            LoopbackServer(port: portBase + 2) { [weak self] fd, live in self?.control(fd, live) },
        ]
    }

    func start() -> String? {
        for s in servers { if let problem = s.start() { stop(); return problem } }
        return nil
    }

    func stop() {
        servers.forEach { $0.stop() }
        lock.withLock { state.streaming = false }
    }

    private func note(_ change: (inout Status) -> Void) { lock.withLock { change(&state) } }
    private var streaming: Bool { lock.withLock { state.streaming } }

    // MARK: video and audio

    private static func sleep(until due: UInt64) {
        let now = Wire.now()
        if due > now { usleep(UInt32(min(due - now, 1_000_000_000) / 1000)) }
    }

    private func video(_ fd: Int32, _ live: () -> Bool) {
        note { $0.video = true }
        defer { note { $0.video = false } }
        while live() {
            // (a Mac that went away is noticed by the next write)
            guard streaming else { usleep(50_000); continue }
            var start = Wire.now(), n = 0
            while live(), streaming {
                let due = start + UInt64(n) * 1_000_000_000 / UInt64(clip.fps)
                Self.sleep(until: due)
                // far behind: begin again from the key frame, as the real app will ask the PC for one
                if Wire.now() > due + 100_000_000 {
                    note { $0.skipped += 1 }
                    start = Wire.now(); n = 0
                    continue
                }
                guard Wire.writeFully(fd, clip.frames[n % clip.frames.count]) else { return }
                n += 1
                note { $0.frames += 1 }
            }
        }
    }

    /// A short, quiet beep every second
    private func audio(_ fd: Int32, _ live: () -> Bool) {
        var hello = Array("MOONAUD1".utf8) + [UInt8](repeating: 0, count: 8)
        Wire.put(UInt32(48000), into: &hello, at: 8)
        Wire.put(UInt32(2), into: &hello, at: 12)
        guard Wire.writeFully(fd, hello) else { return }
        note { $0.audio = true }
        defer { note { $0.audio = false } }
        let packet = 240   // 5 ms
        var start = Wire.now(), n = 0
        while live() {
            guard streaming else { usleep(50_000); start = Wire.now(); n = 0; continue }
            Self.sleep(until: start + UInt64(n) * 5_000_000)
            var b = [UInt8](repeating: 0, count: 4 + packet * 4)
            Wire.put(UInt32(packet * 4), into: &b, at: 0)
            for i in 0..<packet {
                let t = (n * packet + i) % 48000
                let v = t < 4800 ? Int16(1600 * sin(Double(t) * 2 * .pi * 660 / 48000) * sin(Double(t) * .pi / 4800)) : 0
                for c in 0..<2 {
                    b[4 + i * 4 + c * 2] = UInt8(truncatingIfNeeded: v)
                    b[5 + i * 4 + c * 2] = UInt8(truncatingIfNeeded: v >> 8)
                }
            }
            guard Wire.writeFully(fd, b) else { return }
            n += 1
        }
    }

    // MARK: input and control

    private func send(_ bytes: [UInt8]) {
        out.withLock {
            let fd = lock.withLock { input }
            if fd >= 0 { _ = Wire.writeFully(fd, bytes) }
        }
    }

    private func send(_ type: UInt8, json: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return }
        var head = [type, 0, 0, 0, 0]
        Wire.put(UInt32(body.count), into: &head, at: 1)
        send(head + [UInt8](body))
    }

    private func sendConfig() {
        var b = [UInt8](repeating: 0, count: 14)
        let bytes = clip.frames.reduce(0) { $0 + $1.count }
        b[0] = 4
        Wire.put(UInt16(clip.width), into: &b, at: 1)
        Wire.put(UInt16(clip.height), into: &b, at: 3)
        Wire.put(UInt16(clip.fps), into: &b, at: 5)
        Wire.put(UInt32(bytes * 8 * clip.fps / clip.frames.count / 1000), into: &b, at: 7)
        b[11] = 0; b[12] = 16   // MacBook Pro, 16 inch
        b[13] = 0x01 | (streaming ? 0x02 : 0) | 0x20 | 0x80   // knows messages 14 and up, and 18
        send(b)
    }

    private func setStreaming(_ on: Bool) { note { $0.streaming = on }; sendConfig() }

    private func hosts() -> [String: Any] {
        ["type": "hosts", "ready": true, "screenOff": false, "locked": false, "lockOk": false,
         "hosts": [["uuid": Self.hostID, "name": "Recorded clip", "state": "ONLINE", "paired": true,
                    "running": streaming ? Self.appID : 0, "address": "this iPhone", "mac": true, "vdisplay": true] as [String: Any]]]
    }

    private func browse(_ r: [String: Any]) {
        let host = r["host"] as? String ?? "", app = r["app"] as? Int ?? 0
        switch r["op"] as? String {
        case "apps":
            send(13, json: ["type": "apps", "host": host, "running": streaming ? Self.appID : 0,
                            "apps": [["id": Self.appID, "name": "Desktop", "hdr": false] as [String: Any]]])
        case "art": send(13, json: ["type": "art", "host": host, "app": app, "error": "no picture"])
        case "start":
            let ok = host == Self.hostID && app == Self.appID
            send(13, json: ["type": "start", "host": host, "app": app, "result": ok ? "started" : "noComputer"])
            if ok { setStreaming(true); send(13, json: hosts()) }
        case "quit":
            setStreaming(false)
            send(13, json: ["type": "quit", "host": host, "result": "quit"])
            send(13, json: hosts())
        default: send(13, json: hosts())
        }
    }

    private func control(_ fd: Int32, _ live: () -> Bool) {
        lock.withLock { input = fd; state.linked = true }
        defer { lock.withLock { if input == fd { input = -1; state.linked = false } } }
        sendConfig()
        let stats = Thread { [weak self] in
            while let self, self.lock.withLock({ self.input == fd }) {
                if self.streaming {
                    var b = [UInt8](repeating: 0, count: 17)
                    b[0] = 10; b[5] = 3; b[16] = 1
                    Wire.put(UInt16(self.clip.fps), into: &b, at: 12)
                    self.send(b)
                }
                Foundation.sleep(1)
            }
        }
        stats.start()
        let fixed: [UInt8: Int] = [1: 4, 2: 4, 3: 2, 4: 2, 5: 17, 6: 10, 7: 2, 8: 10, 9: 1, 12: 0, 14: 8, 16: 0, 17: 5, 18: 1]
        while live(), let type = Wire.readFully(fd, 1)?[0] {
            let body: [UInt8]
            if let n = fixed[type] {
                guard let b = n == 0 ? [] : Wire.readFully(fd, n) else { return }
                body = b
            } else if [11, 13, 15].contains(type) {
                guard let h = Wire.readFully(fd, 4) else { return }
                let n = Int(Wire.get(UInt32.self, from: h, at: 0))
                guard n <= 16 << 20, let b = n == 0 ? [] : Wire.readFully(fd, n) else { return }
                body = b
            } else { return }   // unknown: the link ends, as on Android
            switch type {
            case 1: note { $0.keys += 1; $0.last = String(format: "key 0x%02X %@", body[3], body[0] == 3 ? "down" : "up") }
            case 2, 14: note { $0.moves += 1 }
            case 3: note { $0.clicks += 1; $0.last = "mouse button \(body[1]) \(body[0] == 7 ? "down" : "up")" }
            case 11: send(11, json: ["ok": true, "streaming": streaming, "dirty": 0, "restart": false, "cats": [] as [Any]])
            case 12:
                let was = streaming
                send([12, was ? 1 : 0])
                if was { setStreaming(false); send([12, 2]); send(13, json: hosts()) }
            case 13: browse((try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:])
            case 15: send([16, 1])
            default: break
            }
        }
    }
}
