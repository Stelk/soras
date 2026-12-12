// The phone's side of Soras's three links: the PC's compressed video, its sound, and the control messages
// (the computer list, start and end). The Mac reaches them through the cable (usbmuxd), so they only
// listen on 127.0.0.1. The messages are those of the Android app (VideoTap, AudioTap, InputTap, MacBrowse).

import UIKit

/// What Soras on the Mac may ask of the app's own computer list (MainFrameViewController)
@objc protocol SorasBrowser: AnyObject {
    /// A screen that can start a stream is in front. Main thread.
    func sorasReady() -> Bool
    /// The computers as the Mac expects them. Main thread.
    func sorasHosts() -> [[String: Any]]
    /// Asks the computer for its apps; waits for the network, so never on the main thread.
    func sorasApps(_ host: String) -> [String: Any]
    /// The app's picture as a file, fetched if needed; never on the main thread.
    func sorasArtPath(_ host: String, app: Int) -> String?
    /// nil when the stream can start, otherwise the result the Mac shows. Main thread.
    func sorasProblem(_ host: String, app: Int, quitOther: Bool) -> [String: Any]?
    /// Main thread.
    func sorasStart(_ host: String, app: Int)
    /// Quits the app running on the computer; never on the main thread.
    func sorasQuit(_ host: String) -> Bool
    /// Leaves the stream's screen. Main thread.
    func sorasCloseStream()
}

@objcMembers
final class SorasLink: NSObject {
    static let shared = SorasLink()

    /// The stream the Mac gets: its own screen, at the bitrate that met the latency target over USB 2
    static let width: Int32 = 3456, height: Int32 = 2234, fps: Int32 = 120, kbps: Int32 = 80_000

    weak var browser: SorasBrowser?

    private let state = NSLock()
    private var streaming = false, streamHost = ""
    private var starting: [String: Any]?   // the Mac waits for the result of this start
    private var config = (width: SorasLink.width, height: SorasLink.height, fps: SorasLink.fps, kbps: SorasLink.kbps)
    private var wantsHosts = false, pushQueued = false, running = false

    private let video = Link(), audio = Link(), control = Link()
    private var servers: [LoopbackServer] = []
    private let work = DispatchQueue(label: "soras.browse", qos: .userInitiated, attributes: .concurrent)

    private override init() {
        super.init()
        servers = [
            LoopbackServer(port: 27300) { [weak self] fd, _ in self?.serveVideo(fd) },
            LoopbackServer(port: 27301) { [weak self] fd, _ in self?.serveAudio(fd) },
            LoopbackServer(port: 27302) { [weak self] fd, live in self?.serveControl(fd, live) },
        ]
    }

    /// One connection that several threads write to. A message is written whole or the connection ends:
    /// half a message would leave the Mac reading the rest of the stream out of step.
    private final class Link {
        private let lock = NSLock()
        private var fd: Int32 = -1
        var needKey = false, asked: UInt64 = 0   // (video: only touched inside use and open)

        func open(_ new: Int32) {
            var wait = timeval(tv_sec: 1, tv_usec: 0)   // a Mac that stopped reading must not hold up the stream for longer
            setsockopt(new, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            lock.withLock { fd = new; needKey = true; asked = 0 }
        }
        /// Returns once no thread is writing to it any more, so the server may close it
        func close(_ old: Int32) { lock.withLock { if fd == old { fd = -1 } } }

        func use<T>(_ body: (Int32) -> T) -> T? { lock.withLock { fd >= 0 ? body(fd) : nil } }

        @discardableResult func send(_ p: UnsafeRawPointer, _ n: Int) -> Bool { use { Link.write($0, p, n) } ?? false }
        @discardableResult func send(_ b: [UInt8]) -> Bool { b.withUnsafeBytes { send($0.baseAddress!, $0.count) } }

        static func write(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Bool {
            var sent = 0
            while sent < n {
                let r = Darwin.send(fd, p + sent, n - sent, 0)
                if r < 0 && errno == EINTR { continue }
                if r <= 0 { shutdown(fd, SHUT_RDWR); return false }
                sent += r
            }
            return true
        }
        /// The Mac sends nothing on the video and sound links, so reading only waits for their end; tick runs now and then
        static func waitForEnd(_ fd: Int32, tick: () -> Void = {}) {
            var b = [UInt8](repeating: 0, count: 64), wait = timeval(tv_sec: 0, tv_usec: 500_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            while true {
                tick()
                let r = recv(fd, &b, b.count, 0)
                if r < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if r <= 0 { return }
            }
        }
    }

    // MARK: life of the app

    func start() {
        let center = NotificationCenter.default
        // (a system question, such as the local network one, keeps the app from becoming active, so that is not awaited)
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(open), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
        open()
    }

    func open() {
        // the phone must not lock by itself while Soras is open: iOS would close the links
        UIApplication.shared.isIdleTimerDisabled = true
        guard !running else { return changed() }
        running = true
        for s in servers { if let problem = s.start() { NSLog("Soras: %@", problem) } }
    }

    /// iOS takes the sockets back while the app is away, so they are closed now and opened again on return
    func background() {
        running = false
        servers.forEach { $0.stop() }
    }

    // MARK: video and sound, called from Moonlight's own threads

    private func serveVideo(_ fd: Int32) {
        NSLog("Soras: video connected")
        video.open(fd)
        Link.waitForEnd(fd) {
            // The PC sends nothing while its screen stands still, so a Mac that connects then would wait
            // for a picture for ever: ask for a key frame without waiting for the next frame.
            if video.use({ _ in video.needKey }) == true, state.withLock({ streaming }) { LiRequestIdrFrame() }
        }
        video.close(fd)
    }

    private func serveAudio(_ fd: Int32) {
        var hello = Array("MOONAUD1".utf8) + [UInt8](repeating: 0, count: 8)
        Wire.put(UInt32(48000), into: &hello, at: 8)
        Wire.put(UInt32(2), into: &hello, at: 12)
        guard Wire.writeFully(fd, hello) else { return }
        audio.open(fd); Link.waitForEnd(fd); audio.close(fd)
    }

    /// One frame, already cut into Soras units. Returns false when the PC has to send a key frame.
    func sendVideo(_ data: UnsafeRawPointer, length: Int, key: Bool) -> Bool {
        video.use { fd in
            if video.needKey && !key {
                // a Mac that just connected can only begin at a key frame: ask, and again if none came
                let now = Wire.now()
                if now - video.asked < 1_000_000_000 { return true }
                video.asked = now
                return false
            }
            video.needKey = !Link.write(fd, data, length)
            return true
        } ?? true
    }

    /// Interleaved 16-bit stereo. Without a Mac the sound is dropped; the phone itself stays silent.
    func sendAudio(_ pcm: UnsafeRawPointer, length: Int) {
        _ = audio.use { fd in
            var b = [UInt8](repeating: 0, count: 4 + length)
            Wire.put(UInt32(length), into: &b, at: 0)
            b.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: 4).copyMemory(from: pcm, byteCount: length) }
            return b.withUnsafeBytes { Link.write(fd, $0.baseAddress!, $0.count) }
        }
    }

    // MARK: the stream's state

    func streamWillStart(_ host: String, width: Int32, height: Int32, fps: Int32, kbps: Int32) {
        state.withLock { streamHost = host; config = (width, height, fps, kbps) }
    }

    func streamStarted() {
        setStreaming(true)
        if var out = takeStart() { out["result"] = "started"; answer(13, out) }
    }

    /// True when the Mac asked for this stream: it shows the reason, so the phone need not
    func streamFailed(_ message: String) -> Bool {
        guard takeStart() != nil else { return false }
        answer(13, ["type": "error", "message": message])
        return true
    }

    private func takeStart() -> [String: Any]? { state.withLock { let s = starting; starting = nil; return s } }

    func streamEnded() { setStreaming(false) }

    private func setStreaming(_ on: Bool) {
        let was: Bool = state.withLock { let w = streaming; streaming = on; return w }
        if was != on { sendConfig() }
        changed()
    }

    private func sendConfig() {
        let (c, on) = state.withLock { (config, streaming) }
        var b = [UInt8](repeating: 0, count: 14)
        b[0] = 4
        Wire.put(UInt16(c.width), into: &b, at: 1)
        Wire.put(UInt16(c.height), into: &b, at: 3)
        Wire.put(UInt16(c.fps), into: &b, at: 5)
        Wire.put(UInt32(c.kbps), into: &b, at: 7)
        b[11] = 0; b[12] = 16                             // MacBook Pro, 16 inch
        b[13] = 0x01 | (on ? 0x02 : 0) | 0x20 | 0x80      // knows messages 14 and up, and 18
        control.send(b)
    }

    /// Once a second, from the video thread. Host latencies in 0.1 ms.
    func sendStats(rtt: Int, variance: Int, host: Int, hostMin: Int, hostMax: Int, received: Int, lost: Int) {
        var b = [UInt8](repeating: 0, count: 17)
        func put(_ v: Int, _ at: Int) { Wire.put(UInt16(clamping: v), into: &b, at: at) }
        b[0] = 10; put(hostMin, 1); put(hostMax, 3)
        b[5] = 3; put(rtt, 6); put(variance, 8); put(host, 10); put(received, 12); put(lost, 14)
        b[16] = 1
        control.send(b)
    }

    // MARK: control

    private func answer(_ type: UInt8, _ json: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return }
        var b = [type, 0, 0, 0, 0]
        Wire.put(UInt32(body.count), into: &b, at: 1)
        control.send(b + [UInt8](body))
    }

    /// The computer list changed. Every computer is polled, so the Mac gets it at most twice a second.
    func changed() {
        DispatchQueue.main.async { [self] in
            guard !pushQueued, state.withLock({ wantsHosts }) else { return }
            pushQueued = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                pushQueued = false
                sendHosts()
            }
        }
    }

    private func sendHosts() {   // main thread
        let json: [String: Any] = ["type": "hosts", "hosts": browser?.sorasHosts() ?? [], "ready": browser?.sorasReady() ?? false,
                                   "screenOff": false, "locked": false, "lockOk": false]
        work.async { self.answer(13, json) }
    }

    private static let bodies: [UInt8: Int] = [1: 4, 2: 4, 3: 2, 4: 2, 5: 17, 6: 10, 7: 2, 8: 10, 9: 1, 12: 0, 14: 8, 16: 0, 17: 5, 18: 1]

    private func serveControl(_ fd: Int32, _ live: () -> Bool) {
        NSLog("Soras: control connected")
        control.open(fd)
        var held = Held()
        defer {
            control.close(fd)
            // the cable was pulled with a key or button down: without this it would stay down on the PC
            if state.withLock({ streaming }) {
                for k in held.keys { LiSendKeyboardEvent(k, CChar(KEY_ACTION_UP), 0) }
                for b in held.buttons { LiSendMouseButtonEvent(CChar(BUTTON_ACTION_RELEASE), b) }
            }
        }
        state.withLock { wantsHosts = false }
        sendConfig()
        while live(), let type = Wire.readFully(fd, 1)?[0] {
            let body: [UInt8]
            if let n = Self.bodies[type] {
                guard let b = n == 0 ? [] : Wire.readFully(fd, n) else { return }
                body = b
            } else if [11, 13, 15].contains(type) {
                guard let h = Wire.readFully(fd, 4) else { return }
                let n = Int(Wire.get(UInt32.self, from: h, at: 0))
                guard n <= 16 << 20, let b = n == 0 ? [] : Wire.readFully(fd, n) else { return }
                body = b
            } else {
                NSLog("Soras: unknown message %d", Int(type))
                return
            }
            switch type {
            case 12: endSession()
            case 13:
                let request = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
                work.async { self.browse(request) }
            case 15: control.send([16, 0])   // the clipboard is not passed on yet
            case 1, 2, 3, 4, 7, 14: if state.withLock({ streaming }) { input(type, body, &held) }
            default: break                   // controllers and settings come with milestone 4
            }
        }
    }

    private struct Held { var keys = Set<Int16>(), buttons = Set<Int32>() }

    /// The Mac's keyboard and mouse, straight on to the PC
    private func input(_ type: UInt8, _ b: [UInt8], _ held: inout Held) {
        func i16(_ at: Int) -> Int16 { Wire.get(Int16.self, from: b, at: at) }
        switch type {
        case 1:
            let key = i16(2)
            if Int32(b[0]) == KEY_ACTION_DOWN { held.keys.insert(key) } else { held.keys.remove(key) }
            LiSendKeyboardEvent(key, CChar(bitPattern: b[0]), CChar(bitPattern: b[1]))
        case 2: LiSendMouseMoveEvent(i16(0), i16(2))
        case 3:
            let button = Int32(b[1])
            if Int32(b[0]) == BUTTON_ACTION_PRESS { held.buttons.insert(button) } else { held.buttons.remove(button) }
            LiSendMouseButtonEvent(CChar(bitPattern: b[0]), button)
        case 4: LiSendHighResScrollEvent(i16(0))
        case 7: LiSendHighResHScrollEvent(i16(0))
        default: if i16(4) > 0 && i16(6) > 0 { LiSendMousePositionEvent(i16(0), i16(2), i16(4), i16(6)) }
        }
    }

    private func endSession() {
        let (on, host) = state.withLock { (streaming, streamHost) }
        control.send([12, on ? 1 : 0])
        guard on, let browser else { return }
        DispatchQueue.main.async { browser.sorasCloseStream() }
        work.async { self.control.send([12, browser.sorasQuit(host) ? 2 : 3]); self.changed() }
    }

    private func browse(_ r: [String: Any]) {
        let host = r["host"] as? String ?? "", app = r["app"] as? Int ?? 0
        guard let browser else { return answer(13, ["type": "error", "message": "The phone is not ready"]) }
        switch r["op"] as? String {
        case "hosts", "screenOff", "lockOff":
            state.withLock { wantsHosts = true }
            DispatchQueue.main.async { self.sendHosts() }
        case "apps": answer(13, browser.sorasApps(host))
        case "art":
            var out: [String: Any] = ["type": "art", "host": host, "app": app]
            if let path = browser.sorasArtPath(host, app: app), let jpeg = Self.poster(path) { out["jpeg"] = jpeg.base64EncodedString() }
            else { out["error"] = "no picture" }
            answer(13, out)
        case "start": start(host, app, quitOther: r["quitOther"] as? Bool ?? false, browser)
        case "quit":
            answer(13, ["type": "quit", "host": host, "result": browser.sorasQuit(host) ? "quit" : "failed"])
            changed()
        default: answer(13, ["type": "error", "message": "unknown request"])
        }
    }

    private func start(_ host: String, _ app: Int, quitOther: Bool, _ browser: SorasBrowser) {
        var out: [String: Any] = ["type": "start", "host": host, "app": app]
        if let problem = DispatchQueue.main.sync(execute: { browser.sorasProblem(host, app: app, quitOther: quitOther) }) {
            return answer(13, out.merging(problem) { $1 })
        }
        // (another app is only still running here when the Mac said to quit it)
        let other = DispatchQueue.main.sync { browser.sorasProblem(host, app: app, quitOther: false) != nil }
        if other, !browser.sorasQuit(host) { out["result"] = "notReady"; return answer(13, out) }
        state.withLock { starting = out }   // answered by streamStarted or streamFailed
        DispatchQueue.main.sync { browser.sorasStart(host, app: app) }
        changed()
    }

    /// Small enough for the link, sharp enough for a poster on the Mac
    private static func poster(_ path: String) -> Data? {
        guard let image = UIImage(contentsOfFile: path), image.size.width > 0 else { return nil }
        let w = min(image.size.width, 360), size = CGSize(width: w, height: max(1, (image.size.height * w / image.size.width).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.82) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }
}
