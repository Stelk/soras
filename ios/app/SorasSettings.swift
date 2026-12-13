// The stream settings, shown and changed from the Mac (Soras's gear button, control message 11). The Mac
// knows no setting by itself: it shows the list it gets here. Changes are only kept until "apply" saves them.

import Foundation

/// What the stream is made with. Saved on the phone.
struct SorasStream: Equatable {
    var width = 3456, height = 2234, fps = 120, kbps = 80_000
    var cellKbps = 20_000      // the bitrate on cellular
    var codec = "auto"         // auto, hevc, h264
    var swapAltWin = false

    static let kbpsRange = 5_000...150_000   // (above that, a USB 2 cable adds delay)
    static let cellRange = 2_000...80_000

    static func saved() -> SorasStream {
        let d = UserDefaults.standard
        var s = SorasStream()
        if let v = d.dictionary(forKey: "sorasStream") {
            s.width = v["width"] as? Int ?? s.width
            s.height = v["height"] as? Int ?? s.height
            s.fps = v["fps"] as? Int ?? s.fps
            s.kbps = v["kbps"] as? Int ?? s.kbps
            s.cellKbps = v["cellKbps"] as? Int ?? s.cellKbps
            s.codec = v["codec"] as? String ?? s.codec
            s.swapAltWin = v["swapAltWin"] as? Bool ?? s.swapAltWin
        }
        return s
    }

    func save() {
        UserDefaults.standard.set(["width": width, "height": height, "fps": fps, "kbps": kbps, "cellKbps": cellKbps, "codec": codec, "swapAltWin": swapAltWin],
                                  forKey: "sorasStream")
    }

    /// Even sizes only: video encoders need them
    mutating func setSize(_ w: Int, _ h: Int) -> Bool {
        guard (320...7680).contains(w), (240...4320).contains(h) else { return false }
        width = w / 2 * 2; height = h / 2 * 2
        return true
    }
    mutating func setFps(_ f: Int) -> Bool {
        guard (10...240).contains(f) else { return false }
        fps = f
        return true
    }
    mutating func setKbps(_ k: Int, cellular: Bool = false) {
        let range = cellular ? Self.cellRange : Self.kbpsRange, v = min(max(k, range.lowerBound), range.upperBound)
        if cellular { cellKbps = v } else { kbps = v }
    }
    /// As a stream on this network uses it: kbps is the bitrate there
    func on(cellular: Bool) -> SorasStream { var s = self; if cellular { s.kbps = cellKbps }; return s }

    /// The stream has to start again
    func needsRestart(from o: SorasStream, cellular: Bool) -> Bool {
        needsQuit(from: o) || on(cellular: cellular).kbps != o.on(cellular: cellular).kbps || codec != o.codec
    }
    /// The PC keeps the old picture size and rate for a session that goes on, so that one has to end
    func needsQuit(from o: SorasStream) -> Bool { width != o.width || height != o.height || fps != o.fps }
}

/// Used from one queue only (SorasLink's settings queue)
final class SorasSettings {
    private var saved = SorasStream.saved(), draft = SorasStream.saved()

    /// What the answer needs to know of the stream, and what "apply" does
    struct Host {
        var streaming: Bool
        var cellular: Bool
        /// Uses the new settings; true when the stream is started again for them
        var apply: (_ new: SorasStream, _ old: SorasStream) -> Bool
    }

    func handle(_ r: [String: Any], _ host: Host) -> [String: Any] {
        var problem: String?, extra: [String: Any] = [:]
        switch r["op"] as? String {
        case "open":
            let now = SorasStream.saved()
            if draft == saved { draft = now }   // (changes from before the panel was closed are still there)
            saved = now
        case "revert": saved = SorasStream.saved(); draft = saved
        case "close": return ["ok": true, "closed": true]
        case "set": problem = set(r)
        case "apply":
            let old = saved, changes = dirty().count
            draft.save()
            saved = draft
            extra = ["applied": true, "restarted": old != saved && host.apply(saved, old),
                     "msg": changes == 0 ? "Nothing to save" : "Saved"]
        default: return ["ok": false, "error": "The iPhone does not know this request"]
        }
        var out = state(host)
        if let problem { out["error"] = problem }
        return out.merging(extra) { $1 }
    }

    private func set(_ r: [String: Any]) -> String? {
        let text = (r["custom"] ?? r["value"]) as? String ?? ""
        switch r["key"] as? String {
        case "resolution":
            let p = text.lowercased().replacingOccurrences(of: "×", with: "x").replacingOccurrences(of: " ", with: "")
                .split(separator: "x", omittingEmptySubsequences: false).map { Int($0) }
            guard p.count == 2, let w = p[0], let h = p[1], draft.setSize(w, h) else { return "Enter a size such as 3456x2234" }
        case "fps":
            guard let f = Int(text.trimmingCharacters(in: .whitespaces)), draft.setFps(f) else { return "Enter a number from 10 to 240" }
        case "bitrate":
            guard let v = r["value"] as? Int else { return "Enter a number" }
            draft.setKbps(v)
        case "cellBitrate":
            guard let v = r["value"] as? Int else { return "Enter a number" }
            draft.setKbps(v, cellular: true)
        case "codec":
            guard ["auto", "hevc", "h264"].contains(text) else { return "This choice does not exist" }
            draft.codec = text
        case "swapAltWin":
            guard let on = r["value"] as? Bool else { return "This choice does not exist" }
            draft.swapAltWin = on
        default: return "This setting does not exist"
        }
        return nil
    }

    private func dirty() -> Set<String> {
        var s = Set<String>()
        if draft.width != saved.width || draft.height != saved.height { s.insert("resolution") }
        if draft.fps != saved.fps { s.insert("fps") }
        if draft.kbps != saved.kbps { s.insert("bitrate") }
        if draft.cellKbps != saved.cellKbps { s.insert("cellBitrate") }
        if draft.codec != saved.codec { s.insert("codec") }
        if draft.swapAltWin != saved.swapAltWin { s.insert("swapAltWin") }
        return s
    }

    private func state(_ host: Host) -> [String: Any] {
        let changed = dirty()
        func item(_ key: String, _ type: String, _ title: String, _ summary: String, _ more: [String: Any]) -> [String: Any] {
            var i: [String: Any] = ["k": key, "t": type, "title": title, "sum": summary, "en": true]
            if changed.contains(key) { i["dirty"] = true }
            return i.merging(more) { $1 }
        }
        /// The usual choices, the one in use when it is another, and "Custom…"
        func list(_ choices: [(String, String)], _ value: String, custom: String? = nil) -> [String: Any] {
            var c = choices
            if !c.contains(where: { $0.0 == value }) { c.append((value, value.replacingOccurrences(of: "x", with: " × "))) }
            if custom != nil { c.append(("custom", "Custom…")) }
            var out: [String: Any] = ["v": value, "ev": c.map { $0.0 }, "e": c.map { $0.1 }]
            if let custom { out["custom"] = custom }
            return out
        }
        let quit = "Changing it ends the session on the PC, which closes a running game."
        let stream = [
            item("resolution", "list", "Resolution", quit,
                 list([("3456x2234", "3456 × 2234 (MacBook Pro 16)"), ("3840x2160", "3840 × 2160"), ("2560x1600", "2560 × 1600"),
                       ("1920x1200", "1920 × 1200"), ("1920x1080", "1920 × 1080")], "\(draft.width)x\(draft.height)", custom: "res")),
            item("fps", "list", "Frame rate", quit, list([("120", "120"), ("90", "90"), ("60", "60")], "\(draft.fps)", custom: "fps")),
            item("bitrate", "seek", "Bitrate on Wi-Fi", "",
                 ["v": draft.kbps, "min": SorasStream.kbpsRange.lowerBound, "max": SorasStream.kbpsRange.upperBound,
                  "step": 1_000, "div": 1_000, "suffix": "Mbps"]),
            item("cellBitrate", "seek", "Bitrate on cellular", "Lower it when the picture stutters away from home.",
                 ["v": draft.cellKbps, "min": SorasStream.cellRange.lowerBound, "max": SorasStream.cellRange.upperBound,
                  "step": 1_000, "div": 1_000, "suffix": "Mbps"]),
            item("codec", "list", "Video codec", "Automatic takes AV1 when the PC and the Mac both have it, otherwise HEVC.",
                 list([("auto", "Automatic"), ("hevc", "HEVC"), ("h264", "H.264")], draft.codec)),
        ]
        let keys = [item("swapAltWin", "check", "Swap the Windows and Alt keys", "Option sends Windows, Command sends Alt.", ["v": draft.swapAltWin])]
        return ["ok": true, "streaming": host.streaming, "dirty": changed.count,
                "restart": host.streaming && draft.needsRestart(from: saved, cellular: host.cellular),
                "cats": [["id": "category_video_settings", "title": "Stream", "items": stream], ["id": "category_input_settings", "title": "Keyboard", "items": keys]]]
    }
}
