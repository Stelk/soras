// Selucid input: captures Mac keyboard / mouse / game controllers and sends them to the
// phone (Diana) over USB (port 27302; phone_transport.swift), which forwards them to the PC.
// See InputTap.java for the message format.

import AppKit
import SwiftUI
import GameController
import CoreHaptics
import Darwin
import Carbon.HIToolbox
import IOKit
import IOKit.hidsystem

/// For trying things with tools/fake_phone.py while a real phone is plugged in
/// (`defaults write app.selucid testPortBase -int 37300`, and the script's --port-base): the three links go to
/// those ports, which are never forwarded to a phone. Normally 27300.
let PORT_BASE: UInt16 = {
    let v = UserDefaults.standard.integer(forKey: "testPortBase")
    return v >= 1024 && v < 65000 ? UInt16(v) : 27300
}()
let TEST_PORTS = PORT_BASE != 27300
let INPUT_PORT: UInt16 = PORT_BASE + 2

// MARK: - Connection

struct PhoneStats {
    var rttMs: Int, rttVarMs: Int, hostLatencyMs: Double, received: Int, lost: Int, showHud: Bool, time: Date
    /// Lowest / highest host latency of that second (nil with an older Soras that does not send them)
    var hostMinMs: Double? = nil, hostMaxMs: Double? = nil
    var lossPercent: Double { received + lost == 0 ? 0 : Double(lost) * 100 / Double(received + lost) }
}

/// Stream settings the phone is using (sent when it connects and when they change)
struct PhoneConfig {
    var width: Int, height: Int, fps: Int, bitrateKbps: Int, model: Int, sizeInch: Int
    var statusBar: Bool, streaming: Bool
    /// The phone's "full screen style": macOS full screen instead of the borderless window over the whole display
    var macosFullScreen = false
    /// "Split screen" as saved on the phone: 0 off, 1 half of this Mac's screen, 2 that at half the pixels
    var split = 0
    /// The phone knows the newer messages (the pointer's place, clipboard text, split screen)
    var v2 = false
    /// "F1~F12를 PC로 보내기" (the phone's Mac connection settings): see FnKeyMode
    var fnKeys = false
    /// The phone knows message 18 (what this Mac can play), takes clipboard text up to 16 MB, and says
    /// which codec each video unit is in
    var v3 = false
}

final class InputSender {
    static let shared = InputSender()
    private let q = DispatchQueue(label: "moon.input")
    private var fd: Int32 = -1
    var onConnect: (() -> Void)?
    /// (type 1 = rumble / 2 = trigger rumble, controller number, a, b) — values 0…0xFFFF
    var onRumble: ((UInt8, Int, UInt16, UInt16) -> Void)?
    /// Once a second: network/host stats measured on the phone
    var onStats: ((PhoneStats) -> Void)?
    var onConfig: ((PhoneConfig) -> Void)?
    /// Answer to a settings request (JSON; see settings.swift)
    var onSettings: ((Data) -> Void)?
    /// Answer to "end session": 0 no stream was running, 1 ending now, 2 quit on the PC, 3 stopped but the quit was not confirmed
    var onEndResult: ((Int) -> Void)?
    /// The phone's computers and apps, and how starting one went (JSON; phone_browse.swift)
    var onBrowse: ((Data) -> Void)?
    /// The PC's clipboard text (asked for with sendClipboardFetch)
    var onClipboard: ((String) -> Void)?
    /// Whether the PC took the text sent with sendClipboard
    var onClipboardResult: ((Bool) -> Void)?
    /// The linked phone knows the newer messages (PhoneConfig.v2); false again when the link drops
    private(set) var v2 = false
    /// USB input link to the phone is up
    var linked: Bool { q.sync { fd >= 0 } }
    /// Off while Moonlight is the one in use: the link is dropped and not looked for
    var enabled = true {
        didSet {
            guard !enabled else { return }
            q.sync { if fd >= 0 { shutdown(fd, SHUT_RDWR) } }   // the reader closes it
        }
    }

    func start() {
        Thread.detachNewThread {
            while true {
                if self.enabled, self.q.sync(execute: { self.fd }) < 0 {
                    let s = PhoneTransport.open(INPUT_PORT)
                    if s >= 0 {
                        self.q.sync { self.fd = s }
                        NSLog("Selucid: input connected")
                        Thread.detachNewThread { self.readLoop(s) }
                        DispatchQueue.main.async { self.onConnect?() }
                    }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    /// Reads phone -> Mac messages (rumble, stats) from the input socket
    private func readLoop(_ s: Int32) {
        func read(_ n: Int) -> [UInt8]? {
            var buf = [UInt8](repeating: 0, count: n); var got = 0
            while got < n {
                let r = buf.withUnsafeMutableBytes { recv(s, $0.baseAddress! + got, n - got, 0) }
                if r <= 0 { return nil }
                got += r
            }
            return buf
        }
        func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }
        defer {   // link gone: forget the socket so start() reconnects
            q.sync { if self.fd == s { close(s); self.fd = -1 } }
            DispatchQueue.main.async { if !self.linked { self.v2 = false; self.v3 = false; self.toldCaps = false } }
        }
        var hostRange: (Double, Double)?
        while true {
            guard let t = read(1)?.first else { return }
            switch t {
            case 1, 2:
                guard let b = read(5) else { return }
                let n = Int(b[0]), a = u16(b, 1), c = u16(b, 3)
                DispatchQueue.main.async { self.onRumble?(t, n, a, c) }
            case 3:
                guard let b = read(11) else { return }
                let st = PhoneStats(rttMs: Int(u16(b, 0)), rttVarMs: Int(u16(b, 2)),
                                    hostLatencyMs: Double(u16(b, 4)) / 10,
                                    received: Int(u16(b, 6)), lost: Int(u16(b, 8)),
                                    showHud: b[10] & 1 == 1, time: Date(),
                                    hostMinMs: hostRange?.0, hostMaxMs: hostRange?.1)
                hostRange = nil
                DispatchQueue.main.async { self.onStats?(st) }
            case 10:   // host latency range of the second that the next message 3 reports
                guard let b = read(4) else { return }
                hostRange = (Double(u16(b, 0)) / 10, Double(u16(b, 2)) / 10)
            case 4:
                guard let b = read(13) else { return }
                let kbps = Int(b[6]) << 24 | Int(b[7]) << 16 | Int(b[8]) << 8 | Int(b[9])
                let cfg = PhoneConfig(width: Int(u16(b, 0)), height: Int(u16(b, 2)), fps: Int(u16(b, 4)),
                                      bitrateKbps: kbps, model: Int(b[10]), sizeInch: Int(b[11]),
                                      statusBar: b[12] & 1 != 0, streaming: b[12] & 2 != 0,
                                      macosFullScreen: b[12] & 4 != 0,
                                      split: min(Int(b[12] >> 3) & 3, 2), v2: b[12] & 0x20 != 0, fnKeys: b[12] & 0x40 != 0, v3: b[12] & 0x80 != 0)
                DispatchQueue.main.async { self.v2 = cfg.v2; self.v3 = cfg.v3; self.onConfig?(cfg) }
            case 11:   // settings answer: u32 length, JSON
                guard let h = read(4) else { return }
                let n = Int(h[0]) << 24 | Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
                guard n >= 0, n <= 1 << 22, let body = n == 0 ? [] : read(n) else { return }
                DispatchQueue.main.async { self.onSettings?(Data(body)) }
            case 13:   // browse answer: u32 length, JSON
                guard let h = read(4) else { return }
                let n = Int(h[0]) << 24 | Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
                guard n >= 0, n <= 1 << 22, let body = n == 0 ? [] : read(n) else { return }
                DispatchQueue.main.async { self.onBrowse?(Data(body)) }
            case 15:   // the PC's clipboard text: u32 length, UTF-8
                guard let h = read(4) else { return }
                let n = Int(h[0]) << 24 | Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
                guard n >= 0, n <= 16 << 20, let body = n == 0 ? [] : read(n) else { return }
                if let text = String(bytes: body, encoding: .utf8) { DispatchQueue.main.async { self.onClipboard?(text) } }
            case 16:   // whether the PC took the text
                guard let b = read(1) else { return }
                let ok = b[0] != 0
                DispatchQueue.main.async { self.onClipboardResult?(ok) }
            case 12:   // how "end session" went
                guard let b = read(1) else { return }
                let code = Int(b[0])
                DispatchQueue.main.async { self.onEndResult?(code) }
            default:
                NSLog("Selucid: unknown phone message \(t)"); return
            }
        }
    }

    /// Control panel: save new stream settings on the phone and restart the stream
    func sendApply(width: Int, height: Int, fps: Int, bitrateKbps: Int) {
        send([8] + be16(width) + be16(height) + be16(fps) + be32(UInt32(bitrateKbps)))
    }

    // The newer messages (14 and up) end the link with a phone app that does not know them: only with v2.

    /// Where the pointer is in a picture w x h large (instead of how far it moved)
    func sendPointer(x: Int, y: Int, w: Int, h: Int) {
        guard v2, w > 0, h > 0, w < 32768, h < 32768 else { return }
        send([14] + be16(max(0, min(w - 1, x))) + be16(max(0, min(h - 1, y))) + be16(w) + be16(h))
    }

    /// What this Mac can do (message 18), once per link, to a phone that knows the message
    func sendCaps(av1: Bool) {
        guard v3, !toldCaps else { return }
        toldCaps = true
        send([18, av1 ? 1 : 0])
    }
    private var toldCaps = false
    private(set) var v3 = false

    /// The longest clipboard text the phone takes, in bytes (an older phone app ends the link over more than 1 MB)
    var clipboardMost: Int { v3 ? 16 << 20 : 1 << 20 }
    /// Text for the PC's clipboard (answered with message 16). False if it was not sent (too long, old phone app)
    @discardableResult
    func sendClipboard(_ text: String, most: Int = 1 << 20) -> Bool {
        let d = [UInt8](text.utf8)
        guard v2, d.count <= min(most, clipboardMost) else { return false }
        send([15] + be32(UInt32(d.count)) + d)
        return true
    }

    /// Asks for the PC's clipboard text (answered with message 15 if there is any)
    func sendClipboardFetch() { if v2 { send([16]) } }

    /// "Split screen": the mode to save on the phone (0 off, 1 native, 2 half; 255 = leave as it is) and
    /// how large half of this Mac's screen is, in pixels
    func sendSplit(mode: Int, width: Int, height: Int) {
        guard v2 else { return }
        send([17, UInt8(truncatingIfNeeded: mode)] + be16(width) + be16(height))
    }

    /// Stop streaming and quit the session on the PC (the phone answers with message 12)
    func sendEndSession() { send([12]) }

    /// Phone app settings (gear button): one JSON request, answered with message 11
    func sendSettings(_ request: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: request) else { return }
        send([11] + be32(UInt32(d.count)) + [UInt8](d))
    }

    /// The phone's computers / apps, starting a stream (answered with message 13)
    func sendBrowse(_ request: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: request) else { return }
        send([13] + be32(UInt32(d.count)) + [UInt8](d))
    }

    func send(_ bytes: [UInt8]) {
        q.async {
            guard self.fd >= 0 else { return }
            let r = bytes.withUnsafeBytes { Darwin.send(self.fd, $0.baseAddress, bytes.count, 0) }
            if r != bytes.count { close(self.fd); self.fd = -1 }
        }
    }
}

@inline(__always) func be16(_ v: Int) -> [UInt8] { let u = UInt16(truncatingIfNeeded: v); return [UInt8(u >> 8), UInt8(u & 0xFF)] }
@inline(__always) func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

// MARK: - Keyboard: macOS virtual key code -> Windows VK

let macToVK: [UInt16: UInt8] = [
    0x00: 0x41, 0x01: 0x53, 0x02: 0x44, 0x03: 0x46, 0x04: 0x48, 0x05: 0x47, 0x06: 0x5A, 0x07: 0x58,
    0x08: 0x43, 0x09: 0x56, 0x0A: 0xE2, 0x0B: 0x42, 0x0C: 0x51, 0x0D: 0x57, 0x0E: 0x45, 0x0F: 0x52,
    0x10: 0x59, 0x11: 0x54, 0x12: 0x31, 0x13: 0x32, 0x14: 0x33, 0x15: 0x34, 0x16: 0x36, 0x17: 0x35,
    0x18: 0xBB, 0x19: 0x39, 0x1A: 0x37, 0x1B: 0xBD, 0x1C: 0x38, 0x1D: 0x30, 0x1E: 0xDD, 0x1F: 0x4F,
    0x20: 0x55, 0x21: 0xDB, 0x22: 0x49, 0x23: 0x50, 0x24: 0x0D, 0x25: 0x4C, 0x26: 0x4A, 0x27: 0xDE,
    0x28: 0x4B, 0x29: 0xBA, 0x2A: 0xDC, 0x2B: 0xBC, 0x2C: 0xBF, 0x2D: 0x4E, 0x2E: 0x4D, 0x2F: 0xBE,
    0x30: 0x09, 0x31: 0x20, 0x32: 0xC0, 0x33: 0x08, 0x35: 0x1B,
    0x36: 0x15, // right Command -> 한/영 (VK_HANGUL)
    0x37: 0x5B, // Command -> Windows key
    0x38: 0xA0, 0x39: 0x14, 0x3A: 0xA4, 0x3B: 0xA2, 0x3C: 0xA1, 0x3D: 0xA5, 0x3E: 0xA3,
    0x40: 0x80, 0x41: 0x6E, 0x43: 0x6A, 0x45: 0x6B, 0x47: 0x90, 0x48: 0xAF, 0x49: 0xAE, 0x4A: 0xAD,
    0x4B: 0x6F, 0x4C: 0x0D, 0x4E: 0x6D, 0x4F: 0x81, 0x50: 0x82, 0x52: 0x60, 0x53: 0x61, 0x54: 0x62,
    0x55: 0x63, 0x56: 0x64, 0x57: 0x65, 0x58: 0x66, 0x59: 0x67, 0x5A: 0x83, 0x5B: 0x68, 0x5C: 0x69,
    0x60: 0x74, 0x61: 0x75, 0x62: 0x76, 0x63: 0x72, 0x64: 0x77, 0x65: 0x78, 0x67: 0x7A, 0x69: 0x7C,
    0x6A: 0x7F, 0x6B: 0x7D, 0x6D: 0x79, 0x6E: 0x5D, 0x6F: 0x7B, 0x71: 0x7E, 0x72: 0x2D, 0x73: 0x24,
    0x74: 0x21, 0x75: 0x2E, 0x76: 0x73, 0x77: 0x23, 0x78: 0x71, 0x79: 0x22, 0x7A: 0x70, 0x7B: 0x25,
    0x7C: 0x27, 0x7D: 0x28, 0x7E: 0x26,
]

// Which modifier flag a modifier key code belongs to (for flagsChanged down/up detection)
let modifierKeyFlag: [UInt16: NSEvent.ModifierFlags] = [
    0x38: .shift, 0x3C: .shift, 0x3B: .control, 0x3E: .control,
    0x3A: .option, 0x3D: .option, 0x37: .command, 0x36: .command,
]

func moonModifiers(_ f: NSEvent.ModifierFlags) -> UInt8 {
    var m: UInt8 = 0
    if f.contains(.shift) { m |= 0x01 }
    if f.contains(.control) { m |= 0x02 }
    if f.contains(.option) { m |= 0x04 }
    if f.contains(.command) { m |= 0x08 }
    return m
}

// MARK: - The pointer goes in and out by itself ("마우스 자동 전환")

/// The places on the picture's edge the pointer can go in and out by. (The top's middle is the pill's: never.)
enum MouseZone: Int, CaseIterable, Identifiable {
    case topLeft, topRight, left, right, bottom
    var id: Int { rawValue }
    var name: String {
        switch self {
        case .topLeft: return T("왼쪽 위")
        case .topRight: return T("오른쪽 위")
        case .left: return T("왼쪽")
        case .right: return T("오른쪽")
        case .bottom: return T("아래")
        }
    }
}

/// What the user chose for it (the control centre; kept on this Mac)
final class MouseAuto: ObservableObject {
    static let shared = MouseAuto()
    private static let all = Set(MouseZone.allCases)
    private static func load(_ key: String, _ fallback: Set<MouseZone>) -> Set<MouseZone> {
        guard let saved = UserDefaults.standard.array(forKey: key) as? [Int] else { return fallback }
        return Set(saved.compactMap(MouseZone.init(rawValue:)))
    }
    private static func save(_ zones: Set<MouseZone>, _ key: String) {
        UserDefaults.standard.set(zones.map(\.rawValue).sorted(), forKey: key)
    }
    static let exitNeedDefault = 150.0, enterNeedDefault = 80.0, overlapAllowDefault = 12.0

    /// The pointer starts controlling the PC when it moves onto the picture, and is the Mac's again when it leaves
    @Published var on = UserDefaults.standard.bool(forKey: "mouseAuto") { didSet { UserDefaults.standard.set(on, forKey: "mouseAuto") } }
    /// Where it may go in and out (the simple choice)
    @Published var zones = MouseAuto.load("mouseZones", MouseAuto.all) { didSet { MouseAuto.save(zones, "mouseZones") } }
    /// Leaving takes a push against the edge (otherwise the pointer leaves as soon as it gets there)
    @Published var push = UserDefaults.standard.object(forKey: "mousePush") as? Bool ?? true { didSet { UserDefaults.standard.set(push, forKey: "mousePush") } }

    // The advanced settings. While they are in use the simple choice of places above is not: going in and
    // going out have their own places, and so has each of the options below ("위치별").
    @Published var advanced = UserDefaults.standard.bool(forKey: "mouseAdvanced") { didSet { UserDefaults.standard.set(advanced, forKey: "mouseAdvanced") } }
    @Published var enterZones = MouseAuto.load("mouseEnterZones", MouseAuto.load("mouseZones", MouseAuto.all)) { didSet { MouseAuto.save(enterZones, "mouseEnterZones") } }
    @Published var exitZones = MouseAuto.load("mouseExitZones", MouseAuto.load("mouseZones", MouseAuto.all)) { didSet { MouseAuto.save(exitZones, "mouseExitZones") } }
    /// Going in takes a push too: the pointer has to come this far onto the picture first
    @Published var pushEnter = UserDefaults.standard.bool(forKey: "mousePushEnter") { didSet { UserDefaults.standard.set(pushEnter, forKey: "mousePushEnter") } }
    @Published var pushEnterZones = MouseAuto.load("mousePushEnterZones", MouseAuto.all) { didSet { MouseAuto.save(pushEnterZones, "mousePushEnterZones") } }
    @Published var pushExitZones = MouseAuto.load("mousePushExitZones", MouseAuto.all) { didSet { MouseAuto.save(pushExitZones, "mousePushExitZones") } }
    /// How much of a push it takes (points of pointer travel)
    @Published var exitNeed = UserDefaults.standard.object(forKey: "mouseExitNeed") as? Double ?? MouseAuto.exitNeedDefault { didSet { UserDefaults.standard.set(exitNeed, forKey: "mouseExitNeed") } }
    @Published var enterNeed = UserDefaults.standard.object(forKey: "mouseEnterNeed") as? Double ?? MouseAuto.enterNeedDefault { didSet { UserDefaults.standard.set(enterNeed, forKey: "mouseEnterNeed") } }
    /// Only with Command held does the pointer go in or out
    @Published var command = UserDefaults.standard.bool(forKey: "mouseCommand") { didSet { UserDefaults.standard.set(command, forKey: "mouseCommand") } }
    @Published var commandZones = MouseAuto.load("mouseCommandZones", MouseAuto.all) { didSet { MouseAuto.save(commandZones, "mouseCommandZones") } }
    /// The pointer goes in while another app is in use too (where no other window lies over the picture)
    @Published var background = UserDefaults.standard.bool(forKey: "mouseBackground") { didSet { UserDefaults.standard.set(background, forKey: "mouseBackground") } }
    @Published var backgroundZones = MouseAuto.load("mouseBackgroundZones", MouseAuto.all) { didSet { MouseAuto.save(backgroundZones, "mouseBackgroundZones") } }
    /// Going in from another app: that much of another window lying over the picture's edge is let pass
    /// (two windows side by side, each half the screen, overlap by a few points)
    @Published var overlapAllow = UserDefaults.standard.object(forKey: "mouseOverlapAllow") as? Double ?? MouseAuto.overlapAllowDefault { didSet { UserDefaults.standard.set(overlapAllow, forKey: "mouseOverlapAllow") } }
    /// It works in full screen too (only the borderless kind: macOS full screen is a Space of its own)
    @Published var fullScreen = UserDefaults.standard.bool(forKey: "mouseFullScreen") { didSet { UserDefaults.standard.set(fullScreen, forKey: "mouseFullScreen") } }

    func set(_ z: MouseZone, _ on: Bool) { if on { zones.insert(z) } else { zones.remove(z) } }

    // What holds at one place, whichever of the two kinds of settings is in use
    func mayEnter(_ z: MouseZone) -> Bool { advanced ? enterZones.contains(z) : zones.contains(z) }
    func mayExit(_ z: MouseZone) -> Bool { advanced ? exitZones.contains(z) : zones.contains(z) }
    func pushToExit(_ z: MouseZone) -> Bool { push && (!advanced || pushExitZones.contains(z)) }
    func pushToEnter(_ z: MouseZone) -> Bool { advanced && pushEnter && pushEnterZones.contains(z) }
    func needsCommand(_ z: MouseZone) -> Bool { advanced && command && commandZones.contains(z) }
    func inBackground(_ z: MouseZone) -> Bool { advanced && background && backgroundZones.contains(z) }
    var anyBackground: Bool { on && advanced && background && !backgroundZones.isDisjoint(with: enterZones) }
    var exitPush: Double { advanced ? exitNeed : MouseAuto.exitNeedDefault }

    /// The advanced settings as they are before anything is changed: the places of the simple choice, and
    /// nothing else on
    func resetAdvanced() {
        enterZones = zones; exitZones = zones
        pushEnter = false; push = true
        pushEnterZones = MouseAuto.all; pushExitZones = MouseAuto.all
        exitNeed = MouseAuto.exitNeedDefault; enterNeed = MouseAuto.enterNeedDefault
        command = false; commandZones = MouseAuto.all
        background = false; backgroundZones = MouseAuto.all
        overlapAllow = MouseAuto.overlapAllowDefault
    }
    var advancedIsDefault: Bool {
        enterZones == zones && exitZones == zones && !pushEnter && push && pushEnterZones == MouseAuto.all
            && pushExitZones == MouseAuto.all && exitNeed == MouseAuto.exitNeedDefault && enterNeed == MouseAuto.enterNeedDefault
            && !command && commandZones == MouseAuto.all && !background && backgroundZones == MouseAuto.all
            && overlapAllow == MouseAuto.overlapAllowDefault
    }

    /// Split screen was turned on: the picture is the left half, so the pointer has to get out by the right.
    /// Already on: the right is added to what was chosen. Off: it is turned on with only the right open.
    func openRightForSplit() {
        if on {
            zones.insert(.right)
            if advanced { enterZones.insert(.right); exitZones.insert(.right) }
        } else {
            zones = [.right]
            if advanced { enterZones = [.right]; exitZones = [.right] }
            on = true
        }
    }
}

/// Mission Control (F3) or another of macOS's window overviews is up. While it is, the pointer is the Mac's:
/// the picture's window is only a small copy of itself there, and a pointer that wandered over where the
/// window really is would start controlling the PC out of nowhere.
/// (macOS has no way to ask. While an overview is up its window manager has a shield over the whole
/// screen, a window of its own above the apps' and below the Dock's; at any other time it has none there.)
enum MissionControl {
    // macOS says nothing when Mission Control opens (2026-12-12, listened for: no distributed, workspace or
    // Accessibility notification of the Dock or WindowManager came with F3). So the list of windows on screen
    // is looked at, but on a thread of its own: it takes 1-10 ms a time (more while the screen is recorded),
    // and done on the main thread it held up the glass drop. The main thread only reads the last answer.
    private static let lock = NSLock()
    private static var seen = false, asked = 0.0
    private static var timer: DispatchSourceTimer?
    private static let queue = DispatchQueue(label: "selucid.missioncontrol", qos: .utility)

    /// Mission Control (or App Exposé) is on screen. Costs nothing: the last answer of the watcher, which runs
    /// while someone keeps asking (and stops 2 s after the last question)
    static var up: Bool {
        lock.lock()
        asked = CACurrentMediaTime()
        let s = seen, running = timer != nil
        lock.unlock()
        if !running { start() }
        return s
    }

    private static func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
        t.setEventHandler {
            let v = look()
            lock.lock()
            seen = v
            if CACurrentMediaTime() - asked > 2 { timer?.cancel(); timer = nil; seen = false }
            lock.unlock()
        }
        lock.lock(); timer = t; lock.unlock()
        t.resume()
    }

    private static func look() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer >= 10, layer <= 23 else { continue }
            guard (w[kCGWindowOwnerName as String] as? String) == "WindowManager",
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) >= 600 else { continue }
            return true
        }
        return false
    }
}

/// The Mac's pointer put out of sight where this app wants it so, also while another app is in front
/// (the glass on the edge draws its own picture of it then, under the glass)
enum PointerHide {
    private static var hidden = false
    private static let inBackground: Void = {
        // (without this macOS lets only the app in front hide the pointer)
        typealias Connection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        guard let h = dlopen(nil, RTLD_NOW), let c = dlsym(h, "_CGSDefaultConnection"),
              let p = dlsym(h, "CGSSetConnectionProperty") else { return }
        let conn = unsafeBitCast(c, to: Connection.self)()
        _ = unsafeBitCast(p, to: SetProperty.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }()
    static func hide() {
        guard !hidden else { return }
        _ = inBackground
        hidden = true
        CGDisplayHideCursor(CGMainDisplayID())
    }
    static func show() {
        guard hidden else { return }
        hidden = false
        CGDisplayShowCursor(CGMainDisplayID())
    }
}

/// Glass on the picture's edge where the pointer is pushing through, clear as a drop of water (it bends
/// what is under it, whatever that is: the picture, the desktop, another app's window).
///
///  going out: a thin strip along the edge and a drop that swells out of it, past the picture. The two are in
///             one glass container, so they run together like water while the drop is near, and when the
///             pointer breaks through the drop springs away and comes off ("뽀잉").
///  going in:  the strip, and glass that reaches from the edge over the pointer as it comes onto the picture.
///             The Mac's own pointer is hidden for that and drawn here instead, under the glass. When the
///             pointer is through, the glass lets go of the edge and closes over it.
///
/// It is a child window of the picture's window, centred on the place on the edge.
final class EdgeBulge {
    private final class Free: NSWindow {
        // (near the top of the screen macOS would push it down below the menu bar, and the glass with it)
        override func constrainFrameRect(_ r: NSRect, to s: NSScreen?) -> NSRect { r }
    }
    private let win: NSWindow
    private weak var parent: NSWindow?
    private static let side: CGFloat = 760
    private let strip = NSGlassEffectView(), drop = NSGlassEffectView()
    private let arrow = NSImageView()
    private var arrowHot = CGPoint.zero

    /// How far the push has come: 0…1 while pushing, past 1 once the pointer is through
    private var amount: CGFloat = 0
    /// The edge runs up and down (the picture's left or right side)
    private var upright = true
    /// Which way the glass goes from the edge, on the screen
    private var way = CGVector(dx: 1, dy: 0)
    // going in:
    private var entering = false
    /// how far from the edge the glass reaches, where it is along the edge, and (once through) how much of
    /// it has let go of the edge
    private var reach: CGFloat = 0, along: CGFloat = 0, letGo: CGFloat = 0
    /// going out: where the pointer is along the edge, from the strip's middle (the drop comes out there)
    private var slide: CGFloat = 0
    private var holdsPointer = false

    init() {
        let s = Self.side
        win = Free(contentRect: NSRect(x: 0, y: 0, width: s, height: s), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        let root = NSView(frame: NSRect(x: 0, y: 0, width: s, height: s))
        root.wantsLayer = true
        arrow.imageScaling = .scaleNone
        arrow.isHidden = true
        root.addSubview(arrow)
        let box = NSGlassEffectContainerView(frame: root.bounds)
        box.spacing = 26
        let inner = NSView(frame: root.bounds)
        for g in [strip, drop] { GlassLook.lens(g); inner.addSubview(g) }
        box.contentView = inner
        root.addSubview(box)
        win.contentView = root
    }

    /// amount: how far the push has come (0…1). box: the picture on the screen. atScreenEdge: nothing can be
    /// shown past this edge, so the drop swells into the picture. entering: the pointer (`at`) is coming in.
    func show(over w: NSWindow, zone: MouseZone, at: CGPoint, box: NSRect, atScreenEdge: Bool, amount: CGFloat, entering: Bool = false) {
        ValueSpring.stop(self)
        upright = zone == .left || zone == .right
        // out of the picture, on the screen (y runs up there)
        var out = CGVector(dx: zone == .left ? -1 : zone == .right ? 1 : 0, dy: zone == .bottom ? -1 : upright ? 0 : 1)
        if entering || atScreenEdge { out = CGVector(dx: -out.dx, dy: -out.dy) }
        way = out
        var c = at
        // (along the edge the strip stays on the picture: its middle keeps half its length from the corners.
        // The drop does not: it comes out where the pointer is, also right beside a corner)
        func kept(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
            let keep = min(100, max(0, (hi - lo) / 2))
            return min(max(v, lo + keep), hi - keep)
        }
        switch zone {
        case .left: c.x = box.minX; c.y = kept(at.y, box.minY, box.maxY)
        case .right: c.x = box.maxX; c.y = kept(at.y, box.minY, box.maxY)
        case .bottom: c.y = box.minY; c.x = kept(at.x, box.minX, box.maxX)
        case .topLeft, .topRight: c.y = box.maxY; c.x = kept(at.x, box.minX, box.maxX)
        }
        // (the whole drop stays on the edge's length: its middle keeps half its own width from the corners)
        let half: CGFloat = 33
        func on(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { hi - lo > 2 * half ? min(max(v, lo + half), hi - half) : (lo + hi) / 2 }
        slide = upright ? on(at.y, box.minY, box.maxY) - c.y : on(at.x, box.minX, box.maxX) - c.x
        self.amount = amount
        self.entering = entering
        letGo = 0
        let s = Self.side
        if entering {
            // the glass lies over the whole arrow: its middle is a little right of and below the pointer's tip
            let mid = CGPoint(x: at.x + 6, y: at.y - 10)
            along = upright ? mid.y - c.y : mid.x - c.x
            reach = (mid.x - c.x) * way.dx + (mid.y - c.y) * way.dy + (upright ? 8 : 12) + 16
            holdPointer(true)
            let size = arrow.frame.size
            arrow.setFrameOrigin(CGPoint(x: at.x - (c.x - s / 2) - arrowHot.x, y: at.y - (c.y - s / 2) - (size.height - arrowHot.y)))
        } else {
            holdPointer(false)
        }
        win.alphaValue = min(1, amount * 5)
        win.setFrame(NSRect(x: c.x - s / 2, y: c.y - s / 2, width: s, height: s), display: false)
        place()
        if !win.isVisible {
            parent = w
            w.addChildWindow(win, ordered: .above)
        }
    }

    private func place() {
        let q = min(max(amount, 0), 1), over = max(amount - 1, 0)
        let ease = 1 - (1 - q) * (1 - q)
        let mid = Self.side / 2
        let long = 110 + 90 * ease, thick: CGFloat = 8
        strip.frame = upright ? NSRect(x: mid - thick / 2, y: mid - long / 2, width: thick, height: long)
                              : NSRect(x: mid - long / 2, y: mid - thick / 2, width: long, height: thick)
        strip.cornerRadius = thick / 2
        if entering {
            let wide = 42 + 8 * ease
            let far = max(reach, wide - 6)
            let near = -6 + (far + 6 - wide) * letGo
            let a = min(near, far), b = max(near, far)
            if upright {
                let x0 = mid + way.dx * a, x1 = mid + way.dx * b
                drop.frame = NSRect(x: min(x0, x1), y: mid + along - wide / 2, width: abs(x1 - x0), height: wide)
            } else {
                let y0 = mid + way.dy * a, y1 = mid + way.dy * b
                drop.frame = NSRect(x: mid + along - wide / 2, y: min(y0, y1), width: wide, height: abs(y1 - y0))
            }
            drop.cornerRadius = wide / 2
        } else {
            let size = 22 + 34 * ease + 10 * min(over, 1)
            let out = ease * 24 + over * 64
            let s = slide
            drop.frame = NSRect(x: mid + way.dx * out + (upright ? 0 : s) - size / 2, y: mid + way.dy * out + (upright ? s : 0) - size / 2,
                                width: size, height: size)
            drop.cornerRadius = size / 2
        }
    }

    /// Going in: the Mac's pointer is hidden and its picture is drawn under the glass (or the other way round)
    private func holdPointer(_ on: Bool) {
        guard on != holdsPointer else { return }
        holdsPointer = on
        if on {
            let c = NSCursor.currentSystem ?? NSCursor.arrow
            arrow.image = c.image
            arrow.setFrameSize(c.image.size)
            arrowHot = c.hotSpot
            arrow.isHidden = false
            PointerHide.hide()
        } else {
            arrow.isHidden = true
            PointerHide.show()
        }
    }
    /// The PC is controlled now (or it was given up): the Mac's pointer is its own again
    func letPointerGo() { holdPointer(false) }

    /// The push was given up: the glass sinks back
    func relax() {
        guard win.isVisible else { holdPointer(false); return }
        holdPointer(false)
        let from = amount, reached = reach
        ValueSpring.run(self, response: 0.3, damping: 0.9, step: { [weak self] t in
            guard let self else { return }
            self.amount = from * (1 - t)
            self.reach = reached * (1 - t)
            self.win.alphaValue = min(1, max(0, self.amount) * 5)
            self.place()
        }, done: { [weak self] in self?.hide() })
    }

    /// The pointer is through: the drop springs away from the edge, comes off and wobbles while it fades.
    /// keepPointer: the Mac's pointer stays hidden a moment longer (this app is still coming to the front).
    func pop(keepPointer: Bool = false) {
        guard win.isVisible else { holdPointer(false); return }
        if keepPointer { arrow.isHidden = true } else { holdPointer(false) }
        let from = max(amount, 0.6), began = CACurrentMediaTime()
        ValueSpring.run(self, response: 0.42, damping: 0.34, until: 0.004, step: { [weak self] t in
            guard let self else { return }
            self.amount = from + (1.8 - from) * t
            self.letGo = min(max(t, 0), 1.15)
            let age = CACurrentMediaTime() - began
            self.win.alphaValue = age < 0.36 ? 1 : max(0, 1 - (age - 0.36) / 0.32)
            self.place()
            if age > 0.7 { self.hide() }
        }, done: { [weak self] in self?.hide() })
    }

    func hide() {
        ValueSpring.stop(self)
        holdPointer(false)
        parent?.removeChildWindow(win)
        win.orderOut(nil)
        amount = 0
        win.alphaValue = 0
    }
}

// MARK: - Clipboard text shared with the PC ("클립보드 공유")

/// Text only. When control of the PC begins, what was copied on the Mac since the last time goes to the PC's
/// clipboard; when it ends, the PC's clipboard text is asked for and put on the Mac's. It goes through the
/// phone (InputTap messages 15 and 16), which hands it to the PC the way its own clipboard sync does.
final class ClipboardShare: ObservableObject {
    static let shared = ClipboardShare()
    @Published var on = UserDefaults.standard.bool(forKey: "clipboardShare") {
        didSet { UserDefaults.standard.set(on, forKey: "clipboardShare"); if on { seen = -1 } }
    }
    /// "클립보드 용량": the longest text that is passed on, either way, in KB (0: no limit of its own; the
    /// link's is 16 MB). A long text takes the same way as the keys and the mouse, and the phone's data.
    @Published var limitKB = UserDefaults.standard.object(forKey: "clipboardLimitKB") as? Int ?? ClipboardShare.limitDefault {
        didSet { UserDefaults.standard.set(limitKB, forKey: "clipboardLimitKB") }
    }
    static let limitDefault = 1024
    static let limitChoices = [64, 256, 1024, 4096, 0]
    static func limitName(_ kb: Int) -> String { kb == 0 ? T("제한 없음") : kb >= 1024 ? "\(kb / 1024) MB" : "\(kb) KB" }
    private var most: Int { limitKB == 0 ? 16 << 20 : limitKB << 10 }
    /// Something to tell the user (text, good news or not)
    var say: ((String, Bool) -> Void)?
    /// The Mac's clipboard as last sent, or as put there from the PC (its change count)
    private var seen = -1
    private var warned = false

    func start() {
        InputSender.shared.onClipboard = { [weak self] text in self?.received(text) }
        InputSender.shared.onClipboardResult = { [weak self] ok in
            guard let self, !ok, !self.warned else { return }
            self.warned = true   // (once: it would say so at every click otherwise)
            self.say?(T("PC가 클립보드를 받지 않았습니다. PC(Apollo)에서 이 기기의 클립보드 권한을 확인해 주세요"), false)
        }
    }

    /// Control of the PC begins
    func toPC() {
        guard on, InputSender.shared.v2 else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != seen else { return }
        seen = pb.changeCount
        // (what a password manager marks as secret or passing stays on the Mac)
        let types = pb.types?.map(\.rawValue) ?? []
        if types.contains("org.nspasteboard.ConcealedType") || types.contains("org.nspasteboard.TransientType") { return }
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        if !InputSender.shared.sendClipboard(text, most: most) {
            say?(T("복사한 글이 너무 길어 PC로 보내지 않았습니다"), false)
        }
    }

    /// Control of the PC ends
    func fromPC() {
        guard on else { return }
        InputSender.shared.sendClipboardFetch()
    }

    private func received(_ text: String) {
        guard on, !text.isEmpty else { return }
        if text.utf8.count > most {
            say?(T("PC에서 복사한 글이 너무 길어 Mac으로 가져오지 않았습니다"), false)
            return
        }
        let pb = NSPasteboard.general
        if pb.string(forType: .string) != text {
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        seen = pb.changeCount
    }
}

// MARK: - Input capture (keyboard + mouse)

final class InputCapture {
    private(set) var captured = false
    weak var window: NSWindow?
    // "마우스 자동 전환": the pointer is followed over the picture and its place sent (not how far it moved),
    // so it can go in and out by the picture's edges. What that needs to know comes from the app:
    /// The picture on the screen
    var pictureRect: () -> NSRect? = { nil }
    /// The picture's size in pixels
    var streamSize: () -> CGSize = { .zero }
    /// Half the width, around the top's middle, that is the pill's (no going in or out there)
    var pillHalf: () -> CGFloat = { 90 }
    /// The app's own controls are out (the pill, a panel, a question): the pointer is theirs
    var chromeBusy: () -> Bool = { false }
    private var pointing = false               // this capture is of that kind
    private var vp = CGPoint.zero              // where the pointer is taken to be, on the screen
    private var wasInside = true
    private var push = 0.0, pushZone: MouseZone?, pushAt = 0.0, pushBegan = 0.0
    private var leftAt = 0.0
    /// The pointer is on its way in against a push, by this place
    private var enterZone: MouseZone?
    /// Follows the pointer while another app is in use (only then, and only if it may go in from there)
    private var awayPoll: Timer?
    private lazy var bulge = EdgeBulge()
    /// The picture's window: 0 a window, 1 borderless over the whole screen, 2 macOS full screen
    var fullKind: () -> Int = { 0 }
    private var auto: Bool {
        guard MouseAuto.shared.on, InputSender.shared.v2, !MissionControl.up else { return false }
        switch fullKind() {
        case 0: return true
        case 1: return MouseAuto.shared.fullScreen
        default: return false
        }
    }
    var onCaptureChanged: ((Bool) -> Void)?
    /// Lets the app keep a click for its own controls instead of starting to control the PC
    var clickFilter: ((NSEvent) -> ClickUse)?
    private var monitor: Any?
    private var accX = 0.0, accY = 0.0
    private var keysDown = Set<UInt8>()
    private var buttonsDown = Set<UInt8>()
    // Ctrl+Option pressed together and released with nothing else pressed = release capture
    private var comboArmed = false, comboDirty = false
    /// Watches the modifier keys directly while controlling the PC. In Mission Control (F3) macOS
    /// sends this app no key events at all, so without it Ctrl+Opt could not release from there.
    private var comboPoll: Timer?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
        ]) { [weak self] e in self?.handle(e) }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.release()
            self.dropEnter()
            // "다른 앱을 쓰는 중에도 들어가기": no events come here now, so the pointer is looked at instead
            self.awayPoll?.invalidate(); self.awayPoll = nil
            guard MouseAuto.shared.anyBackground else { return }
            self.wasInside = true
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                guard let self, !self.captured, !NSApp.isActive else { return }
                self.maybeEnter()
            }
            RunLoop.main.add(t, forMode: .common)
            self.awayPoll = t
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.awayPoll?.invalidate(); self?.awayPoll = nil
        }
    }

    func capture() {
        guard !captured, let w = window, w.isKeyWindow else { return }
        if MouseAuto.shared.on, MissionControl.up { return }
        captured = true
        FunctionKeys.shared.onKey = { [weak self] code, down in
            guard let self, self.captured else { return }
            let flags = NSEvent.modifierFlags
            if down { self.noteNonModifierPress(flags) }
            self.key(code, down: down, flags: flags)
        }
        FunctionKeys.shared.on()
        FnKeyMode.shared.begin()
        if auto, let box = pictureRect(), box.width > 4, box.height > 4 {
            // the pointer stays where it is (hidden) and is followed from there
            pointing = true
            vp = Self.clamp(NSEvent.mouseLocation, box)
            push = 0; pushZone = nil
            CGAssociateMouseAndMouseCursorPosition(0)
            sendPlace(box)
        } else {
            pointing = false
            // Park the cursor in the middle of the window and detach it from mouse movement
            let r = w.convertToScreen(w.contentView!.frame)
            let screenH = NSScreen.screens.first?.frame.height ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: r.midX, y: screenH - r.midY))
            CGAssociateMouseAndMouseCursorPosition(0)
        }
        NSCursor.hide()
        comboArmed = false; comboDirty = false
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self, self.captured else { return }
            // F3 (Mission Control) and the like: the pointer is the Mac's at once, and stays so until it
            // has left the picture and come back
            if MouseAuto.shared.on, MissionControl.up { self.release(); self.wasInside = true; return }
            self.checkReleaseCombo(NSEvent.modifierFlags)
            // a push that was given up: the glass on the edge sinks back
            if self.push > 0, CACurrentMediaTime() - self.pushAt > 0.3 {
                self.push = 0; self.pushZone = nil
                self.bulge.relax()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        comboPoll = t
        onCaptureChanged?(true)
    }

    func release() {
        guard captured else { return }
        captured = false
        FnKeyMode.shared.end()
        FunctionKeys.shared.off()
        comboPoll?.invalidate(); comboPoll = nil
        // Lift anything still held so nothing gets stuck down on the PC
        for vk in keysDown { InputSender.shared.send([1, 4, 0] + be16(0x8000 | Int(vk))) }
        for b in buttonsDown { InputSender.shared.send([3, 8, b]) }
        keysDown.removeAll(); buttonsDown.removeAll()
        if pointing {
            // the Mac's pointer comes back where the PC's was
            pointing = false
            let screenH = NSScreen.screens.first?.frame.height ?? 0
            CGWarpMouseCursorPosition(CGPoint(x: vp.x, y: screenH - vp.y))
            if push > 0 { push = 0; pushZone = nil; bulge.relax() }
            wasInside = deep(pictureRect().map(edgeBox)).map { $0.contains(vp) } ?? true
        }
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        onCaptureChanged?(false)
    }

    // MARK: the pointer followed over the picture

    private static func clamp(_ p: CGPoint, _ r: NSRect) -> CGPoint {
        CGPoint(x: min(max(p.x, r.minX + 0.5), r.maxX - 0.5), y: min(max(p.y, r.minY + 0.5), r.maxY - 0.5))
    }
    /// Which sides of the picture are the screen's own edge (nothing past them)
    private func screenSides(_ box: NSRect) -> (left: Bool, right: Bool, bottom: Bool, top: Bool) {
        guard let scr = window?.screen?.frame else { return (false, false, false, false) }
        return (box.minX - scr.minX < 1.5, scr.maxX - box.maxX < 1.5, box.minY - scr.minY < 1.5, scr.maxY - box.maxY < 1.5)
    }
    /// Full screen with another screen beside this one: the edges the pointer goes in and out by are the
    /// screen's own, not the picture's (a picture of another shape has black bars beside it; they are not
    /// "outside"). There the pointer gets out only where a screen goes on, and nowhere else. With no other
    /// screen at all (or in a window) it is the picture itself, as ever.
    private func edgeBox(_ box: NSRect) -> NSRect {
        guard fullKind() != 0, let scr = window?.screen else { return box }
        let f = scr.frame
        guard NSScreen.screens.contains(where: { $0 != scr && $0.frame.insetBy(dx: -2, dy: -2).intersects(f) }) else { return box }
        return f
    }
    /// The pointer needs this much room past an edge to be "out" there (less: there is no going out that way)
    private static let roomNeeded: CGFloat = 12
    /// How far the pointer could go on from `p`, a place on the picture's edge, straight out of the picture
    /// (side: 0 left, 1 right, 2 bottom, 3 top): to the end of this screen, or of the screens that go on from it
    private static func room(_ side: Int, from p: CGPoint) -> CGFloat {
        let d = CGVector(dx: side == 0 ? -1 : side == 1 ? 1 : 0, dy: side == 2 ? -1 : side == 3 ? 1 : 0)
        var far: CGFloat = 0
        for _ in 0..<8 {
            let q = CGPoint(x: p.x + d.dx * (far + 1), y: p.y + d.dy * (far + 1))
            guard let f = NSScreen.screens.map(\.frame).first(where: { $0.contains(q) }) else { break }
            let end = side == 0 ? p.x - f.minX : side == 1 ? f.maxX - p.x : side == 2 ? p.y - f.minY : f.maxY - p.y
            if end <= far { break }
            far = end
        }
        return max(0, far)
    }
    /// The picture without a strip along those sides: left there, the pointer is "out" until it is past the strip
    private func deep(_ box: NSRect?) -> NSRect? {
        guard let box else { return nil }
        var s = screenSides(box)
        let d: CGFloat = 28
        // (a side on the screen's edge with another screen going on past it is a side like any other)
        if s.left, Self.room(0, from: CGPoint(x: box.minX, y: box.midY)) >= Self.roomNeeded { s.left = false }
        if s.right, Self.room(1, from: CGPoint(x: box.maxX, y: box.midY)) >= Self.roomNeeded { s.right = false }
        if s.bottom, Self.room(2, from: CGPoint(x: box.midX, y: box.minY)) >= Self.roomNeeded { s.bottom = false }
        if s.top, Self.room(3, from: CGPoint(x: box.midX, y: box.maxY)) >= Self.roomNeeded { s.top = false }
        return NSRect(x: box.minX + (s.left ? d : 0), y: box.minY + (s.bottom ? d : 0),
                      width: box.width - (s.left ? d : 0) - (s.right ? d : 0), height: box.height - (s.bottom ? d : 0) - (s.top ? d : 0))
    }
    /// The top edge at x: its left part, its right part, or the pill's middle (nil)
    private func topZone(_ x: CGFloat, _ box: NSRect) -> MouseZone? {
        let half = pillHalf()
        if abs(x - box.midX) <= half { return nil }
        return x < box.midX ? .topLeft : .topRight
    }

    private func sendPlace(_ box: NSRect) {
        var size = streamSize()
        if size.width < 2 || size.height < 2 || size.width > 32767 || size.height > 32767 { size = CGSize(width: 1920, height: 1080) }
        let x = (vp.x - box.minX) / box.width * size.width, y = (box.maxY - vp.y) / box.height * size.height
        InputSender.shared.sendPointer(x: Int(x.rounded()), y: Int(y.rounded()), w: Int(size.width), h: Int(size.height))
    }

    /// Not controlling the PC: the pointer has come onto the picture by a place where it may go in.
    /// (Called for every move of the pointer here, and from `awayPoll` while another app is in use.)
    private func maybeEnter() {
        let m = MouseAuto.shared
        guard auto, let w = window, w.isVisible, !w.isMiniaturized, let picture = pictureRect() else {
            wasInside = true; dropEnter(); return
        }
        let box = edgeBox(picture)
        guard let inner = deep(box) else { wasInside = true; dropEnter(); return }
        let front = NSApp.isActive
        if front, !w.isKeyWindow { wasInside = true; dropEnter(); return }
        let p = NSEvent.mouseLocation
        // (while another app is in use, the picture under another window is not the picture: the pointer
        // is "in" only where the picture can be seen. So it also comes in when it comes off that window.)
        let inside = inner.contains(p) && (front || Self.clear(at: p, of: w))
        defer { wasInside = inside }
        guard inside else { dropEnter(); return }
        let command = NSEvent.modifierFlags.contains(.command)
        if let zone = enterZone {
            // on its way in against a push: how far onto the picture it has come from that edge
            guard NSEvent.pressedMouseButtons == 0, !chromeBusy(), front || Self.clear(at: p, of: w),
                  !m.needsCommand(zone) || command else { dropEnter(); return }
            let depth: CGFloat
            switch zone {
            case .left: depth = p.x - inner.minX
            case .right: depth = inner.maxX - p.x
            case .bottom: depth = p.y - inner.minY
            case .topLeft, .topRight: depth = inner.maxY - p.y
            }
            let need = CGFloat(max(m.enterNeed, 10))
            bulge.show(over: w, zone: zone, at: p, box: inner, atScreenEdge: false, amount: min(1, depth / need), entering: true)
            if depth >= need {
                enterZone = nil
                bulge.pop(keepPointer: !front)
                enter(front)
            }
            return
        }
        guard !wasInside, NSEvent.pressedMouseButtons == 0, !chromeBusy(),
              CACurrentMediaTime() - leftAt > 0.12 else { return }
        // by which edge: the nearest one (it has only just come in)
        let d: [(CGFloat, MouseZone?)] = [(p.x - inner.minX, .left), (inner.maxX - p.x, .right), (p.y - inner.minY, .bottom),
                                          (inner.maxY - p.y, topZone(p.x, box))]
        guard let near = d.min(by: { $0.0 < $1.0 }), near.0 < 60, let zone = near.1, m.mayEnter(zone) else { return }
        // (while another app is in use: only if asked for, and not where another window lies over the picture
        // by more than a little: two windows side by side may overlap by a few points)
        if !front {
            guard m.inBackground(zone) else { return }
            let edge: CGPoint
            switch zone {
            case .left: edge = CGPoint(x: inner.minX + 0.5, y: p.y)
            case .right: edge = CGPoint(x: inner.maxX - 0.5, y: p.y)
            case .bottom: edge = CGPoint(x: p.x, y: inner.minY + 0.5)
            case .topLeft, .topRight: edge = CGPoint(x: p.x, y: inner.maxY - 0.5)
            }
            guard Self.covered(from: edge, to: p, of: w) <= CGFloat(max(0, m.overlapAllow)) + 0.5 else { return }
        }
        if m.needsCommand(zone), !command { return }
        if m.pushToEnter(zone) { enterZone = zone; return }
        enter(front)
    }

    /// The way in was given up (the pointer went back out, or something else took it)
    private func dropEnter() {
        guard enterZone != nil else { return }
        enterZone = nil
        bulge.relax()
    }

    /// Nothing of another app lies over the picture at this place
    private static func clear(at p: CGPoint, of w: NSWindow) -> Bool {
        let n = NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
        return n == w.windowNumber || NSApp.window(withWindowNumber: n) != nil
    }

    /// How far in from the picture's edge another app's window lies over it, on the pointer's way in
    /// (looked at every 2 points from the edge to where the pointer is now)
    private static func covered(from edge: CGPoint, to p: CGPoint, of w: NSWindow) -> CGFloat {
        let len = hypot(p.x - edge.x, p.y - edge.y)
        guard len > 0.5 else { return clear(at: edge, of: w) ? 0 : 1 }
        var far: CGFloat = 0, d: CGFloat = 0
        while d <= len {
            let q = CGPoint(x: edge.x + (p.x - edge.x) * d / len, y: edge.y + (p.y - edge.y) * d / len)
            if !clear(at: q, of: w) { far = d + 2 }
            d += 2
        }
        return far
    }

    /// The pointer is in: the PC is controlled from here on. From another app, this one comes to the front first.
    private func enter(_ front: Bool) {
        if front { capture(); return }
        guard let w = window else { bulge.letPointerGo(); return }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] t in
            tries += 1
            guard let self, tries < 40, !self.captured else { t.invalidate(); self?.bulge.letPointerGo(); return }
            if NSApp.isActive, w.isKeyWindow { t.invalidate(); self.bulge.letPointerGo(); self.capture() }
        }
    }

    /// Controlling the PC: the pointer moved. At an edge where it may leave it does (after a push, if that is asked for)
    private func point(dx: CGFloat, dy: CGFloat) {
        guard let box = pictureRect(), box.width > 4, box.height > 4 else { return }
        let to = CGPoint(x: vp.x + dx, y: vp.y - dy)
        let past: [(CGFloat, Int)] = [(box.minX - to.x, 0), (to.x - box.maxX, 1), (box.minY - to.y, 2), (to.y - box.maxY, 3)]
        vp = Self.clamp(to, box)
        guard let most = past.max(by: { $0.0 < $1.0 }), most.0 > 0 else { sendPlace(box); return }
        sendPlace(box)
        let zone: MouseZone? = most.1 == 0 ? .left : most.1 == 1 ? .right : most.1 == 2 ? .bottom : topZone(vp.x, box)
        let m = MouseAuto.shared
        guard let zone, m.mayExit(zone), buttonsDown.isEmpty, let w = window else { return }
        if m.needsCommand(zone), !NSEvent.modifierFlags.contains(.command) { return }
        // (full screen beside another screen: it leaves by the screen's edge, at the pointer's place along it)
        let outer = edgeBox(box)
        let onEdge = outer == box ? vp : CGPoint(x: most.1 == 0 ? outer.minX : most.1 == 1 ? outer.maxX : vp.x,
                                                 y: most.1 == 2 ? outer.minY : most.1 == 3 ? outer.maxY : vp.y)
        let sides = screenSides(outer)
        let screenEdge = most.1 == 0 ? sides.left : most.1 == 1 ? sides.right : most.1 == 2 ? sides.bottom : sides.top
        // Is there anywhere to go, past this edge? A window lying against the side of the screen has
        // nothing there (unless another screen goes on): no going out that way, and no glass. Otherwise
        // the pointer "left", was still on the picture's edge, came in again at the next move, and so on.
        // (Full screen is all screen edges and the pointer still has to get out, so there it stays as it was.)
        let room = Self.room(most.1, from: onEdge)
        if fullKind() == 0 || outer != box, room < Self.roomNeeded {
            if pushZone == zone, push > 0 { push = 0; pushZone = nil; bulge.relax() }
            return
        }
        let stays = room < Self.roomNeeded   // the Mac's pointer stays on the edge (there is nothing past it)
        let now = CACurrentMediaTime()
        if !m.pushToExit(zone) {
            bulge.show(over: w, zone: zone, at: onEdge, box: outer, atScreenEdge: screenEdge, amount: 0.6)
            leave(zone, outer, stays)
            return
        }
        if pushZone != zone || push == 0 { push = 0; pushBegan = now }
        pushZone = zone
        pushAt = now
        push += min(most.0, 26)   // (one hard flick is not a push: it has to be kept up)
        let need = max(m.exitPush, 10)
        bulge.show(over: w, zone: zone, at: onEdge, box: outer, atScreenEdge: screenEdge, amount: min(1, push / need))
        if push >= need, now - pushBegan > 0.14 { leave(zone, outer, stays) }
    }

    /// Out by this edge: the Mac's pointer is just past it (on it, if it is the screen's own)
    private func leave(_ zone: MouseZone, _ box: NSRect, _ screenEdge: Bool) {
        let out: CGFloat = screenEdge ? 0 : 4
        switch zone {
        case .left: vp.x = box.minX - out
        case .right: vp.x = box.maxX + out
        case .bottom: vp.y = box.minY - out
        case .topLeft, .topRight: vp.y = box.maxY + out
        }
        push = 0; pushZone = nil
        leftAt = CACurrentMediaTime()
        bulge.pop()
        // Command was held for it: on the PC that is the Windows key (or Alt), and let go by itself it would
        // open the Start menu (or the window's menu). A tap of Control before it is let go makes it nothing.
        if keysDown.contains(0x5B) {
            InputSender.shared.send([1, 3, 0x0A] + be16(0x8000 | 0xA2))
            InputSender.shared.send([1, 4, 0x08] + be16(0x8000 | 0xA2))
        }
        release()
        wasInside = false
    }

    /// A click on the picture while the window was not the key one yet: controlling the PC begins when it is
    private var captureWhenKey = 0.0
    private func capturePending() {
        guard captureWhenKey > 0, CACurrentMediaTime() - captureWhenKey < 0.6, let w = window, w.isKeyWindow else { return }
        captureWhenKey = 0
        if !captured { capture() }
    }

    private func noteNonModifierPress(_ flags: NSEvent.ModifierFlags) {
        if flags.contains(.control) || flags.contains(.option) { comboDirty = true }
    }

    private func checkReleaseCombo(_ flags: NSEvent.ModifierFlags) {
        let ctrl = flags.contains(.control), opt = flags.contains(.option)
        if ctrl && opt {
            if !comboArmed { comboArmed = true; comboDirty = false }
        } else if !ctrl && !opt {
            let fire = comboArmed && !comboDirty
            comboArmed = false; comboDirty = false
            if fire { release() }
        }
    }

    private func key(_ code: UInt16, down: Bool, flags: NSEvent.ModifierFlags) {
        guard let vk = macToVK[code] else { return }
        if down { keysDown.insert(vk) } else { keysDown.remove(vk) }
        InputSender.shared.send([1, down ? 3 : 4, moonModifiers(flags)] + be16(0x8000 | Int(vk)))
    }

    private func mouseButton(_ e: NSEvent, down: Bool) {
        let b: UInt8
        switch e.buttonNumber {
        case 0: b = 1
        case 1: b = 3
        case 2: b = 2
        case 3: b = 4
        case 4: b = 5
        default: return
        }
        if down { buttonsDown.insert(b) } else { buttonsDown.remove(b) }
        InputSender.shared.send([3, down ? 7 : 8, b])
    }

    private func handle(_ e: NSEvent) -> NSEvent? {
        if !captured {
            // A click inside the video area starts controlling the PC
            if e.type == .leftMouseDown, e.window === window,
               let v = window?.contentView, v.bounds.contains(v.convert(e.locationInWindow, from: nil)) {
                let use = clickFilter?(e) ?? .capture
                // A click kept from AppKit here (it closed a panel, or starts controlling the PC) never
                // reaches the window. If it is the click that brought the app to the front, the window
                // then never became the key window (and asking for it by hand did nothing), so the pointer
                // could not go in by itself any more ("마우스 자동 전환") until the title bar was clicked.
                // Such a click goes on to AppKit, which makes the window the key one and does no more with
                // it; if it was to start controlling the PC, that begins once the window is the key one.
                if use != .app, let w = window, !w.isKeyWindow {
                    if use == .capture, e.clickCount == 1 {
                        captureWhenKey = CACurrentMediaTime()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.capturePending() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.capturePending() }
                    }
                    return e
                }
                switch use {
                case .capture: if e.clickCount == 1 { capture(); return nil }
                case .app: return e
                case .swallow: return nil
                }
            }
            if e.type == .mouseMoved { maybeEnter() }
            return e
        }
        switch e.type {
        case .keyDown:
            // Cmd+Esc releases the mouse/keyboard back to the Mac; Cmd+Q still quits Moon
            if e.keyCode == 0x35 && e.modifierFlags.contains(.command) { release(); return nil }
            if e.keyCode == 0x0C && e.modifierFlags.contains(.command) { release(); return e }
            // Cmd+Ctrl+F toggles full screen even while controlling the PC
            if e.keyCode == 0x03 && e.modifierFlags.contains(.command) && e.modifierFlags.contains(.control) {
                window?.toggleFullScreen(nil); return nil
            }
            noteNonModifierPress(e.modifierFlags)
            if !e.isARepeat { key(e.keyCode, down: true, flags: e.modifierFlags) }
        case .keyUp:
            key(e.keyCode, down: false, flags: e.modifierFlags)
        case .flagsChanged:
            if e.keyCode == 0x39 { // Caps Lock: macOS only reports the toggle, so tap it
                key(0x39, down: true, flags: e.modifierFlags); key(0x39, down: false, flags: e.modifierFlags)
            } else if let flag = modifierKeyFlag[e.keyCode] {
                let down = e.modifierFlags.contains(flag)
                if down && flag != .control && flag != .option { noteNonModifierPress(e.modifierFlags) }
                key(e.keyCode, down: down, flags: e.modifierFlags)
                checkReleaseCombo(e.modifierFlags)
            }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if pointing { point(dx: e.deltaX, dy: e.deltaY); return nil }
            accX += e.deltaX; accY += e.deltaY
            let dx = Int(accX.rounded(.towardZero)), dy = Int(accY.rounded(.towardZero))
            if dx != 0 || dy != 0 {
                accX -= Double(dx); accY -= Double(dy)
                InputSender.shared.send([2] + be16(dx) + be16(dy))
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            noteNonModifierPress(e.modifierFlags)
            mouseButton(e, down: true)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            mouseButton(e, down: false)
        case .scrollWheel:
            let scale = e.hasPreciseScrollingDeltas ? 4.0 : 120.0
            let v = Int((e.scrollingDeltaY * scale).rounded()), h = Int((-e.scrollingDeltaX * scale).rounded())
            if v != 0 { InputSender.shared.send([4] + be16(max(-32768, min(32767, v)))) }
            if h != 0 { InputSender.shared.send([7] + be16(max(-32768, min(32767, h)))) }
        default:
            return e
        }
        return nil
    }
}

// MARK: - F1–F12 while controlling the PC

/// macOS keeps some function-key presses for itself (F11 shows the desktop, Control with F2–F8 moves the
/// keyboard focus, …) and they never reach the app as key events. While the PC is being controlled the
/// function keys, alone and with any of the four modifier keys, are taken as hot keys instead: those come
/// to the app first and need no permission. (Only while controlling: they are the Mac's again after.)
final class FunctionKeys {
    static let shared = FunctionKeys()
    /// macOS key code, pressed or let go
    var onKey: ((UInt16, Bool) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private static let codes: [UInt32] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]
    private static let signature: OSType = 0x53454C4B   // 'SELK'

    func on() {
        guard refs.isEmpty else { return }
        if handler == nil {
            var kinds = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                         EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                let got = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                            nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard got == noErr, id.signature == FunctionKeys.signature else { return OSStatus(eventNotHandledErr) }
                let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                FunctionKeys.shared.onKey?(UInt16(id.id >> 8), down)
                return noErr
            }, 2, &kinds, nil, &handler)
        }
        for code in Self.codes {
            for m in 0..<16 {
                var mods: UInt32 = 0
                if m & 1 != 0 { mods |= UInt32(cmdKey) }
                if m & 2 != 0 { mods |= UInt32(optionKey) }
                if m & 4 != 0 { mods |= UInt32(controlKey) }
                if m & 8 != 0 { mods |= UInt32(shiftKey) }
                var ref: EventHotKeyRef?
                let id = EventHotKeyID(signature: Self.signature, id: code << 8 | UInt32(m))
                if RegisterEventHotKey(code, mods, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref { refs.append(ref) }
            }
        }
    }

    func off() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }
}

// MARK: - The top row of keys as F1–F12 while controlling the PC ("F1~F12를 PC로 보내기")

/// With "F1, F2 등의 키를 표준 기능 키로 사용" off (as macOS comes), the keyboard driver turns the top row
/// into brightness, Mission Control, volume, … before any app sees a key. On the Mac's own keyboard fn gives
/// the F key back; a keyboard plugged in has no fn that macOS knows, so its F keys never reach the PC at all.
/// With the option on, that setting of macOS is switched to "function keys" while the PC is controlled, and
/// put back the moment control ends (the same switch System Settings turns; it needs no permission).
final class FnKeyMode {
    static let shared = FnKeyMode()
    /// The option, as the phone says it
    var wanted = false { didSet { if !wanted { end() } } }
    private var before: UInt32?
    private static let heldKey = "fnKeyModeHeld"

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.end()
        }
    }

    private static func with<T>(_ body: (io_connect_t) -> T?) -> T? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(connect) }
        return body(connect)
    }
    private static func read() -> UInt32? {
        with { c in
            var v: UInt32 = 0
            var n: IOByteCount = 0
            let ok = IOHIDGetParameter(c, kIOHIDFKeyModeKey as CFString, IOByteCount(MemoryLayout<UInt32>.size), &v, &n) == KERN_SUCCESS
            return ok ? v : nil
        }
    }
    @discardableResult private static func write(_ v: UInt32) -> Bool {
        with { c in
            var v = v
            return IOHIDSetParameter(c, kIOHIDFKeyModeKey as CFString, &v, IOByteCount(MemoryLayout<UInt32>.size)) == KERN_SUCCESS
        } ?? false
    }

    /// Control of the PC begins
    func begin() {
        guard wanted, before == nil, let now = Self.read(), now == 0 else { return }
        guard Self.write(1) else { return }
        before = now
        UserDefaults.standard.set(true, forKey: Self.heldKey)
    }
    /// Control ends (or the option was turned off, or the app quits)
    func end() {
        guard let b = before else { return }
        before = nil
        Self.write(b)
        UserDefaults.standard.removeObject(forKey: Self.heldKey)
    }
    /// At launch: the app went down the last time while it held the keys (it could not put them back)
    static func recover() {
        guard UserDefaults.standard.bool(forKey: heldKey) else { return }
        write(0)
        UserDefaults.standard.removeObject(forKey: heldKey)
    }
}

// MARK: - Game controllers (DualSense, Xbox, …) via GameController framework

final class GamepadBridge {
    private var slots: [GCController?] = [nil, nil, nil, nil]

    func start() {
        GCController.shouldMonitorBackgroundEvents = true
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.add(c) }
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.remove(c) }
        }
        GCController.controllers().forEach { add($0) }
        GCController.startWirelessControllerDiscovery {}
    }

    private var activeMask: Int {
        var m = 0
        for (i, c) in slots.enumerated() where c != nil { m |= 1 << i }
        return m
    }

    private func add(_ c: GCController) {
        guard c.extendedGamepad != nil, !slots.contains(where: { $0 === c }),
              let i = slots.firstIndex(where: { $0 == nil }) else { return }
        slots[i] = c
        NSLog("Selucid: gamepad \(i) connected: \(c.vendorName ?? "?")")
        let pad = c.extendedGamepad!
        pad.buttonHome?.preferredSystemGestureState = .disabled
        pad.buttonMenu.preferredSystemGestureState = .disabled
        pad.buttonOptions?.preferredSystemGestureState = .disabled
        pad.valueChangedHandler = { [weak self] p, _ in self?.sendState(i, p) }
        announceAll()
    }

    // MARK: rumble (CoreHaptics on the controller)

    private final class Motor {
        let engine: CHHapticEngine
        var player: CHHapticAdvancedPatternPlayer?
        var running = false
        init?(_ c: GCController, _ loc: GCHapticsLocality, sharpness: Float) {
            guard let h = c.haptics, h.supportedLocalities.contains(loc),
                  let e = h.createEngine(withLocality: loc) else { return nil }
            engine = e
            engine.isAutoShutdownEnabled = false
            engine.resetHandler = { [weak self] in try? self?.engine.start(); self?.running = false }
            let ev = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ], relativeTime: 0, duration: 30)
            if let pat = try? CHHapticPattern(events: [ev], parameters: []) {
                player = try? engine.makeAdvancedPlayer(with: pat)
                player?.loopEnabled = true
            }
        }
        func set(_ v: Float) {
            guard let p = player else { return }
            if v <= 0.01 {
                if running { try? p.stop(atTime: CHHapticTimeImmediate); running = false }
                return
            }
            if !running {
                try? engine.start()
                try? p.start(atTime: CHHapticTimeImmediate)
                running = true
            }
            try? p.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: v, relativeTime: 0)],
                                  atTime: CHHapticTimeImmediate)
        }
    }
    // per slot: [low (left handle), high (right handle), left trigger, right trigger]
    private var motors: [[Motor?]] = Array(repeating: [], count: 4)

    func rumble(type: UInt8, number: Int, a: UInt16, b: UInt16) {
        guard number >= 0, number < 4, let c = slots[number] else { return }
        if motors[number].isEmpty {
            motors[number] = [Motor(c, .leftHandle, sharpness: 0.2), Motor(c, .rightHandle, sharpness: 0.8),
                              Motor(c, .leftTrigger, sharpness: 0.5), Motor(c, .rightTrigger, sharpness: 0.5)]
            if motors[number][0] == nil, motors[number][1] == nil, let all = Motor(c, .default, sharpness: 0.5) {
                motors[number][0] = all // controller without per-handle haptics
            }
        }
        let fa = Float(a) / 65535, fb = Float(b) / 65535
        if type == 1 {
            if motors[number][1] == nil { motors[number][0]?.set(max(fa, fb)) }
            else { motors[number][0]?.set(fa); motors[number][1]?.set(fb) }
        } else {
            motors[number][2]?.set(fa); motors[number][3]?.set(fb)
        }
    }

    private func remove(_ c: GCController) {
        guard let i = slots.firstIndex(where: { $0 === c }) else { return }
        slots[i] = nil
        motors[i].forEach { $0?.set(0) }
        motors[i] = []
        // Tell the host the slot is gone (mask without it), with a neutral state
        InputSender.shared.send([5, UInt8(i)] + be16(activeMask) + be32(0) + [0, 0] + be16(0) + be16(0) + be16(0) + be16(0))
    }

    /// Re-send controller arrival + current state (after connecting or reconnecting to the phone)
    func announceAll() {
        for (i, c) in slots.enumerated() {
            guard let c = c, let pad = c.extendedGamepad else { continue }
            let isPS = pad is GCDualSenseGamepad || pad is GCDualShockGamepad
            let supported: UInt32 = 0xF000 | 0x000F | 0x0300 | 0x0010 | 0x0020 | 0x0040 | 0x0080 | 0x0400 | (isPS ? 0x100000 : 0)
            InputSender.shared.send([6, UInt8(i)] + be16(activeMask) + [isPS ? 0x02 : 0x01] + be32(supported) + be16(0x03)) // analog triggers + rumble
            sendState(i, pad)
        }
    }

    private func sendState(_ i: Int, _ p: GCExtendedGamepad) {
        var b: UInt32 = 0
        if p.buttonA.isPressed { b |= 0x1000 }
        if p.buttonB.isPressed { b |= 0x2000 }
        if p.buttonX.isPressed { b |= 0x4000 }
        if p.buttonY.isPressed { b |= 0x8000 }
        if p.dpad.up.isPressed { b |= 0x0001 }
        if p.dpad.down.isPressed { b |= 0x0002 }
        if p.dpad.left.isPressed { b |= 0x0004 }
        if p.dpad.right.isPressed { b |= 0x0008 }
        if p.leftShoulder.isPressed { b |= 0x0100 }
        if p.rightShoulder.isPressed { b |= 0x0200 }
        if p.buttonMenu.isPressed { b |= 0x0010 }
        if p.buttonOptions?.isPressed == true { b |= 0x0020 }
        if p.leftThumbstickButton?.isPressed == true { b |= 0x0040 }
        if p.rightThumbstickButton?.isPressed == true { b |= 0x0080 }
        if p.buttonHome?.isPressed == true { b |= 0x0400 }
        if let ds = p as? GCDualSenseGamepad, ds.touchpadButton.isPressed { b |= 0x100000 }
        if let ds4 = p as? GCDualShockGamepad, ds4.touchpadButton.isPressed { b |= 0x100000 }
        func axis(_ v: Float) -> Int { Int((max(-1, min(1, v)) * 32767).rounded()) }
        func trig(_ v: Float) -> UInt8 { UInt8((max(0, min(1, v)) * 255).rounded()) }
        InputSender.shared.send([5, UInt8(i)] + be16(activeMask) + be32(b)
            + [trig(p.leftTrigger.value), trig(p.rightTrigger.value)]
            + be16(axis(p.leftThumbstick.xAxis.value)) + be16(axis(p.leftThumbstick.yAxis.value))
            + be16(axis(p.rightThumbstick.xAxis.value)) + be16(axis(p.rightThumbstick.yAxis.value)))
    }
}
