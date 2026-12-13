// The phone's side of Soras's three links: the PC's compressed video, its sound, and the control messages
// (the computer list, start and end). The Mac reaches them through the cable (usbmuxd), so they only
// listen on 127.0.0.1. The messages are those of the Android app (VideoTap, AudioTap, InputTap, MacBrowse).

import Network
import UIKit

private let logQueue = DispatchQueue(label: "soras.log")
private let logFile = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("soras.log")

/// Also into a file on the phone, since the cable that a test pulls carries the console too. Events only: no
/// addresses, keys or clipboard text.
func sorasLog(_ format: String, _ args: CVarArg...) {
    let text = String(format: format, arguments: args)
    NSLog("%@", text)
    let line = Data("\(Date().formatted(.iso8601)) \(text)\n".utf8)
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logFile) {
            defer { try? h.close() }
            if let end = try? h.seekToEnd(), end < 1 << 20 { try? h.write(contentsOf: line); return }
        }
        try? line.write(to: logFile)   // (new, or begun again after 1 MB)
    }
}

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
    /// The PC's clipboard text, nil when it gave none; never on the main thread.
    func sorasClipboard(_ host: String) -> String?
    /// True when the PC took the text; never on the main thread.
    func sorasSetClipboard(_ host: String, text: String) -> Bool
}

@objcMembers
final class SorasLink: NSObject {
    static let shared = SorasLink()

    weak var browser: SorasBrowser?

    private let state = NSLock()
    private var streaming = false, streamHost = "", streamApp = 0
    private var restart: UUID?            // the stream is being started again with new settings
    private var comeback = Comeback()
    private var cellular = false, online = true, streamCellular = false
    private var minute = (ticks: 0, seconds: 0, frames: 0, lost: 0)   // for the log line of long tests
    private var networkSince: UInt64 = 0, macSeen = Wire.now()
    private var pads = Pads()
    private var swapAltWin = SorasStream.saved().swapAltWin, macAV1 = true
    private var starting: [String: Any]?   // the Mac waits for the result of this start
    private var config = SorasStream.saved()
    private let settings = SorasSettings()
    private let settingsQueue = DispatchQueue(label: "soras.settings", qos: .userInitiated)
    private let clipboardQueue = DispatchQueue(label: "soras.clipboard", qos: .userInitiated)
    private var wantsHosts = false, pushQueued = false, running = false

    private let video = Link(), audio = Link(), control = Link()
    private var servers: [LoopbackServer] = []
    private let curtain = SorasCurtain()
    private let path = NWPathMonitor(), wifi = NWPathMonitor(requiredInterfaceType: .wifi)
    private var wifiThere = true, pathThere = true   // (recovery queue only)
    private let recovery = DispatchQueue(label: "soras.recovery", qos: .userInitiated)
    private var clock: DispatchSourceTimer?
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
        /// Returns once no thread is writing to it any more, so the server may close it. False when a newer one took over.
        @discardableResult func close(_ old: Int32) -> Bool { lock.withLock { if fd == old { fd = -1; return true }; return false } }

        var connected: Bool { lock.withLock { fd >= 0 } }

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
        // Wi-Fi is watched on its own: with a VPN on, the path in use names the tunnel, not what carries it
        wifi.pathUpdateHandler = { [self] p in wifiThere = p.status == .satisfied; networkChanged() }
        path.pathUpdateHandler = { [self] p in pathThere = p.status == .satisfied; networkChanged() }
        wifi.start(queue: recovery)
        path.start(queue: recovery)
        let t = DispatchSource.makeTimerSource(queue: recovery)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        clock = t
        center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
        open()
    }

    func open() {
        // the phone must not lock by itself while Soras is open: iOS would close the links
        UIApplication.shared.isIdleTimerDisabled = true
        guard !running else { return changed() }
        running = true
        for s in servers { if let problem = s.start() { sorasLog("Soras: %@", problem) } }
    }

    /// iOS takes the sockets back while the app is away, so they are closed now and opened again on return
    func background() {
        running = false
        servers.forEach { $0.stop() }
    }

    // MARK: video and sound, called from Moonlight's own threads

    private func serveVideo(_ fd: Int32) {
        sorasLog("Soras: video connected")
        defer { sorasLog("Soras: video link ended") }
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

    /// Moonlight prepares a stream: it gets Soras's own settings, since the Mac's screen and decoder count
    func prepare(_ stream: StreamConfiguration, host: String, app: Int) {
        let (s, av1) = state.withLock { () -> (SorasStream, Bool) in
            let s = SorasStream.saved().on(cellular: cellular)
            streamHost = host; streamApp = app; config = s; streamCellular = cellular
            if starting?["recover"] == nil { comeback = Comeback() }   // something else is started: nothing to go back to
            return (s, macAV1)
        }
        stream.width = Int32(s.width)
        stream.height = Int32(s.height)
        stream.frameRate = Int32(s.fps)
        stream.bitRate = Int32(s.kbps)
        var formats = VIDEO_FORMAT_H264
        if s.codec != "h264" { formats |= VIDEO_FORMAT_H265 }
        if s.codec == "auto" && av1 { formats |= VIDEO_FORMAT_AV1_MAIN8 }
        stream.supportedVideoFormats = Int32(formats)
    }

    func streamStarted() {
        state.withLock { comeback = Comeback(host: streamHost, app: streamApp); macSeen = Wire.now() }
        let (kbps, cell) = state.withLock { (config.kbps, streamCellular) }
        sorasLog("Soras: streaming at %d Mbps on %@%@", kbps / 1000, cell ? "cellular" : "Wi-Fi", Utils.isActiveNetworkVPN() ? " with a VPN" : "")
        setStreaming(true)
        // the new session knows none of the controllers the Mac told about before
        state.withLock { pads }.arrived.values.forEach(Self.sendArrival)
        if var out = takeStart(), out["restart"] == nil, out["recover"] == nil { out["result"] = "started"; answer(13, out) }
    }

    /// The stream broke off by itself. True when it is started again, so nobody needs to be told.
    func streamBroke() -> Bool {
        state.withLock {
            guard comeback.host != nil, restart == nil else { return false }
            if comeback.since == nil { comeback.since = Wire.now() }
            starting = nil
            return true
        }
    }

    /// It ended because somebody wanted it to: on the PC, or with a swipe on the phone
    func streamLeft() {
        state.withLock { comeback = Comeback() }
        sendConfig()
    }

    /// True when the Mac asked for this stream: it shows the reason, so the phone need not
    func streamFailed(_ message: String) -> Bool {
        guard let start = takeStart() else { return false }
        if start["recover"] != nil { sorasLog("Soras: not back yet: %@", message); return true }   // tick tries again
        answer(13, ["type": "error", "message": message])
        return true
    }

    private func takeStart() -> [String: Any]? { state.withLock { let s = starting; starting = nil; return s } }

    func streamEnded() {
        state.withLock {   // (iOS took the app off the screen: the stream goes on when it is back)
            if streaming, comeback.host != nil, comeback.since == nil, restart == nil { comeback.since = Wire.now() }
        }
        setStreaming(false)
    }

    // MARK: getting a broken stream back

    /// The stream to return to. The PC keeps its session, so the running app goes on where it was.
    private struct Comeback {
        var host: String?, app = 0
        var since: UInt64?          // broken since then; nil while the stream runs
        var tried: UInt64?          // a start is under way since then
        var next: UInt64 = 0, tries = 0
    }
    private static let second: UInt64 = 1_000_000_000

    /// Once a second, on the recovery queue
    private func tick() {
        let now = Wire.now(), s = Self.second
        let linked = control.connected
        logMinute(linked)
        DispatchQueue.main.async { self.curtain.tick(linked: linked) }
        guard let browser else { return }
        let (on, back, busy) = state.withLock { () -> (Bool, Comeback, Bool) in
            if linked { macSeen = now }
            return (streaming, comeback, restart != nil)
        }
        if busy { return }
        if on {
            // no Mac for two minutes: the PC need not send pictures to nobody (and use up cellular data)
            let alone = state.withLock { now - macSeen > 120 * s }
            // another network: the old connection would only break off after a while, and the bitrate differs
            let moved = state.withLock { online && cellular != streamCellular && now - networkSince > 3 * s }
            guard back.host != nil, alone || moved else { return }
            sorasLog("Soras: %@", alone ? "the Mac is gone, pausing the stream" : "the network changed, connecting again")
            state.withLock { comeback.since = now }
            return DispatchQueue.main.sync { browser.sorasCloseStream() }
        }
        guard let host = back.host, let since = back.since else { return }
        if now - since > 1800 * s { return giveUp(nil) }
        if let tried = back.tried {
            if state.withLock({ starting != nil }) {
                if now - tried < 30 * s { return }
                _ = takeStart()
                DispatchQueue.main.sync { browser.sorasCloseStream() }
            }
            return state.withLock {
                comeback.tried = nil
                comeback.tries += 1
                comeback.next = now + UInt64(min(comeback.tries, 5)) * s
            }
        }
        guard linked, now >= back.next, state.withLock({ online }) else { return }
        enum Next { case wait, start, stop(String) }
        let next: Next = DispatchQueue.main.sync {
            guard browser.sorasReady() else { return .wait }
            switch browser.sorasProblem(host, app: back.app, quitOther: false)?["result"] as? String {
            case nil: break
            case "busy", "noComputer", "notPaired": return .stop("The stream broke off, and the PC now runs something else")
            default: return .wait
            }
            let running = browser.sorasHosts().first { $0["uuid"] as? String == host }?["running"] as? Int
            return running == back.app ? .start : .stop("The stream broke off, and the session on the PC has ended")
        }
        switch next {
        case .wait: return
        case .stop(let why): return giveUp(why)
        case .start: break
        }
        let go = state.withLock { () -> Bool in
            guard comeback.since != nil, starting == nil else { return false }   // ("end session" came in between)
            comeback.tried = now
            starting = ["recover": true]
            return true
        }
        guard go else { return }
        sorasLog("Soras: going back to the stream, try %d", back.tries + 1)
        DispatchQueue.main.sync { browser.sorasStart(host, app: back.app) }
    }

    /// Heat, battery and lost frames once a minute, to judge a long session by
    private func logMinute(_ linked: Bool) {
        let m = state.withLock { () -> (ticks: Int, seconds: Int, frames: Int, lost: Int)? in
            minute.ticks += 1
            guard minute.ticks >= 60 else { return nil }
            defer { minute = (0, 0, 0, 0) }
            return minute
        }
        guard let m else { return }
        let heat = ["normal", "fair", "serious", "critical"][min(ProcessInfo.processInfo.thermalState.rawValue, 3)]
        DispatchQueue.main.async {
            UIDevice.current.isBatteryMonitoringEnabled = true
            sorasLog("Soras: minute: heat %@, battery %d%%, frames %d in %d s, lost %d, Mac %@", heat,
                  Int(UIDevice.current.batteryLevel * 100), m.frames, m.seconds, m.lost, linked ? "there" : "gone")
        }
    }

    private func networkChanged() {
        let cell = !wifiThere
        state.withLock {
            if pathThere && cell != cellular {
                sorasLog("Soras: on %@", cell ? "cellular" : "Wi-Fi")
                cellular = cell
                networkSince = Wire.now()
            }
            if pathThere != online { sorasLog("Soras: network %@", pathThere ? "there" : "gone") }
            online = pathThere
        }
    }

    private func giveUp(_ why: String?) {
        sorasLog("Soras: not going back to the stream. %@", why ?? "It broke off too long ago")
        state.withLock { comeback = Comeback() }
        sendConfig()
        if let why { answer(13, ["type": "error", "message": why]) }
    }

    private func setStreaming(_ on: Bool) {
        let was: Bool = state.withLock { let w = streaming; streaming = on; return w }
        if was != on { sendConfig() }
        changed()
    }

    private func sendConfig() {
        // (while a broken stream is on its way back it still counts as running: the Mac keeps the last picture)
        let (c, on) = state.withLock { (config, streaming || comeback.since != nil) }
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

    /// Rumble for the controller on the Mac: type 1 the two motors, 2 the triggers
    func sendRumble(_ type: UInt8, controller: UInt16, a: UInt16, b: UInt16) {
        var m: [UInt8] = [type, UInt8(truncatingIfNeeded: controller), 0, 0, 0, 0]
        Wire.put(a, into: &m, at: 2)
        Wire.put(b, into: &m, at: 4)
        control.send(m)
    }

    /// Once a second, from the video thread. Host latencies in 0.1 ms.
    func sendStats(rtt: Int, variance: Int, host: Int, hostMin: Int, hostMax: Int, received: Int, lost: Int) {
        state.withLock { minute.seconds += 1; minute.frames += received; minute.lost += lost }
        var b = [UInt8](repeating: 0, count: 17)
        func put(_ v: Int, _ at: Int) { Wire.put(UInt16(clamping: v), into: &b, at: at) }
        b[0] = 10; put(hostMin, 1); put(hostMax, 3)
        b[5] = 3; put(rtt, 6); put(variance, 8); put(host, 10); put(received, 12); put(lost, 14)
        b[16] = 1
        control.send(b)
    }

    // MARK: control

    private func answer(_ type: UInt8, _ json: [String: Any]) {
        if let body = try? JSONSerialization.data(withJSONObject: json) { send(type, body) }
    }
    private func send(_ type: UInt8, _ body: Data) {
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
        sorasLog("Soras: control connected")
        control.open(fd)
        var held = Held()
        defer {
            let last = control.close(fd)
            // the cable was pulled with a key, button or stick held: without this it would stay so on the PC
            // (not when the Mac is already back: what it holds and has connected now comes over the new link)
            if last {
                let gone = state.withLock { let p = pads; pads = Pads(); return p }
                if state.withLock({ streaming }) { for n in gone.arrived.keys { LiSendMultiControllerEvent(n, 0, 0, 0, 0, 0, 0, 0, 0) } }
            }
            if last, state.withLock({ streaming }) {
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
                sorasLog("Soras: unknown message %d", Int(type))
                return
            }
            switch type {
            case 12: endSession()
            case 13:
                let request = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
                work.async { self.browse(request) }
            case 1, 2, 3, 4, 7, 14: if state.withLock({ streaming }) { input(type, body, &held) }
            case 5, 6: gamepad(type, body)
            case 8:
                let size = (Wire.get(UInt16.self, from: body, at: 0), Wire.get(UInt16.self, from: body, at: 2))
                let fps = Wire.get(UInt16.self, from: body, at: 4), kbps = Wire.get(UInt32.self, from: body, at: 6)
                settingsQueue.async { [self] in
                    let old = SorasStream.saved()
                    var new = old
                    guard new.setSize(Int(size.0), Int(size.1)), new.setFps(Int(fps)) else { return sendConfig() }
                    let cell = state.withLock { cellular }
                    new.setKbps(Int(kbps), cellular: cell)
                    new.save()
                    // the Mac waits for a restart, so there is one even when nothing changed
                    if !restartStream(quit: new.needsQuit(from: old)) { state.withLock { config = new.on(cellular: cell) }; sendConfig() }
                }
            case 11:
                let request = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
                settingsQueue.async { self.answer(11, self.settings.handle(request, self.settingsHost())) }
            case 15: clipboardQueue.async { self.control.send([16, self.clipboard { $0.sorasSetClipboard($1, text: String(decoding: body, as: UTF8.self)) } == true ? 1 : 0]) }
            case 16: clipboardQueue.async { if let text = self.clipboard({ $0.sorasClipboard($1) }) ?? nil, !text.isEmpty, text.utf8.count <= 16 << 20 { self.send(15, Data(text.utf8)) } }
            case 18: state.withLock { macAV1 = body[0] != 0 }
            default: break                   // 9 is not used any more; 17, the split screen, is not on the iPhone
            }
        }
    }

    private struct Held { var keys = Set<Int16>(), buttons = Set<Int32>() }

    /// The Mac's keyboard and mouse, straight on to the PC
    private func input(_ type: UInt8, _ b: [UInt8], _ held: inout Held) {
        func i16(_ at: Int) -> Int16 { Wire.get(Int16.self, from: b, at: at) }
        switch type {
        case 1:
            var key = i16(2), modifiers = b[1]
            let down = Int32(b[0]) == KEY_ACTION_DOWN
            if state.withLock({ swapAltWin }) {
                let other: [UInt8: UInt8] = [0xA4: 0x5B, 0xA5: 0x5C, 0x5B: 0xA4, 0x5C: 0xA5]   // left and right Alt, Windows
                if let k = other[b[3]] { key = Int16(bitPattern: UInt16(b[2]) << 8 | UInt16(k)) }
                modifiers = modifiers & ~0x0C | (modifiers & 0x04) << 1 | (modifiers & 0x08) >> 1
            }
            if down { held.keys.insert(key) } else { held.keys.remove(key) }
            LiSendKeyboardEvent(key, CChar(bitPattern: b[0]), CChar(bitPattern: modifiers))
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

    private struct Pads { var arrived: [UInt8: [UInt8]] = [:] }   // controller number → its arrival message

    /// The Mac's controllers. Their arrival is kept for a stream that starts later.
    private func gamepad(_ type: UInt8, _ b: [UInt8]) {
        let mask = Wire.get(UInt16.self, from: b, at: 1)
        let on = state.withLock {
            if type == 6 { pads.arrived[b[0]] = b }
            else if b[0] < 16 && mask & (1 << UInt16(b[0])) == 0 { pads.arrived[b[0]] = nil }   // unplugged
            return streaming
        }
        guard on else { return }
        if type == 6 { return Self.sendArrival(b) }
        func i16(_ at: Int) -> Int16 { Wire.get(Int16.self, from: b, at: at) }
        LiSendMultiControllerEvent(b[0], mask, Wire.get(Int32.self, from: b, at: 3), b[7], b[8], i16(9), i16(11), i16(13), i16(15))
    }

    private static func sendArrival(_ b: [UInt8]) {
        LiSendControllerArrivalEvent(b[0], Wire.get(UInt16.self, from: b, at: 1), b[3], Wire.get(UInt32.self, from: b, at: 4), Wire.get(UInt16.self, from: b, at: 8))
    }

    /// Runs with the PC of the running stream; nil when there is none. One at a time and in order.
    private func clipboard<T>(_ body: (SorasBrowser, String) -> T) -> T? {
        let (on, host) = state.withLock { (streaming, streamHost) }
        guard on, let browser else { return nil }
        return body(browser, host)
    }

    // MARK: settings

    private func settingsHost() -> SorasSettings.Host {
        let cell = state.withLock { cellular }
        return .init(streaming: state.withLock { streaming }, cellular: cell) { [self] new, old in
            state.withLock { swapAltWin = new.swapAltWin }
            if new.needsRestart(from: old, cellular: cell), restartStream(quit: new.needsQuit(from: old)) { return true }
            if !state.withLock({ streaming }) { state.withLock { config = new.on(cellular: cell) }; sendConfig() }
            return false
        }
    }

    /// Starts the running stream again with the saved settings. False when none runs.
    private func restartStream(quit: Bool) -> Bool {
        let id = UUID()
        let (on, host, app) = state.withLock { () -> (Bool, String, Int) in
            let go = streaming && restart == nil
            if go { restart = id; comeback = Comeback() }
            return (go, streamHost, streamApp)
        }
        guard on, let browser else { return false }
        work.async { [self] in
            defer { state.withLock { if restart == id { restart = nil } } }
            func fail(_ why: String) { answer(13, ["type": "error", "message": why]) }
            DispatchQueue.main.sync { browser.sorasCloseStream() }
            if quit, !browser.sorasQuit(host) { return fail("The PC did not end the session, so the stream was not started again") }
            // the old stream needs a moment to close
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.5)
                guard state.withLock({ restart == id }) else { return }   // "end session" came in between
                if DispatchQueue.main.sync(execute: { browser.sorasReady() }) {
                    state.withLock { starting = ["type": "start", "host": host, "app": app, "restart": true] }
                    return DispatchQueue.main.sync { browser.sorasStart(host, app: app) }
                }
            }
            fail("The iPhone could not start the stream again")
        }
        return true
    }

    private func endSession() {
        let (on, host) = state.withLock { () -> (Bool, String) in
            let on = streaming || comeback.since != nil
            restart = nil
            comeback = Comeback()
            return (on, streamHost)
        }
        control.send([12, on ? 1 : 0])
        guard on, let browser else { return }
        DispatchQueue.main.async { browser.sorasCloseStream() }
        work.async { self.control.send([12, browser.sorasQuit(host) ? 2 : 3]); self.sendConfig(); self.changed() }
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
