// Selucid (Mac receiver): reads framed AV1 from the phone over adb forward and
// shows it with hardware decoding (AVSampleBufferDisplayLayer / VideoToolbox),
// displaying every frame immediately (no buffering, no timestamps).
//
// Wire format per frame: [u32 BE length][u8 flags (bit0 = IDR)][AV1 temporal unit]

import AppKit
import Combine
import AVFoundation
import CoreMedia
import VideoToolbox
import Darwin

let PORT: UInt16 = PORT_BASE
let ADB_CANDIDATES = [Bundle.main.path(forResource: "adb", ofType: nil) ?? "",
                      "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                      NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"]

// MARK: - AV1 bit reader / sequence header

struct BitReader {
    let d: [UInt8]; var pos = 0
    init(_ d: [UInt8]) { self.d = d }
    mutating func f(_ n: Int) -> UInt32 {
        var v: UInt32 = 0
        for _ in 0..<n {
            let byte = pos >> 3
            let bit = byte < d.count ? (d[byte] >> (7 - UInt8(pos & 7))) & 1 : 0
            v = (v << 1) | UInt32(bit); pos += 1
        }
        return v
    }
    mutating func uvlc() -> UInt32 {
        var lz = 0
        while f(1) == 0 { lz += 1; if lz >= 32 { return UInt32.max } }
        return lz == 0 ? 0 : f(lz) + (1 << lz) - 1
    }
}

struct SeqInfo {
    var profile: UInt32 = 0, level0: UInt32 = 0, tier0: UInt32 = 0
    var width = 0, height = 0
    var highBitdepth: UInt32 = 0, twelveBit: UInt32 = 0, mono: UInt32 = 0
    var ssx: UInt32 = 1, ssy: UInt32 = 1, csp: UInt32 = 0
    var cp: UInt32 = 2, tc: UInt32 = 2, mc: UInt32 = 2, fullRange: UInt32 = 0
}

func parseSequenceHeader(_ p: [UInt8]) -> SeqInfo {
    var r = BitReader(p); var s = SeqInfo()
    s.profile = r.f(3); _ = r.f(1)
    let reduced = r.f(1)
    var decoderModelInfo: UInt32 = 0, bufDelayLen = 0
    if reduced == 1 {
        s.level0 = r.f(5)
    } else {
        if r.f(1) == 1 { // timing_info_present
            _ = r.f(32); _ = r.f(32)
            if r.f(1) == 1 { _ = r.uvlc() }
            decoderModelInfo = r.f(1)
            if decoderModelInfo == 1 {
                bufDelayLen = Int(r.f(5)) + 1; _ = r.f(32); _ = r.f(5); _ = r.f(5)
            }
        }
        let initialDisplayDelay = r.f(1)
        let cnt = Int(r.f(5)) + 1
        for i in 0..<cnt {
            _ = r.f(12)
            let lvl = r.f(5); let tier = lvl > 7 ? r.f(1) : 0
            if i == 0 { s.level0 = lvl; s.tier0 = tier }
            if decoderModelInfo == 1 && r.f(1) == 1 {
                _ = r.f(bufDelayLen); _ = r.f(bufDelayLen); _ = r.f(1)
            }
            if initialDisplayDelay == 1 && r.f(1) == 1 { _ = r.f(4) }
        }
    }
    let wb = Int(r.f(4)) + 1, hb = Int(r.f(4)) + 1
    s.width = Int(r.f(wb)) + 1; s.height = Int(r.f(hb)) + 1
    if reduced == 0 && r.f(1) == 1 { _ = r.f(4); _ = r.f(3) } // frame ids
    _ = r.f(3) // 128x128 sb, filter intra, intra edge
    if reduced == 0 {
        _ = r.f(4) // interintra, masked, warped, dual filter
        let orderHint = r.f(1)
        if orderHint == 1 { _ = r.f(2) }
        var force: UInt32 = 2
        if r.f(1) == 0 { force = r.f(1) }
        if force > 0 { if r.f(1) == 0 { _ = r.f(1) } }
        if orderHint == 1 { _ = r.f(3) }
    }
    _ = r.f(3) // superres, cdef, restoration
    // color_config
    s.highBitdepth = r.f(1)
    if s.profile == 2 && s.highBitdepth == 1 { s.twelveBit = r.f(1) }
    s.mono = s.profile == 1 ? 0 : r.f(1)
    if r.f(1) == 1 { s.cp = r.f(8); s.tc = r.f(8); s.mc = r.f(8) }
    if s.mono == 1 {
        s.fullRange = r.f(1); s.ssx = 1; s.ssy = 1
    } else if s.cp == 1 && s.tc == 13 && s.mc == 0 {
        s.fullRange = 1; s.ssx = 0; s.ssy = 0
    } else {
        s.fullRange = r.f(1)
        if s.profile == 0 { s.ssx = 1; s.ssy = 1 }
        else if s.profile == 1 { s.ssx = 0; s.ssy = 0 }
        else if s.twelveBit == 1 { s.ssx = r.f(1); s.ssy = s.ssx == 1 ? r.f(1) : 0 }
        else { s.ssx = 1; s.ssy = 0 }
        if s.ssx == 1 && s.ssy == 1 { s.csp = r.f(2) }
    }
    return s
}

struct OBU { var type: Int; var whole: ArraySlice<UInt8>; var payload: ArraySlice<UInt8> }

func splitOBUs(_ d: [UInt8]) -> [OBU] {
    var out: [OBU] = []; var i = 0
    while i < d.count {
        let start = i
        let h = d[i]; let type = Int((h >> 3) & 0xF)
        let ext = (h >> 2) & 1, hasSize = (h >> 1) & 1
        i += 1 + Int(ext)
        var size = d.count - i
        if hasSize == 1 {
            size = 0; var shift = 0
            while i < d.count {
                let b = d[i]; i += 1
                size |= Int(b & 0x7F) << shift; shift += 7
                if b & 0x80 == 0 { break }
            }
        }
        let end = min(i + size, d.count)
        out.append(OBU(type: type, whole: d[start..<end], payload: d[i..<end]))
        i = end
    }
    return out
}

// MARK: - Receiver

final class Receiver {
    let layer: AVSampleBufferDisplayLayer
    var format: CMVideoFormatDescription?
    var lastSeqHeader: [UInt8] = []
    var frames = 0, bytes = 0
    var onStats: (() -> Void)?
    var currentSize = (0, 0)
    var onSize: ((Int, Int) -> Void)?
    var lastFps = 0, lastMbps = 0.0, hdr = false
    /// "AV1 10bit", "HEVC 10bit", "H.264 8bit": from the stream's own headers
    var codec = ""
    /// Which codec the phone says it is passing on (the flags of each unit): 0 AV1, 1 H.264, 2 HEVC
    private var wire = 0
    /// H.264 / HEVC: the parameter sets as last sent, by NAL unit type (SPS 7, PPS 8 / VPS 32, SPS 33, PPS 34)
    private var sets: [Int: [UInt8]] = [:]
    /// Average size of a frame and the longest wait between two frames, over the last second
    var lastFrameBytes = 0, lastGapMs = 0.0
    private var gapMax = 0.0
    /// CACurrentMediaTime() of the last video frame (0 = none yet)
    var lastFrameAt: Double = 0
    /// The Android side is not on screen (first screen or Moonlight): no link to the phone is kept
    private(set) var paused = false
    private var fdNow: Int32 = -1

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    func setPaused(_ p: Bool) {
        paused = p
        if p {
            let fd = fdNow
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }   // wakes the reader, which then closes it
        }
    }

    func start() {
        Thread.detachNewThread { self.loop() }
        // About once a second. The timer can be late (it used to stop completely while a menu
        // was open, and everything received meanwhile was then counted as one second), so the
        // numbers are divided by the time that really passed.
        var countedAt = CACurrentMediaTime()
        let t = Timer(timeInterval: 1, repeats: true) { _ in
            let now = CACurrentMediaTime()
            let dt = max(now - countedAt, 0.05); countedAt = now
            let f = self.frames, b = self.bytes; self.frames = 0; self.bytes = 0
            self.lastFps = Int((Double(f) / dt).rounded())
            self.lastMbps = Double(b) * 8 / 1e6 / dt
            self.lastFrameBytes = f > 0 ? b / f : 0
            self.lastGapMs = self.gapMax * 1000; self.gapMax = 0
            self.onStats?()
        }
        RunLoop.main.add(t, forMode: .common)   // .common: keeps running while a menu or slider is tracked
    }

    func adbForward() {
        guard !TEST_PORTS, !PhoneTransport.onIPhone, let adb = ADB_CANDIDATES.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        for port in [PORT, AUDIO_PORT, INPUT_PORT] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["forward", "tcp:\(port)", "tcp:\(port)"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
    }

    func connect() -> Int32 {
        let fd = PhoneTransport.open(PORT)
        guard fd >= 0 else { return -1 }
        // No video for 3 s = stale connection (e.g. cable pulled): recv fails, we reconnect
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    func readFully(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n); var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }

    func loop() {
        while true {
            if paused { Thread.sleep(forTimeInterval: 0.2); continue }
            adbForward()
            let fd = connect()
            if fd < 0 { Thread.sleep(forTimeInterval: 1); continue }
            NSLog("Selucid: connected")
            fdNow = fd
            var needIdr = true
            while !paused {
                guard let hdr = readFully(fd, 5) else { break }
                let len = Int(hdr[0]) << 24 | Int(hdr[1]) << 16 | Int(hdr[2]) << 8 | Int(hdr[3])
                guard len > 0, len < 64 << 20, let data = readFully(fd, len) else { break }
                let isIdr = hdr[4] & 1 == 1
                // (another codec than before, after the stream was started again with it: all is new)
                let kind = min(Int(hdr[4] >> 1) & 3, 2)
                if kind != wire {
                    wire = kind
                    format = nil; lastSeqHeader = []; sets = [:]
                    needIdr = true
                }
                if needIdr && !isIdr { continue }
                needIdr = false
                if !handle(data, codec: kind) { break } // decoder failure: reconnect to force an IDR
            }
            fdNow = -1
            close(fd)
            DispatchQueue.main.sync { self.layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil) }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// One unit from the phone, as the PC sent it. codec: 0 AV1 (OBUs), 1 H.264, 2 HEVC (both Annex B)
    func handle(_ data: [UInt8], codec kind: Int = 0) -> Bool {
        frames += 1; bytes += data.count
        let now = CACurrentMediaTime()
        if lastFrameAt > 0 { gapMax = max(gapMax, now - lastFrameAt) }
        lastFrameAt = now
        if kind != 0 { wire = kind; return handleNals(data) }
        var tu: [UInt8] = []; tu.reserveCapacity(data.count)
        for o in splitOBUs(data) {
            if o.type == 2 { continue } // temporal delimiter
            if o.type == 1 {
                let seq = Array(o.whole)
                if seq != lastSeqHeader || format == nil {
                    lastSeqHeader = seq
                    makeFormat(Array(o.payload), seqObu: seq)
                }
            }
            tu.append(contentsOf: o.whole)
        }
        guard let fmt = format, !tu.isEmpty else { return true }
        return show(tu, fmt)
    }

    /// H.264 / HEVC. The PC sends NAL units with start codes between them (Annex B); the Mac's decoder wants
    /// each with its length before it, and the parameter sets (which come as units of their own before a
    /// key frame's picture) apart, as the format's description.
    private func handleNals(_ data: [UInt8]) -> Bool {
        var sample: [UInt8] = []; sample.reserveCapacity(data.count + 16)
        var changed = false
        for r in Self.splitAnnexB(data) {
            let first = data[r.lowerBound]
            let type = wire == 1 ? Int(first & 0x1F) : Int((first >> 1) & 0x3F)
            if wire == 1 ? (type == 7 || type == 8) : (type >= 32 && type <= 34) {
                let set = Array(data[r])
                if sets[type] != set { sets[type] = set; changed = true }
                continue
            }
            if wire == 1 ? type == 9 : type == 35 { continue }   // access unit delimiter
            let n = r.count
            sample += [UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)]
            sample += data[r]
        }
        if changed || format == nil { makeNalFormat() }
        guard let fmt = format, !sample.isEmpty else { return true }
        return show(sample, fmt)
    }

    /// Where the NAL units are in Annex B data (without their start codes, and the zeros before those)
    static func splitAnnexB(_ d: [UInt8]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        let n = d.count
        var start = -1, i = 0
        d.withUnsafeBufferPointer { p in
            while i + 2 < n {
                if p[i + 2] > 1 { i += 3; continue }           // (no start code can end here or just after)
                if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 {
                    if start >= 0 {
                        var end = i
                        while end > start, p[end - 1] == 0 { end -= 1 }
                        if end > start { out.append(start..<end) }
                    }
                    start = i + 3
                    i += 3
                } else {
                    i += 1
                }
            }
        }
        if start >= 0, start < n { out.append(start..<n) }
        return out
    }

    private func makeNalFormat() {
        let need = wire == 1 ? [7, 8] : [32, 33, 34]
        let parts = need.compactMap { sets[$0] }
        guard parts.count == need.count else { return }
        let datas = parts.map { NSData(bytes: $0, length: $0.count) }
        var pointers = datas.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        var sizes = datas.map { $0.length }
        var f: CMFormatDescription?
        let st: OSStatus
        if wire == 1 {
            st = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: &pointers,
                                                                     parameterSetSizes: &sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
        } else {
            st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3, parameterSetPointers: &pointers,
                                                                     parameterSetSizes: &sizes, nalUnitHeaderLength: 4, extensions: nil,
                                                                     formatDescriptionOut: &f)
        }
        withExtendedLifetime(datas) {}
        guard st == noErr, let f else { NSLog("Selucid: parameter sets not taken (\(st))"); return }
        let dim = CMVideoFormatDescriptionGetDimensions(f)
        let transfer = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        hdr = transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) || transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        let bits = (CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue
        codec = (wire == 1 ? "H.264" : "HEVC") + " " + (bits.map { "\($0)bit" } ?? (hdr ? "10bit" : "8bit"))
        let w = Int(dim.width), h = Int(dim.height)
        if currentSize != (w, h) {
            currentSize = (w, h)
            let cb = onSize
            DispatchQueue.main.async { cb?(w, h) }
        }
        NSLog("Selucid: format \(codec) \(w)x\(h) hdr=\(hdr)")
        format = f
    }

    /// One picture's data, as the decoder wants it, onto the layer at once
    private func show(_ tu: [UInt8], _ fmt: CMVideoFormatDescription) -> Bool {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: tu.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: tu.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let bb = block else { return true }
        tu.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: tu.count) }
        var sample: CMSampleBuffer?
        var size = tu.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sb = sample else { return true }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let r = layer.sampleBufferRenderer
        if r.status == .failed {
            NSLog("Selucid: renderer failed: \(String(describing: r.error))")
            return false
        }
        r.enqueue(sb)
        return true
    }

    func makeFormat(_ payload: [UInt8], seqObu: [UInt8]) {
        let s = parseSequenceHeader(payload)
        hdr = s.tc == 16
        codec = "AV1 " + (s.highBitdepth == 0 ? "8bit" : s.twelveBit == 1 ? "12bit" : "10bit")
        if currentSize != (s.width, s.height) {
            currentSize = (s.width, s.height)
            let cb = onSize, w = s.width, h = s.height
            DispatchQueue.main.async { cb?(w, h) }
        }
        var av1C: [UInt8] = [0x81, UInt8(s.profile << 5 | s.level0),
                             UInt8(s.tier0 << 7 | s.highBitdepth << 6 | s.twelveBit << 5 | s.mono << 4 | s.ssx << 3 | s.ssy << 2 | s.csp),
                             0]
        av1C += seqObu
        var ext: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": Data(av1C)],
            kCMFormatDescriptionExtension_FullRangeVideo: s.fullRange == 1,
        ]
        if s.cp == 9 { ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020 }
        else { ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2 }
        if s.tc == 16 { ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ }
        else { ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2 }
        if s.mc == 9 { ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 }
        else { ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 }
        var f: CMVideoFormatDescription?
        let st = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1,
                                                width: Int32(s.width), height: Int32(s.height),
                                                extensions: ext as CFDictionary, formatDescriptionOut: &f)
        NSLog("Selucid: format \(s.width)x\(s.height) profile=\(s.profile) level=\(s.level0) 10bit=\(s.highBitdepth) cp/tc/mc=\(s.cp)/\(s.tc)/\(s.mc) status=\(st)")
        format = f
    }
}

// MARK: - Audio receiver (s16le PCM from the phone → AVAudioEngine, small ring buffer)

let AUDIO_PORT: UInt16 = PORT_BASE + 1

final class AudioReceiver {
    private var lock = os_unfair_lock()
    private var ring: [Float] = []      // interleaved stereo
    private var readIdx = 0, count = 0
    private var started = false
    private var engine: AVAudioEngine?
    private var rate = 48000
    private var fdNow: Int32 = -1
    /// Muted from the control panel: the audio link to the phone is closed and not reopened
    private(set) var muted = false
    /// Volume of Selucid only (not the whole Mac), 0…1
    var volume: Float = 1 { didSet { DispatchQueue.main.async { self.engine?.mainMixerNode.outputVolume = self.volume } } }

    /// Sound waiting to be played, in ms (the latency the buffer adds)
    var bufferedMs: Int {
        os_unfair_lock_lock(&lock); let c = count; os_unfair_lock_unlock(&lock)
        return c * 1000 / max(rate, 1)
    }

    func setMuted(_ m: Bool) {
        muted = m
        if m {
            let fd = fdNow
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }   // wakes the reader, which then closes it
        }
    }
    /// The Android side is not on screen: no sound from the phone (separate from the user's mute)
    private(set) var paused = false
    func setPaused(_ p: Bool) {
        paused = p
        if p {
            let fd = fdNow
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        }
    }

    // Latency targets (in stereo frames, computed from rate)
    private var startFrames: Int { rate * 15 / 1000 }   // begin playing after 15 ms buffered
    private var maxFrames: Int { rate * 60 / 1000 }     // above 60 ms buffered → trim
    private var trimToFrames: Int { rate * 20 / 1000 }  // trim back to 20 ms

    func start() { Thread.detachNewThread { self.loop() } }

    private func readFully(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n); var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }

    private func be32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) << 24 | Int(b[o+1]) << 16 | Int(b[o+2]) << 8 | Int(b[o+3])
    }

    private func loop() {
        while true {
            if muted || paused { Thread.sleep(forTimeInterval: 0.2); continue }
            let fd = PhoneTransport.open(AUDIO_PORT)   // adb forward is set up by the video receiver
            if fd < 0 { Thread.sleep(forTimeInterval: 1); continue }
            guard let hello = readFully(fd, 16), String(bytes: hello[0..<8], encoding: .ascii) == "MOONAUD1" else {
                close(fd); Thread.sleep(forTimeInterval: 1); continue
            }
            let r = be32(hello, 8), ch = be32(hello, 12)
            NSLog("Selucid: audio connected \(r) Hz \(ch) ch")
            setupEngine(rate: r)
            fdNow = fd
            while !muted && !paused {
                guard let h = readFully(fd, 4) else { break }
                let len = be32(h, 0)
                guard len > 0, len < 1 << 20, let pcm = readFully(fd, len) else { break }
                push(pcm, channels: ch)
            }
            fdNow = -1
            close(fd)
            os_unfair_lock_lock(&lock); count = 0; started = false; os_unfair_lock_unlock(&lock)
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    private func setupEngine(rate r: Int) {
        if engine != nil && r == rate { return }
        engine?.stop()
        rate = r
        os_unfair_lock_lock(&lock)
        ring = [Float](repeating: 0, count: rate * 2) // 1 s of stereo
        readIdx = 0; count = 0; started = false
        os_unfair_lock_unlock(&lock)

        let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
        let src = AVAudioSourceNode(format: fmt) { [unowned self] _, _, frameCount, abl in
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            let L = bufs[0].mData!.assumingMemoryBound(to: Float.self)
            let R = bufs[1].mData!.assumingMemoryBound(to: Float.self)
            let n = Int(frameCount)
            os_unfair_lock_lock(&self.lock)
            if !self.started && self.count >= self.startFrames { self.started = true }
            let cap = self.ring.count / 2
            for i in 0..<n {
                if self.started && self.count > 0 {
                    L[i] = self.ring[self.readIdx * 2]; R[i] = self.ring[self.readIdx * 2 + 1]
                    self.readIdx = (self.readIdx + 1) % cap; self.count -= 1
                } else {
                    L[i] = 0; R[i] = 0
                    if self.started { self.started = false } // underrun: re-prebuffer
                }
            }
            os_unfair_lock_unlock(&self.lock)
            return noErr
        }
        let e = AVAudioEngine()
        e.attach(src)
        e.connect(src, to: e.mainMixerNode, format: fmt)
        e.mainMixerNode.outputVolume = volume
        do { try e.start() } catch { NSLog("Selucid: audio engine failed: \(error)") }
        engine = e
    }

    private func push(_ pcm: [UInt8], channels ch: Int) {
        let frames = pcm.count / 2 / ch
        os_unfair_lock_lock(&lock)
        let cap = ring.count / 2
        pcm.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for f in 0..<frames {
                let l = Float(Int16(littleEndian: s[f * ch])) / 32768
                let r = ch > 1 ? Float(Int16(littleEndian: s[f * ch + 1])) / 32768 : l
                let w = (readIdx + count) % cap
                ring[w * 2] = l; ring[w * 2 + 1] = r
                if count < cap { count += 1 } else { readIdx = (readIdx + 1) % cap }
            }
        }
        if count > maxFrames { // too much buffered: skip ahead to keep latency low
            let drop = count - trimToFrames
            readIdx = (readIdx + drop) % cap; count -= drop
        }
        os_unfair_lock_unlock(&lock)
    }
}

// MARK: - App / window

/// Window whose "full screen" covers the whole display, including the area around the notch.
/// (macOS native full screen always leaves the notch strip empty.)
final class VideoWindow: NSWindow {
    private(set) var covering = false
    private var savedFrame = NSRect.zero
    /// The picture fills the whole window; the title bar is our own glass one (chrome.swift)
    static let normalStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
    /// Called after the window went into or out of the notch-covering mode
    var onCoveringChanged: (() -> Void)?
    /// Hides the system title bar and its buttons (needed again whenever the style mask changes)
    func hideSystemTitleBar() {
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        for b: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(b)?.isHidden = true
        }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // Let the window sit over the menu bar / notch area while covering
    override func constrainFrameRect(_ r: NSRect, to s: NSScreen?) -> NSRect {
        covering ? r : super.constrainFrameRect(r, to: s)
    }
    /// Which full screen: chosen on the phone (Soras settings › Mac connection › full screen style).
    /// The borderless one covers the whole display, notch strip included; macOS full screen leaves that strip empty.
    func wantsCovering(on scr: NSScreen) -> Bool {
        guard let v = contentView as? VideoView else { return false }
        return !v.macosFullScreen
    }
    /// Set while leaving macOS full screen only to come straight back in the covering kind
    var pendingCovering = false
    /// macOS full screen cannot use the notch strip. If the status display moves beside the notch (or the picture
    /// becomes taller) while already in it, nothing would show until full screen is left and entered
    /// again by hand, so do exactly that here.
    func reconsiderFullScreen() {
        guard let scr = screen, !pendingCovering else { return }
        if styleMask.contains(.fullScreen), !covering, wantsCovering(on: scr) {
            pendingCovering = true
            super.toggleFullScreen(nil)   // AppDelegate.windowDidExitFullScreen enters the covering kind
        } else if covering, !wantsCovering(on: scr) {
            // the style was switched to macOS full screen while covering: out of the one, into the other
            toggleFullScreen(moving: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.covering, !self.styleMask.contains(.fullScreen) else { return }
                self.toggleFullScreen(nil)
            }
        }
    }
    override func toggleFullScreen(_ sender: Any?) { toggleFullScreen(moving: true) }
    /// On its way into or out of the borderless full screen (which of the two; what ends the motion at once)
    private(set) var coverMoving = false
    private var coverEntering = false
    private var coverFinish: (() -> Void)?
    /// `moving`: with the motion (CoverMotion: the edges go out as glass, then the picture grows like jelly)
    func toggleFullScreen(moving: Bool) {
        guard let scr = screen ?? NSScreen.main else { return }
        if styleMask.contains(.fullScreen) {   // in normal macOS full screen: leave it
            super.toggleFullScreen(nil); return
        }
        if !covering && !wantsCovering(on: scr) {
            super.toggleFullScreen(nil); return
        }
        if coverMoving {
            // by hand while it is still moving: nothing. Otherwise (the window is on its way somewhere else) the
            // motion is ended where it stands first; a way in that was under way is then followed by the way out
            if moving { return }
            let entering = coverEntering
            coverFinish?()
            if !entering { return }
        }
        let v = contentView as? VideoView
        let moves = moving && !CoverMotion.reduced && v != nil && isVisible
        let shownNow = isVisible
        let changed = { [weak self] in
            guard let self else { return }
            self.onCoveringChanged?()
            // (not brought back if it was taken off the screen meanwhile)
            if shownNow && !self.isVisible { return }
            self.makeKeyAndOrderFront(nil)
            self.makeFirstResponder(self.contentView)
            self.contentView?.needsLayout = true
        }
        if !covering {
            savedFrame = frame
            if moves, let v { v.held = v.onScreen(v.restRect()) }
            covering = true
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
            styleMask = [.borderless]
            hasShadow = false          // the shadow/edge highlight shows as a thin white line
            let there = { [weak self] in
                guard let self else { return }
                self.coverMoving = false
                self.coverFinish = nil
                self.isOpaque = true
                self.backgroundColor = .black
                self.setFrame(scr.frame, display: true)
                self.contentView?.needsLayout = true
            }
            if moves, let v {
                coverMoving = true
                coverEntering = true
                isOpaque = false
                backgroundColor = .clear
                changed()
                coverFinish = CoverMotion.grow(self, v, to: scr.frame, done: there)
            } else {
                there()
                changed()
            }
        } else {
            let back = { [weak self] in
                guard let self else { return }
                self.coverMoving = false
                self.coverFinish = nil
                self.covering = false
                NSApp.presentationOptions = []
                self.styleMask = VideoWindow.normalStyle
                self.hideSystemTitleBar()
                self.hasShadow = true
                self.isOpaque = true
                self.backgroundColor = .black
                self.setFrame(self.savedFrame, display: true)
                changed()
            }
            if moves, let v {
                coverMoving = true
                coverEntering = false
                isOpaque = false
                backgroundColor = .clear
                coverFinish = CoverMotion.shrink(self, v, to: savedFrame, beforeFrame: { NSApp.presentationOptions = [] }, done: back)
            } else {
                back()
            }
        }
    }
}

final class VideoView: NSView, CoverPicture {
    /// (held on the screen while the borderless full screen is on its way: CoverMotion)
    var held: CGRect?
    let videoLayer = AVSampleBufferDisplayLayer()
    /// Pixel size of the incoming stream; decides where the picture goes.
    var streamSize = CGSize.zero { didSet { needsLayout = true } }
    /// The stream status display is on and set to sit on both sides of the notch (chrome.swift draws it)
    var hudWanted = false
    /// From the phone's settings: go full screen the macOS way (see VideoWindow.wantsCovering)
    var macosFullScreen = false
    /// Glass controls drawn over the picture
    var chrome: ChromeController?
    private var tracking: NSTrackingArea?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer(); layer!.backgroundColor = NSColor.black.cgColor
        videoLayer.videoGravity = .resize   // we size the layer to the right shape ourselves
        videoLayer.frame = bounds
        videoLayer.preventsDisplaySleepDuringVideoPlayback = true
        layer!.addSublayer(videoLayer)
        // For looking at the glass without a stream: SELUCID_TEST_IMAGE=/path/to/picture
        if let path = ProcessInfo.processInfo.environment["SELUCID_TEST_IMAGE"], let img = NSImage(contentsOfFile: path) {
            layer!.contents = img
            layer!.contentsGravity = .resizeAspectFill
        }
    }

    // MARK: pointer -> chrome

    /// Pointer position with the origin at the top-left, like the chrome's own coordinates
    func chromePoint(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }
    override func mouseMoved(with e: NSEvent) { chrome?.pointer(at: chromePoint(e), in: bounds.size) }
    override func mouseEntered(with e: NSEvent) { chrome?.pointer(at: chromePoint(e), in: bounds.size) }
    override func mouseExited(with e: NSEvent) { chrome?.pointerLeft() }
    override func mouseDown(with e: NSEvent) {
        // our own title bar: the top strip drags the window, a double click zooms it
        if let w = window as? VideoWindow, !w.covering, !w.styleMask.contains(.fullScreen),
           chromePoint(e).y <= ChromeController.barZone {
            if e.clickCount == 2 { w.zoom(nil) } else { w.performDrag(with: e) }
            return
        }
        super.mouseDown(with: e)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        videoLayer.frame = videoRect()
        CATransaction.commit()
    }
    /// Full screen on a notched Mac:
    ///  - stream shaped like the whole screen  -> fill everything, around the notch too
    ///  - anything else                         -> fit below the notch (exact fit for "below notch" sizes)
    func videoRect() -> CGRect { heldRect() ?? restRect() }
    func restRect() -> CGRect {
        let b = bounds
        guard streamSize.width > 0, streamSize.height > 0, b.width > 0, b.height > 0 else { return b }
        let a = streamSize.width / streamSize.height
        var area = b
        if (window as? VideoWindow)?.covering == true, let top = window?.screen?.safeAreaInsets.top, top > 0 {
            let full = b.width / b.height
            if abs(a - full) / full < 0.01 { return b }
            area = CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height - top)
        }
        let w = min(area.width, area.height * a), h = w / a
        return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
    }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53, chrome?.model.confirmEnd == true { chrome?.model.answerEnd(false) }   // Esc: "no"
        else if e.keyCode == 53, let c = chrome, c.model.page != .root { c.model.go(.root) }   // Esc: one step back
        else if e.keyCode == 53, chrome?.model.expanded == true { chrome?.closePanel() }
        else if e.charactersIgnoringModifiers == "f" { window?.toggleFullScreen(nil) }
        else if e.keyCode == 53, let w = window as? VideoWindow, w.covering || w.styleMask.contains(.fullScreen) {
            w.toggleFullScreen(nil)
        }
        else { super.keyDown(with: e) }
    }
}

/// What is on screen
/// browse: the phone's computers (phone_browse.swift); phone: the picture of a stream the phone runs
enum AppMode { case start, moonlight, browse, phone, scrcpy }

/// A copy of the app made only for looking at its screens while the real one is in use
/// (bundle identifier ending in ".preview"): it never reaches for the phone, so it cannot take the
/// phone's links away from the app that is streaming.
let PREVIEW = Bundle.main.bundleIdentifier?.hasSuffix(".preview") == true
/// Preview copies only (SELUCID_SLOW=10 in the environment): the first screen's motions that many
/// times slower, to look at them step by step. Always 1 in the real app.
let SLOW: Double = PREVIEW ? max(1, Double(ProcessInfo.processInfo.environment["SELUCID_SLOW"] ?? "") ?? 1) : 1

/// Runs Selucid's own side of the app: the first screen and the Android side. The app itself (main(),
/// the NSApplication, its delegate) belongs to Moonlight, the program this library is loaded into
/// (moonlight.swift); selucid_boot() at the bottom of this file is where it starts.
final class AppDelegate: NSObject, NSWindowDelegate {
    var window: NSWindow!
    var view: VideoView!
    var panel: PanelLink!
    let chromeModel = ChromeModel()
    var chrome: ChromeController!
    lazy var menuBar = MenuBar(model: chromeModel)
    private var didInitialSize = false
    var receiver: Receiver!
    let audio = AudioReceiver()
    let input = InputCapture()
    let gamepads = GamepadBridge()
    var phone: PhoneStats?

    // MARK: the first screen (launcher.swift)

    let launcherModel = LauncherModel()
    var launcher: LauncherWindow?
    let watch = PhoneWatch()
    /// The phone's last settings: they can arrive while the first screen is still up
    private var lastConfig: PhoneConfig?
    private(set) var mode = AppMode.start
    /// "Android Soras와 연결": the phone's computers and apps, before a stream (phone_browse.swift)
    let browse = PhoneBrowseModel()
    /// The phone app's settings opened from that window (the picture window has its own)
    let browseSettings = ChromeModel()
    var browseWindow: PhoneBrowseWindow?
    /// The phone was asked to start a stream: given up on if it does not come
    private var streamWait: DispatchWorkItem?
    /// The phone's stream was running at its last word
    private var phoneStreaming = false
    /// Settings messages from the phone so far (one comes right after the link only while its app has a stream's settings)
    private var configCount = 0
    private var streamEndCheck: DispatchWorkItem?
    /// The Android side was built once already (it is hidden and paused while something else is on screen)
    private var phoneBuilt = false
    /// "Start by itself" works only for the first screen the app opens with: not after coming back to
    /// it, and not at once when the switch is turned on (it is for the next launch)
    private var launchAuto = UserDefaults.standard.bool(forKey: "autoStartPhone")
    private var foundBefore = false
    /// A phone scrcpy can use was there at the last look (its coming is what starts scrcpy by itself)
    private var adbBefore = false
    /// The scrcpy window that is opening starts mirroring at once (it was opened by "start by itself")
    private var mirrorAtOnce = false
    let moonlight = MoonlightSide.shared

    // MARK: scrcpy (scrcpy.swift)

    /// Lives as long as the app (the options, the phones adb sees, the mirror while there is one)
    let scrcpy = ScrcpyModel()
    var scrcpyWindow: ScrcpyWindow?
    private var scrcpyLeaving = false
    /// The scrcpy window that has just taken the first screen's size, and where: the first screen appears there
    private var launcherComesFrom: (window: NSWindow, frame: NSRect)?
    /// The first screen comes in at a bigger window's place (Moonlight's) and springs to its own size;
    /// this puts that window away once the first screen covers it
    private var launcherGrows: (() -> Void)?
    /// Leaving macOS full screen takes a moment; the window is hidden when that is over
    private var hideAfterFullScreen = false
    /// The glass a stream waits on and leaves by (glass_stage.swift); where the computers' window was before
    /// it became that glass; that window made see-through; the glass is at its waiting place; the watch
    /// for the first picture
    private var stage: GlassStage?
    private var stageHome = NSRect.zero
    private var stageSee: SeeThrough?
    private var stageMoved = false
    private var stagePoll: Timer?
    private var stageWatch: AnyCancellable?
    private var pictureSee: SeeThrough?
    /// The user has dragged a window while it was on the glass (starting, ending, starting again): from then
    /// on it is not taken anywhere by itself; it only takes the size it should have, where it was put
    private var stageUserMoved = false
    /// The window that is on its way somewhere with the glass, where to, and what comes after
    private var stageGoal: (window: NSWindow, target: NSRect, done: () -> Void)?
    private var stageDragWatch: NSObjectProtocol?
    private var stageDragPoll: Timer?
    /// The picture window is on its way out (leavePicture)
    private var leaving = false
    /// Half the screen in pixels, as last told to the phone
    private var toldSplit = (0, 0)
    /// For the phone's "split screen": how large half of the screen is that the stream is on, or will be on
    /// (the window that is to be seen; a hidden picture window may still be on the screen of the last time)
    private func tellSplit(always: Bool = false) {
        guard InputSender.shared.v2 else { return }
        let shown = window?.isVisible == true ? window : nil
        if let v = shown as? VideoWindow, v.covering || v.styleMask.contains(.fullScreen) { return }
        guard let scr = shown?.screen ?? browseWindow?.screen ?? NSScreen.main else { return }
        let px = PanelLink.splitPixels(on: scr)
        if always || px != toldSplit {
            toldSplit = px
            InputSender.shared.sendSplit(mode: 255, width: px.0, height: px.1)
        }
    }
    /// The stream is being started again with other settings, behind the glass (restartBegan): what is known so far
    private var restarting = false
    private var restartResult: Bool?
    private var restartSplit: Int?
    /// What follows once the picture window has left macOS full screen
    private var afterFullScreen: (() -> Void)?
    /// (for trying Moonlight's way into a stream with a made-up window: MoonlightStreamDress.demo)
    private var demoSignal: DispatchSourceSignal?
    /// Where the first screen's top left corner was when it was left: it comes back there
    private var launcherHome: NSPoint?
    private var linkFeed: AnyCancellable?

    /// The first screen's frame at its usual place (nil = no place remembered or it is off every screen)
    private func launcherHomeFrame(_ size: NSSize) -> NSRect? {
        guard let p = launcherHome else { return nil }
        let r = NSRect(x: p.x, y: p.y - size.height, width: size.width, height: size.height)
        guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(r.insetBy(dx: 40, dy: 40)) }) else { return nil }
        return r
    }

    func start() {
        if UserDefaults.standard.bool(forKey: "stageDemo") {
            signal(SIGUSR1, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
            src.setEventHandler { [weak self] in if self?.mode == .moonlight { MoonlightStreamDress.shared.demo() } }
            src.resume()
            demoSignal = src
        }
        FrameWatch.startIfAsked()
        Look.shared.start()   // light / dark, as picked on the first screen (theme.swift)
        // the language changed (first screen or Moonlight's settings): Selucid's menu bar is made again in it
        NotificationCenter.default.addObserver(forName: Lang.changed, object: nil, queue: .main) { [weak self] _ in
            // (after Moonlight's own pass over the menu bar, which it makes on the same change)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.mode != .moonlight { NSApp.mainMenu = self.menuBar.build(mode: self.mode) }
                if self.window != nil { self.updateTitle() }
            }
        }
        moonlight.adoptMenu()
        moonlight.watchNewWindows()
        moonlight.quit = { [weak self] in self?.quit() }
        moonlight.onBack = { [weak self] in self?.backFromMoonlight() }
        // the input link is how the phone is found, so it runs from the very start
        InputSender.shared.onConfig = { [weak self] cfg in
            guard let self else { return }
            self.lastConfig = cfg
            self.configCount += 1
            // (the picture window is made only when it is first needed; it then takes the value from lastConfig)
            self.chromeModel.macosFullScreen = cfg.macosFullScreen
            if let v = self.view, v.macosFullScreen != cfg.macosFullScreen {
                v.macosFullScreen = cfg.macosFullScreen
                (self.window as? VideoWindow)?.reconsiderFullScreen()
            }
            self.watch.gotConfig = true
            FnKeyMode.shared.wanted = cfg.fnKeys
            // (what this Mac can play: one before M3 has no AV1 decoder, and the phone then asks the PC for HEVC)
            InputSender.shared.sendCaps(av1: VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))
            // (for the phone's own "split screen" setting: it has to know before a stream is started)
            if cfg.v2 { self.tellSplit() }
            self.panel?.onConfig(cfg)
            self.streamingChanged(cfg.streaming)
        }
        // the phone's computers and apps (phone_browse.swift)
        InputSender.shared.onBrowse = { [weak self] data in self?.browse.receive(data) }
        InputSender.shared.onConnect = { [weak self] in self?.linkUp() }
        // the phone app's settings answer whichever window asked
        InputSender.shared.onSettings = { [weak self] data in
            guard let self else { return }
            (self.mode == .phone ? self.chromeModel : self.browseSettings).phone.receive(data)
        }
        browseSettings.phone.send = { request in
            guard InputSender.shared.linked else { return false }
            InputSender.shared.sendSettings(request)
            return true
        }
        browse.send = { [weak self] request in
            guard InputSender.shared.linked else { return false }
            // a stream is asked for: the phone is told how large half of the screen it will be on is (it may
            // be another screen than the last time: a monitor plugged in since), before it starts
            if (request["op"] as? String) == "start" { self?.tellSplit(always: true) }
            InputSender.shared.sendBrowse(request)
            return true
        }
        browse.onStarted = { [weak self] in self?.waitForStream() }
        browse.onBackToStream = { [weak self] in self?.enterStream() }
        browse.onEndSession = { InputSender.shared.sendEndSession() }
        InputSender.shared.onEndResult = { [weak self] code in
            guard let self else { return }
            if self.mode == .phone { self.panel?.endResult(code) } else { self.browse.endResult(code) }
        }
        browse.openOnPhone = { DispatchQueue.global(qos: .userInitiated).async { PhoneWatch.openApp() } }
        if !PREVIEW { InputSender.shared.start() }
        menuBar.autoStart = { [weak self] in self?.launcherModel.autoStart ?? false }
        menuBar.setAutoStart = { [weak self] on in self?.launcherModel.autoStart = on }
        menuBar.backToStart = { [weak self] in self?.backToStart() }
        menuBar.quit = { [weak self] in self?.quit() }
        launcherModel.choose = { [weak self] c in self?.browse.autoGo = false; self?.chosen(c) }
        launcherModel.autoChanged = { [weak self] in self?.autoArmed() }
        scrcpy.onDevices = { [weak self] in
            guard let self else { return }
            let d = self.scrcpy.devices
            self.launcherModel.adbPhone = self.adbPhoneState()
            // a phone scrcpy can use has just come: with "start by itself" on scrcpy, it starts
            let ready = d.contains { $0.ready }
            let arrived = ready && !self.adbBefore
            self.adbBefore = ready
            if arrived, self.mode == .start, self.launchAuto, self.launcherModel.autoStart, self.launcherModel.autoTarget == .scrcpy {
                self.startScrcpyAtOnce()
            }
        }
        watch.onChange = { [weak self] found, linked in
            guard let self else { return }
            self.phoneSeen(found)
            if self.mode == .browse { self.browse.linkChanged(linked) }
        }
        // the phone adb sees, for the strip under the first screen's cards
        linkFeed = scrcpy.$devices.combineLatest(scrcpy.$usb, scrcpy.$usbPhone, IPhoneOnCable.shared.$device).sink { [weak self] devices, usb, onCable, iPhone in
            let d = devices.first { $0.serial == self?.scrcpy.o.serial && $0.ready } ?? devices.first { $0.ready }
            var link = d.map { LauncherLink(model: $0.name, wireless: $0.wireless, cable: $0.wireless ? "" : usb) }
            if link == nil, let waiting = devices.first(where: { $0.state == "unauthorized" }) {
                // debugging is on but the phone has not allowed this Mac yet
                link = LauncherLink(model: onCable?.name ?? waiting.name, wireless: false, cable: onCable?.speed ?? "",
                                    problem: LauncherLink.notAllowed)
            } else if link == nil, let p = onCable, !p.debugging {
                // a phone on the cable with USB debugging (or developer options) off: adb cannot see it
                link = LauncherLink(model: p.name, wireless: false, cable: p.speed, problem: LauncherLink.debuggingOff)
            }
            if let iPhone, d == nil { link = LauncherLink(model: "iPhone", wireless: false, cable: iPhone.cable) }
            if let self { let s = self.adbPhoneState(devices: devices, onCable: onCable); if self.launcherModel.adbPhone != s { self.launcherModel.adbPhone = s } }
            UpdateCheck.shared.readPhone(serial: d?.serial ?? "")
            if self?.launcherModel.link != link { self?.launcherModel.link = link }
            if self?.browse.link != link { self?.browse.link = link }
        }
        openStart(returning: false)
        // the still picture of the glass (light on the GPU) needs Screen Recording: asked once, after the first screen has drawn itself
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { ScreenGrab.askOnce() }
    }

    /// The first screen. returning = from Moonlight or the Android side (not at launch).
    func openStart(returning: Bool) {
        mode = .start
        if returning { launchAuto = false }
        foundBefore = false
        launcherModel.starting = nil
        launcherModel.problem = ""
        launcherModel.leaving = false
        launcherModel.leavingDark = true
        launcherModel.linkShown = false   // the window comes at its plain size; the strip follows once it is there
        // a newer Soras (at most once a day), and the phone app's version read again (it may have been updated)
        UpdateCheck.shared.check(force: false)
        UpdateCheck.shared.forgetPhone()
        if let serial = scrcpy.devices.first(where: { $0.ready })?.serial { UpdateCheck.shared.readPhone(serial: serial) }
        InputSender.shared.enabled = true
        NSApp.mainMenu = menuBar.build(mode: .start)
        PlainSettings.shared.close()
        if !PREVIEW { watch.start() }
        scrcpy.watch(true)   // the scrcpy card shows whether a phone is there
        // "start by itself" is on: give the phone a moment before the first screen is drawn at all,
        // so a phone that is already there opens without the first screen flashing by
        let wait = launcherModel.autoStart && launchAuto ? 0.9 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.mode == .start, self.launcher == nil else { return }
            self.showLauncher()
        }
    }

    func showLauncher() {
        let w = LauncherWindow(model: launcherModel)
        w.delegate = self
        launcher = w
        if let (old, frame) = launcherComesFrom, let away = launcherGrows {
            // in Moonlight's window's place, empty, then to its own size with what is on it coming in
            launcherComesFrom = nil
            launcherGrows = nil
            let own = w.frame.size
            let target = launcherHomeFrame(own)
                ?? NSRect(x: frame.midX - own.width / 2, y: frame.midY - own.height / 2, width: own.width, height: own.height)
            launcherModel.leavingDark = false
            launcherModel.leaving = true
            w.setFrame(frame, display: false)
            w.alphaValue = 0
            w.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14 * SLOW
                w.animator().alphaValue = 1
            }, completionHandler: {
                away()
                FrameSpring.run(w, to: target) { [weak self] in
                    guard let self, self.launcher === w else { return }
                    self.launcherModel.leaving = false
                }
            })
        } else if let (old, frame) = launcherComesFrom {
            // where the scrcpy window ended up, in its place
            launcherComesFrom = nil
            w.setFrame(frame, display: false)
            w.alphaValue = 0
            w.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14 * SLOW
                w.animator().alphaValue = 1
            }, completionHandler: { old.orderOut(nil) })
        } else {
            if let home = launcherHomeFrame(w.frame.size) { w.setFrame(home, display: false) }
            w.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The phone app came or went while the first screen is up
    private func phoneSeen(_ found: Bool) {
        guard mode == .start else { return }
        if launcherModel.phoneFound != found { launcherModel.phoneFound = found }
        let arrived = found && !foundBefore
        foundBefore = found
        guard arrived else { return }
        guard launchAuto else { return }   // only for the first screen the app opened with
        if launcherModel.autoStart, launcherModel.autoTarget == .phone, launcherModel.starting == nil {
            // straight to the stream, or to the computers to pick one
            browse.autoGo = launcherModel.autoStream
            chosen(.phone)
        }
    }

    /// "Start by itself" (or where it goes, or "straight to the stream") was changed by hand: it is for the
    /// next launch of the app. Nothing starts now because of it, and this launch does not start by itself any more.
    private func autoArmed() {
        launchAuto = false
    }

    /// scrcpy by itself: its window opens, and with "straight to the stream" the mirror starts without the start button
    private func startScrcpyAtOnce() {
        guard !PREVIEW, mode == .start, launcherModel.starting == nil else { return }
        mirrorAtOnce = launcherModel.autoStream
        chosen(.scrcpy)
    }

    func chosen(_ c: LaunchChoice) {
        guard launcherModel.starting == nil, mode == .start else { return }
        if let f = launcher?.frame { launcherHome = NSPoint(x: f.minX, y: f.maxY) }
        launcherModel.starting = c
        launcherModel.problem = ""
        watch.stop()
        switch c {
        case .phone:
            scrcpy.watch(false)
            if phoneStreaming {
                // the phone is streaming already: straight to the picture
                startPhoneMode()
                closeLauncher()
            } else {
                showBrowse()
            }
        case .scrcpy:
            mode = .scrcpy
            NSApp.mainMenu = menuBar.build(mode: .scrcpy)
            showScrcpyWindow()
        case .moonlight:
            scrcpy.watch(false)
            mode = .moonlight
            InputSender.shared.enabled = false   // no link to a phone while Moonlight is the one in use
            // a breath first, so "opening…" is on the card before Moonlight's window is built
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.mode == .moonlight else { return }
                self.showMoonlight()
            }
        }
    }

    /// Moonlight's screen. Like the scrcpy screen: the first screen's window turns into Moonlight's main
    /// window (what is on it goes, it springs to that window's place and size, and the window comes in).
    private func showMoonlight() {
        guard let target = moonlight.prepare() else {
            openStart(returning: true)
            launcherModel.problem = T("Moonlight 화면을 열지 못했습니다")
            return
        }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let from = launcher, from.isVisible, !from.isMiniaturized, !still, !target.styleMask.contains(.fullScreen) else {
            moonlight.reveal(fade: 0)
            closeLauncher()
            return
        }
        launcher = nil
        from.delegate = nil
        // Moonlight's window (invisible yet) lays itself out and draws now, before anything moves: left to
        // the next turn, that work (150 ms the first time on a slow Mac) fell into the spring's first frames
        target.contentView?.layoutSubtreeIfNeeded()
        target.displayIfNeeded()
        CATransaction.flush()
        launcherModel.leavingDark = false
        launcherModel.leaving = true
        FrameSpring.run(from, to: target.frame) { [weak self] in
            guard let self, self.mode == .moonlight else { from.orderOut(nil); return }
            self.moonlight.reveal()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16 * SLOW) { from.orderOut(nil) }
        }
    }

    /// "홈 화면" (the pill on Moonlight's window, or its menu): its windows are put away, the first
    /// screen comes back. Its main window turns into the first screen the other way round.
    private func backFromMoonlight() {
        guard mode == .moonlight else { return }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let (w, away) = moonlight.parkButMain() {
            launcherComesFrom = (w, w.frame)
            launcherGrows = away
            openStart(returning: true)
            return
        }
        moonlight.hide { [weak self] in
            guard let self, self.mode == .moonlight else { return }
            self.openStart(returning: true)
        }
    }

    private func closeLauncher() {
        guard let w = launcher else { return }
        launcher = nil
        w.delegate = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            w.animator().alphaValue = 0
        }, completionHandler: {
            w.orderOut(nil)
        })
    }

    /// From the Android side or the scrcpy screen back to the first screen
    func backToStart() {
        switch mode {
        case .phone:
            // from the picture back to the phone's computers (the stream goes on on the phone)
            leavePicture()
        case .browse:
            dropStage()
            browseSettings.open = nil
            watch.stop()
            // the phone app is quit completely (not only put away): opened again later it starts fresh.
            // The session on the PC stays (ending it is "세션 종료").
            if !PREVIEW {
                streamWait?.cancel(); streamWait = nil
                streamEndCheck?.cancel(); streamEndCheck = nil
                phoneStreaming = false   // (the stream on the phone ends with its app)
                browse.streamLive = false
                DispatchQueue.global(qos: .userInitiated).async { PhoneWatch.quitApp() }
            }
            guard let w = browseWindow else { openStart(returning: true); return }
            if w.isVisible, !w.isMiniaturized, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                // the first screen comes in this window's place and springs to its own size (as from Moonlight)
                launcherComesFrom = (w, w.frame)
                launcherGrows = { w.orderOut(nil) }
            } else {
                w.orderOut(nil)
            }
            openStart(returning: true)
        case .scrcpy:
            guard let w = scrcpyWindow, !scrcpyLeaving else { return }
            // a mirror is this window: it ends with it. The window empties and takes the first
            // screen's size; the first screen then appears in exactly that place.
            scrcpyLeaving = true
            scrcpy.stop()
            w.leave(to: LauncherView.size, at: launcherHomeFrame(LauncherView.size)) { [weak self] frame in
                guard let self else { return }
                self.scrcpyLeaving = false
                guard self.scrcpyWindow === w else { return }
                self.scrcpyWindow = nil
                self.launcherComesFrom = (w, frame)
                self.openStart(returning: true)
            }
        default:
            return
        }
    }

    /// The scrcpy screen. The first screen's window turns into it: what is on it goes, the window
    /// springs to the new size, and the scrcpy window (the same glass) takes its place.
    private func showScrcpyWindow() {
        let w = ScrcpyWindow(model: scrcpy) { [weak self] in self?.backToStart() }
        w.onClose = { [weak self, weak w] in
            guard let self, self.scrcpyWindow === w else { return }
            self.scrcpyWindow = nil
            self.scrcpy.watch(false)
            DispatchQueue.main.async { self.quit() }
        }
        scrcpyWindow = w
        scrcpy.watch(true)
        // opened by "start by itself": the mirror starts as soon as the window is there
        let atOnce = mirrorAtOnce
        mirrorAtOnce = false
        let begin = { [weak self, weak w] in
            guard atOnce else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 * SLOW) {
                guard let self, let w, self.mode == .scrcpy, self.scrcpyWindow === w else { return }
                self.scrcpy.start()
            }
        }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let from = launcher, from.isVisible, !from.isMiniaturized, !still else {
            closeLauncher()
            w.makeKeyAndOrderFront(nil)
            w.arrived()
            begin()
            return
        }
        launcher = nil
        from.delegate = nil
        launcherModel.leavingDark = false
        launcherModel.leaving = true
        // around the first screen's middle, so one seems to turn into the other
        let f = from.frame
        w.setFrameOrigin(NSPoint(x: f.midX - w.frame.width / 2, y: f.midY - w.frame.height / 2))
        let target = w.framed(w.frame.size)
        w.setFrame(target, display: false)
        w.contentView?.layoutSubtreeIfNeeded()   // (before anything moves, not when it comes in)
        FrameSpring.run(from, to: target) { [weak self] in
            guard let self, self.mode == .scrcpy, self.scrcpyWindow === w else { from.orderOut(nil); return }
            w.alphaValue = 0
            w.makeKeyAndOrderFront(nil)
            w.arrived()
            begin()
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14 * SLOW
                w.animator().alphaValue = 1
            }, completionHandler: { from.orderOut(nil) })
        }
    }

    // Closing the first screen or the picture with the red button = quitting the app
    // (the app delegate is Moonlight's, so "quit after the last window" has to be done here)
    func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow, w === launcher || w === window || w === browseWindow else { return }
        if w === launcher { launcher = nil }
        DispatchQueue.main.async { [weak self] in self?.quit() }
    }

    /// Quits the app from the first screen or the Android side
    func quit() {
        moonlight.letGoForQuit()
        NSApp.terminate(nil)
        // Still here = something of Moonlight's refused (terminate does not come back otherwise).
        // With our own window gone there would be nothing on screen: show what is in the way.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.mode != .moonlight else { return }
            let ownUp = self.mode == .phone ? self.window?.isVisible == true
                : self.mode == .browse ? self.browseWindow?.isVisible == true
                : self.mode == .scrcpy ? self.scrcpyWindow != nil : self.launcher != nil
            guard !ownUp else { return }
            if self.mode == .phone { self.suspendPhoneMode() }
            self.watch.stop()
            self.mode = .moonlight
            InputSender.shared.enabled = false
            _ = self.moonlight.show()
        }
    }

    /// The sign on the scrcpy card: 0 none, 1 on USB, 2 wireless, 3 not allowed yet, 4 on the cable with USB debugging off
    private func adbPhoneState(devices: [AndroidDevice]? = nil, onCable: PhoneFacts.UsbAndroid?? = nil) -> Int {
        let d = devices ?? scrcpy.devices
        let cable = onCable ?? scrcpy.usbPhone
        return d.contains { $0.ready && !$0.wireless } ? 1 : d.contains { $0.ready } ? 2
            : d.contains { $0.state == "unauthorized" } ? 3 : (cable.map { !$0.debugging } ?? false) ? 4 : 0
    }

    // MARK: the phone's computers (phone_browse.swift)

    /// The link to the phone is (back) up
    private func linkUp() {
        toldSplit = (0, 0)
        if phoneBuilt { gamepads.announceAll() }
        // a phone app that was restarted (updated, or closed) sends nothing about a stream: none runs any more
        let seen = configCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.configCount == seen, self.phoneStreaming, InputSender.shared.linked else { return }
            self.streamingChanged(false)
        }
        if mode == .browse { browse.linkChanged(true); browse.refresh(force: true) }
    }

    /// The window with the phone's computers. From the first screen it is that window that grows into it.
    /// fromPicture: the picture window's frame when it is the one being left (it turns back into this window);
    /// covered: called once this window is on top of it (the picture window is put away then)
    func showBrowse(fromPicture: NSRect? = nil, over picWindow: NSWindow? = nil, covered: (() -> Void)? = nil) {
        mode = .browse
        InputSender.shared.enabled = true
        NSApp.mainMenu = menuBar.build(mode: .browse)
        PlainSettings.shared.close()
        if !PREVIEW { watch.start() }
        scrcpy.watch(true)   // how the phone is plugged in (the phone card at the bottom of the sidebar)
        browse.streamLive = phoneStreaming
        browse.linkChanged(InputSender.shared.linked)
        browse.arrive(adbPhone: scrcpy.devices.contains { $0.ready })
        browse.refresh()
        let w: PhoneBrowseWindow
        if let old = browseWindow {
            w = old
        } else {
            w = PhoneBrowseWindow(model: browse, settings: browseSettings) { [weak self] in self?.backToStart() }
            w.delegate = self
            browseWindow = w
        }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let picture = fromPicture, !still, !w.isVisible {
            // in the picture window's place: black with the pill on top (nothing else is drawn, so the window
            // moves lightly); it springs back to its own size, then the pill flies down into the start button
            // and everything else comes back
            let home = w.frame
            browse.pillSize = CGSize(width: max(chromeModel.pillWidth, 240), height: 38)
            browse.setLaunching(true)
            (w as? PhoneBrowseWindow)?.unconstrained = true
            w.setFrame(picture, display: false)
            stageHome = home
            if stageSee == nil { stageSee = SeeThrough(w) }
            w.contentView?.layoutSubtreeIfNeeded()
            w.displayIfNeeded()
            w.alphaValue = 0
            if let pic = picWindow { w.order(.above, relativeTo: pic.windowNumber) } else { w.orderFront(nil) }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                w.animator().alphaValue = 1
            }, completionHandler: { [weak self] in
                (w as? PhoneBrowseWindow)?.unconstrained = false
                guard let self, self.mode == .browse, self.browseWindow === w else { covered?(); return }
                // (the glass is this window's now: the picture window, whose it was, is about to go)
                self.tieStage(to: w)
                covered?()
                w.makeKeyAndOrderFront(nil)
                let s = self.stage
                s?.light.radius = GlassStage.radius
                // the glass (its colour gone by now: grey drops) goes to where the computers' window belongs;
                // only there does what is on that window come in, as the glass fades
                self.stageSpring(w, to: home) { [weak self] in
                    guard let self, self.mode == .browse, self.browseWindow === w else { self?.dropStage(); return }
                    self.settleBrowse(on: s)
                }
            })
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        covered?()
        guard let from = launcher, from.isVisible, !from.isMiniaturized, !still else {
            closeLauncher()
            browse.launching = false
            w.alphaValue = 1
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        browse.launching = false
        launcher = nil
        from.delegate = nil
        launcherModel.leavingDark = false
        launcherModel.leaving = true
        if !w.isVisible {   // around the first screen's middle, so one seems to turn into the other
            let f = from.frame
            w.setFrameOrigin(NSPoint(x: f.midX - w.frame.width / 2, y: f.midY - w.frame.height / 2))
            if let scr = from.screen?.visibleFrame { w.setFrame(constrainFrameRect(w.frame, scr), display: false) }
        }
        let target = w.frame
        // (laid out before anything moves, not when it comes in at the end of the spring)
        if !w.isVisible { w.contentView?.layoutSubtreeIfNeeded() }
        FrameSpring.run(from, to: target) { [weak self] in
            guard let self, self.mode == .browse, self.browseWindow === w else { from.orderOut(nil); return }
            w.alphaValue = 0
            w.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14 * SLOW
                w.animator().alphaValue = 1
            }, completionHandler: { from.orderOut(nil) })
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func constrainFrameRect(_ r: NSRect, _ scr: NSRect) -> NSRect {
        var r = r
        r.origin.x = min(max(r.minX, scr.minX), scr.maxX - r.width)
        r.origin.y = min(max(r.minY, scr.minY), scr.maxY - r.height)
        return r
    }

    /// The phone said it is starting a stream: its picture window opens once the stream runs there
    private func waitForStream() {
        streamWait?.cancel()
        if phoneStreaming { enterStream(); return }
        beginStage()
        let give = DispatchWorkItem { [weak self] in
            guard let self, self.mode == .browse, self.browse.starting != nil else { return }
            self.browse.startFailed(T("스트리밍이 시작되지 않았습니다. 휴대폰 화면을 확인해 주세요"))
        }
        streamWait = give
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: give)
    }

    /// The phone's stream started or ended (its Game screen came or went)
    private func streamingChanged(_ now: Bool) {
        let was = phoneStreaming
        phoneStreaming = now
        browse.streamLive = now
        guard now != was else { return }
        if now {
            streamEndCheck?.cancel()
            // started from this window (or on the phone itself while it is up): the picture takes over
            if mode == .browse { enterStream() }
        } else if mode == .phone {
            // ended (on the phone, or "end session"): back to the computers once it is clear it is not a restart
            streamEndCheck?.cancel()
            let check = DispatchWorkItem { [weak self] in
                guard let self, self.mode == .phone, !self.phoneStreaming, !self.leaving, !self.restarting else { return }
                self.leavePicture()
            }
            streamEndCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: check)
        }
    }

    /// From the picture window back to the computers' window: the glass comes on over the whole picture, lit
    /// wide in the last picture's colour, and the picture fades into it; the colour draws back to the middle
    /// and is gone (grey drops are left); the glass goes to where the computers' window belongs, and that
    /// window's content comes in.
    /// ending: "세션 종료" was pressed. It all starts at once, and the glass waits (grey drops) until the
    /// session is known to be over before it goes back.
    private func leavePicture(ending: Bool = false) {
        guard !leaving else { return }
        guard let w = window as? VideoWindow, w.isVisible, !w.isMiniaturized, !GlassStage.reduced, stage == nil else {
            dropStage()
            suspendPhoneMode()
            showBrowse()
            return
        }
        // macOS full screen is a Space of its own, where none of this can be shown: the window leaves it first,
        // with the system's own motion, and the rest follows
        if w.styleMask.contains(.fullScreen) {
            leaving = true
            afterFullScreen = { [weak self] in
                guard let self else { return }
                self.leaving = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.mode == .phone else { return }
                    self.leavePicture(ending: ending)
                }
            }
            input.release()
            chrome.closePanel()
            w.toggleFullScreen(nil)
            return
        }
        leaving = true
        input.release()
        chrome.closePanel()
        let s = GlassStage(frame: w.frame)
        stage = s
        stageMoved = false
        stageUserMoved = false
        stageGoal = nil
        s.light.radius = w.covering ? 0 : GlassStage.radius
        s.light.flood(PictureColour.tones(of: view.videoLayer) ?? .grey)
        s.show(under: w)
        tieStage(to: w)
        let see = SeeThrough(w)
        let began = CACurrentMediaTime()
        // back to the computers' window, which as glass with the pill on it takes the picture window's place
        let home = { [weak self] in
            guard let self, self.stage === s else { return }
            self.showBrowse(fromPicture: s.frame, over: s) { [weak self] in
                self?.suspendPhoneMode()
                w.alphaValue = 1
                self?.leaving = false
            }
        }
        Fade.window(w, to: 0, 0.7) { [weak self] in
            see.restore()
            guard let self, self.stage === s else { return }
            s.light.gather { [weak self] in
                guard let self, self.stage === s else { return }
                guard ending else { home(); return }
                // the session is being ended: the glass waits until it is over (or it is clear that it will
                // not be: the picture then comes back)
                self.stagePoll?.invalidate()
                self.stagePoll = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] t in
                    guard let self, self.stage === s, self.mode == .phone else { t.invalidate(); return }
                    let over = !self.phoneStreaming && !self.panel.ending
                    let waited = CACurrentMediaTime() - began
                    if over || (!self.phoneStreaming && waited > 6) {
                        t.invalidate(); self.stagePoll = nil
                        self.streamEndCheck?.cancel()
                        home()
                    } else if !self.panel.ending && waited > 5 || waited > 24 {
                        // not ended after all (no session, or nothing heard): the picture is shown again
                        t.invalidate(); self.stagePoll = nil
                        self.leaving = false
                        let again = SeeThrough(w)
                        Fade.window(w, to: 1, 0.5) { again.restore() }
                        s.leave(0.6) { [weak self] in if self?.stage === s { self?.stage = nil } }
                    }
                }
            }
        }
    }

    /// The stream is being started again with other settings ("저장 후 적용" in the control centre, split screen
    /// on or off, the phone's settings): the picture leaves as when it ends (out of full screen first, then into
    /// the glass, lit in its colour, which draws back to grey drops), the glass goes to where the new picture
    /// will be (the left half of the screen for a split one), and the new picture comes in as any picture does.
    /// split: the split mode asked for (nil: whatever the phone says when it is back)
    func restartBegan(split: Int?) {
        guard mode == .phone, let w = window as? VideoWindow, w.isVisible, !w.isMiniaturized, !GlassStage.reduced,
              stage == nil, !leaving, !restarting else { return }
        restarting = true
        restartResult = nil
        restartSplit = split
        input.release()
        chrome.closePanel()
        let glass = { [weak self] in
            guard let self, self.restarting, self.mode == .phone, self.stage == nil, w.isVisible else { self?.restarting = false; return }
            let s = GlassStage(frame: w.frame)
            self.stage = s
            self.stageMoved = false
            self.stageUserMoved = false
            self.stageGoal = nil
            s.light.flood(PictureColour.tones(of: self.view.videoLayer) ?? .grey)
            s.show(under: w)
            self.tieStage(to: w)
            let see = SeeThrough(w)
            Fade.window(w, to: 0, 0.7) { [weak self] in
                see.restore()
                guard let self, self.stage === s else { return }
                s.light.gather { [weak self] in
                    guard let self, self.stage === s, let scr = w.screen ?? NSScreen.main else { return }
                    let there = { [weak self] in
                        guard let self, self.stage === s else { return }
                        self.stageMoved = true
                        self.restartReveal()
                    }
                    let mode = self.restartSplit ?? self.lastConfig?.split ?? 0
                    // split: the left half. Split turned off: back to the middle, at the usual size
                    let half = PanelLink.splitFrame(on: scr)
                    let wasSplit = abs(s.frame.width - half.width) < 4 && abs(s.frame.minX - half.minX) < 4
                    let place = mode != 0 ? half : wasSplit ? GlassStage.place(on: scr) : s.frame
                    if place != s.frame { FrameSpring.run(s, to: place, response: 0.7, damping: 0.86, done: there) } else { there() }
                }
            }
        }
        // out of either kind of full screen first, with that kind's own motion
        if w.styleMask.contains(.fullScreen) {
            afterFullScreen = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: glass) }
            w.toggleFullScreen(nil)
        } else if w.covering {
            w.toggleFullScreen(nil)
            var tries = 0
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { t in
                tries += 1
                guard !w.covering && !w.coverMoving || tries > 40 else { return }
                t.invalidate()
                glass()
            }
        } else {
            glass()
        }
    }

    /// The restart is over (the new stream sends, or it did not come). False if there is no glass to show it on.
    func restartEnded(ok: Bool, split: Int) -> Bool {
        guard restarting else { return false }
        restartResult = ok
        restartSplit = split
        restartReveal()
        return true
    }

    /// Once the glass is where the new picture will be and the restart is over: the picture comes in
    private func restartReveal() {
        guard restarting, let ok = restartResult, let s = stage else { return }
        // (the glass may still be on its way to the side: it is waited for; only its place can have changed)
        if stageMoved, (restartSplit ?? 0) != 0, let scr = s.screen ?? NSScreen.main, s.frame != PanelLink.splitFrame(on: scr) {
            stageMoved = false
            FrameSpring.run(s, to: PanelLink.splitFrame(on: scr), response: 0.7, damping: 0.86) { [weak self] in
                guard let self, self.stage === s else { return }
                self.stageMoved = true
                self.restartReveal()
            }
            return
        }
        guard stageMoved else { return }
        restarting = false
        restartResult = nil
        if ok {
            placePicture(split: restartSplit, fresh: true)
        } else {
            // it did not come: the window is shown as it is (and left, if nothing is being sent any more)
            dropStage()
            window?.alphaValue = 1
            if !phoneStreaming { leavePicture() }
        }
    }

    /// "세션 종료", after "yes": the way out starts at once, while the phone is told to end the session
    private func endSession() {
        guard InputSender.shared.linked, mode == .phone else { panel.endSession(); return }
        panel.endSession()
        leavePicture(ending: true)
    }

    // MARK: the glass between the computers and the picture (glass_stage.swift)

    /// The glass belongs to this window from now on: it lies just under it and goes wherever the window is
    /// dragged. (They were two windows that knew nothing of each other: dragging the one with the pill on it
    /// left the glass behind.) nil: it belongs to none.
    private func tieStage(to w: NSWindow?) {
        guard let s = stage else { return }
        if let p = s.parent, p !== w { p.removeChildWindow(s) }
        if let w, s.parent !== w, w.isVisible, s.isVisible { w.addChildWindow(s, ordered: .below) }
        watchStageDrags()
    }
    /// A window is dragged by hand while the glass is up: whatever was taking it somewhere lets go of it at
    /// once, and when the hand lets go it only takes its size, where it is now.
    private func watchStageDrags() {
        guard stageDragWatch == nil else { return }
        stageDragWatch = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.stage != nil, let w = n.object as? NSWindow, w === self.browseWindow || w === self.window,
                  NSEvent.pressedMouseButtons & 1 != 0 else { return }
            self.stageUserMoved = true
            guard let goal = self.stageGoal, self.stageDragPoll == nil else { return }
            FrameSpring.stop(goal.window)
            self.stageWaitForHand()
        }
    }
    /// The window is in the user's hand: it goes on (to its size, where it was put) when the hand lets go
    private func stageWaitForHand() {
        stageDragPoll?.invalidate()
        stageDragPoll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
            guard let self, self.stage != nil, let goal = self.stageGoal else { t.invalidate(); self?.stageDragPoll = nil; return }
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            t.invalidate()
            self.stageDragPoll = nil
            self.stageSpring(goal.window, to: goal.target, done: goal.done)
        }
    }
    /// A window goes somewhere with the glass under it. Once the user has dragged it, it keeps to where it
    /// was put and only takes that size (kept on its screen).
    private func stageSpring(_ w: NSWindow, to target: NSRect, done: @escaping () -> Void) {
        var to = target
        if stageUserMoved {
            to = NSRect(x: (w.frame.midX - target.width / 2).rounded(), y: (w.frame.midY - target.height / 2).rounded(),
                        width: target.width, height: target.height)
            if let v = (w.screen ?? NSScreen.main)?.visibleFrame {
                to.origin.x = min(max(to.minX, v.minX), max(v.maxX - to.width, v.minX))
                to.origin.y = min(max(to.minY, v.minY), max(v.maxY - to.height, v.minY))
            }
        }
        stageGoal = (w, target, done)
        // (still being dragged: not now, the two would pull against each other)
        if stageUserMoved, NSEvent.pressedMouseButtons & 1 != 0 { stageWaitForHand(); return }
        FrameSpring.run(w, to: to, response: 0.7, damping: 0.86, with: stage.map { [$0] } ?? []) { [weak self] in
            self?.stageGoal = nil
            done()
        }
    }

    /// What is on the computers' window fades away and it is glass (the pill flies up on it); the glass then
    /// goes to the middle of the screen and the stream is waited for there
    private func beginStage() {
        guard stage == nil, let from = browseWindow, from.isVisible, !from.isMiniaturized, !GlassStage.reduced,
              let scr = from.screen ?? NSScreen.main else { return }
        let s = GlassStage(frame: from.frame)
        stage = s
        stageHome = from.frame
        stageMoved = false
        browseSettings.open = nil
        browse.pillSize = CGSize(width: max(chromeModel.pillWidth, 240), height: 38)
        stageUserMoved = false
        stageGoal = nil
        s.show(under: from, fade: 0.3)
        tieStage(to: from)
        stageSee = SeeThrough(from)
        browse.fly(true)
        // while the session is being fetched, the bar of glass along the top is there (it slides up and away
        // when the picture comes)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 * SLOW) { [weak self] in
            guard let self, self.stage === s, self.browse.launching else { return }
            self.browse.showLoadingBar(true)
        }
        // the start that does not come after all (the phone says so, or nothing is heard): back
        stageWatch = browse.$starting.dropFirst().sink { [weak self] now in
            guard now == nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stage === s, self.mode == .browse, !self.phoneStreaming else { return }
                self.cancelStage()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 * SLOW) { [weak self] in
            guard let self, self.stage === s else { return }
            // (a split picture waits where it will be: the left half of the screen)
            let place = (self.lastConfig?.split ?? 0) != 0 ? PanelLink.splitFrame(on: scr) : GlassStage.place(on: scr)
            self.stageSpring(from, to: place) { [weak self] in
                guard let self, self.stage === s else { return }
                self.stageMoved = true
            }
        }
    }

    /// Back from the glass to the computers' window as it was
    private func cancelStage() {
        guard let s = stage, let from = browseWindow else { dropStage(); return }
        stagePoll?.invalidate(); stagePoll = nil
        stageWatch = nil
        browse.showLoadingBar(false)
        stageSpring(from, to: stageHome) { [weak self] in
            guard let self, self.stage === s else { return }
            self.settleBrowse(on: s)
        }
    }

    /// The computers' window is where it belongs, still glass: what is on it comes in and the glass fades
    private func settleBrowse(on s: GlassStage?) {
        browse.fly(false)
        // (what is on the window fades in over the glass, which is so seen to fade away; once it is all
        // there the window is an ordinary one again and the glass, now covered, is taken away)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55 * SLOW) { [weak self] in
            guard let self, self.stage === s else { return }
            self.dropStage()
        }
    }

    /// The glass is gone at once, and the computers' window is an ordinary window again
    private func dropStage() {
        stagePoll?.invalidate(); stagePoll = nil
        stageWatch = nil
        stageDragPoll?.invalidate(); stageDragPoll = nil
        stageGoal = nil
        tieStage(to: nil)
        if let b = browseWindow, let p = b.parent { p.removeChildWindow(b) }
        if browse.loadingBar { browse.loadingBar = false }
        // (left half way: the computers' window is itself again, where it was)
        if stageSee != nil, browse.launching, let w = browseWindow {
            w.setFrame(stageHome, display: false)
            browse.setLaunching(false)
        }
        stageSee?.restore(); stageSee = nil
        // (the picture window, if it was left hidden on the glass, is itself again)
        pictureSee?.restore(); pictureSee = nil
        if let w = window, mode == .phone || !w.isVisible { w.alphaValue = 1 }
        stage?.orderOut(nil); stage = nil
        stageMoved = false
        stageUserMoved = false
        leaving = false
        restarting = false
    }

    /// On the glass: once it is in its place and a picture has come, the picture window is shown
    private func awaitPicture() {
        let began = CACurrentMediaTime()
        stagePoll?.invalidate()
        stagePoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            guard let self, self.stage != nil, self.mode == .phone else { t.invalidate(); return }
            guard self.stageMoved, let r = self.receiver else { return }
            // (a picture since the wait began; given up after a while: the window then shows what there is)
            let have = r.lastFrameAt > began && r.currentSize.0 > 0
            guard have || CACurrentMediaTime() - began > 8 else { return }
            t.invalidate()
            self.stagePoll = nil
            self.placePicture()
        }
    }

    /// The picture window is put where it will show, as large as fits in the glass, with nothing of it to
    /// be seen yet (it has to be on the screen for a picture of it to be had); once there is one, on
    /// split: the split mode, if the caller knows it better than the phone's last word.
    /// fresh: the stream was started again, so the last picture's shape is the old one's
    private func placePicture(split: Int? = nil, fresh: Bool = false) {
        guard let s = stage, let w = window else { dropStage(); return }
        stageWatch = nil
        var shape: CGFloat = 16.0 / 9
        if fresh, let c = lastConfig, c.width > 0, c.height > 0 { shape = CGFloat(c.width) / CGFloat(c.height) }
        else if view.streamSize.width > 0, view.streamSize.height > 0 { shape = view.streamSize.width / view.streamSize.height }
        else if let c = lastConfig, c.width > 0, c.height > 0 { shape = CGFloat(c.width) / CGFloat(c.height) }
        var target = GlassStage.fit(shape, in: s.frame)
        // a split picture's window is the left half of the screen, whatever shape the last picture had
        // (the new one may not have come yet, and "창 비율 고정" may be off)
        let splitMode = split ?? lastConfig?.split ?? 0
        if splitMode != 0, !stageUserMoved, let scr = s.screen ?? w.screen ?? NSScreen.main { target = PanelLink.splitFrame(on: scr) }
        // (the glass is let go of while the picture window is put on it: a window that moves takes what
        // belongs to it along)
        tieStage(to: nil)
        w.setFrame(target, display: true)
        let see = SeeThrough(w)
        pictureSee = see
        w.alphaValue = 0.02   // (on the screen, so that it has a picture, but not to be seen: not even its edge)
        w.makeKeyAndOrderFront(nil); w.makeFirstResponder(view)
        // from here on it is the picture window that is dragged: the glass goes with it, and so does the
        // computers' window (the pill on it), as long as it is there
        tieStage(to: w)
        if let from = browseWindow, from.isVisible, stageSee != nil, from.parent == nil { w.addChildWindow(from, ordered: .below) }
        // The light takes the picture's colours, so it waits for a picture that can be trusted: the first
        // ones of a stream are often not it (black while the PC's screen changes its resolution, a wallpaper
        // that is still coming up, the last picture of the stream before). So: a picture that came since
        // now, and whose colours have stayed the same for a moment (longer if it is black all over). A
        // little later rather than in a wrong colour; never longer than a few seconds.
        let began = CACurrentMediaTime()
        var last: PictureTones?
        var steadySince = began
        stagePoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            guard let self, self.stage === s else { t.invalidate(); return }
            let now = CACurrentMediaTime()
            let fresh = (self.receiver?.lastFrameAt ?? 0) > began
            let tones = PictureColour.tones(of: self.view.videoLayer)
            if let tones {
                if let l = last, l.differs(from: tones) < 0.05 {} else { steadySince = now }
                last = tones
            }
            var ready = false
            if let tones, fresh || now - began > 1.5 {
                ready = now - steadySince >= (tones.dark ? 1.4 : 0.5) * SLOW
            }
            // (no picture at all for a while, or one that never rests: it goes on with what there is)
            if !ready, now - began > (last == nil ? 1.5 : 3.2) { ready = true }
            guard ready else { return }
            t.invalidate()
            self.stagePoll = nil
            self.revealPicture(on: s, colour: last ?? .grey, see: see, target: target)
        }
    }

    /// A light of the picture's colour drops in the middle of the glass and spreads over it; only once it has
    /// does the picture come in on it, while the glass fades away (drawing in to the picture as it goes)
    private func revealPicture(on s: GlassStage, colour: PictureTones, see: SeeThrough, target: NSRect) {
        // the pill that flew up on the computers' window goes (the picture window's own shows once the picture is there)
        if let from = browseWindow, from.isVisible, stageSee != nil {
            let home = stageHome
            let browseSee = stageSee
            stageSee = nil
            // the bar of glass along the top slides up and away, then the rest of that window goes
            let bar = browse.loadingBar
            browse.showLoadingBar(false)
            DispatchQueue.main.asyncAfter(deadline: .now() + (bar && !GlassStage.reduced ? 0.22 * SLOW : 0)) { [weak self] in
                Fade.window(from, to: 0, 0.35) { [weak self] in
                    from.parent?.removeChildWindow(from)
                    from.orderOut(nil)
                    browseSee?.restore()
                    from.setFrame(home, display: false)
                    from.alphaValue = 1
                    self?.browse.setLaunching(false)
                }
            }
        }
        s.light.drop(colour) { [weak self] in
            guard let self, self.stage === s, let w = self.window else { see.restore(); self?.window?.alphaValue = 1; return }
            Fade.window(w, to: 1, 0.8)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35 * SLOW) { [weak self] in
                FrameSpring.run(s, to: target, response: 0.7, damping: 0.9)
                s.leave(0.8) { [weak self] in
                    see.restore()
                    self?.pictureSee = nil
                    if self?.stage === s { self?.stage = nil; self?.stageMoved = false; self?.stageUserMoved = false; self?.stageGoal = nil }
                    // "창 비율 고정": the window was placed for the shape the phone said; the picture that came
                    // may have another (bars beside it then): now that the glass is gone it takes the picture's
                    self?.refitToShape()
                    self?.chrome?.flashPill()
                }
            }
        }
    }

    /// From the computers to the stream's picture window
    private func enterStream() {
        streamWait?.cancel()
        streamWait = nil
        browse.starting = nil
        browse.problem = ""
        browseSettings.open = nil
        startPhoneMode()
    }

    // MARK: the Android side

    func startPhoneMode() {
        guard mode != .phone else { return }
        mode = .phone
        watch.stop()
        InputSender.shared.enabled = true
        NSApp.mainMenu = menuBar.build(mode: .phone)
        if phoneBuilt { resumePhoneMode(); return }
        phoneBuilt = true
        let view = VideoView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        view.macosFullScreen = lastConfig?.macosFullScreen ?? false
        self.view = view
        window = VideoWindow(contentRect: view.frame, styleMask: VideoWindow.normalStyle,
                             backing: .buffered, defer: false)
        window.contentView = view
        window.delegate = self
        (window as! VideoWindow).hideSystemTitleBar()
        applyShapeLock()
        chromeModel.shapeLockChanged = { [weak self] on in self?.shapeLockChanged(on) }
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false   // keep the window object alive after close (fixes crash on close)
        window.title = "Soras"
        window.acceptsMouseMovedEvents = true
        window.center()
        // the phone has said what it sends: take the picture's place now, not when the picture comes
        if let c = lastConfig, c.width > 0, c.height > 0 { applyInitialSize(c.width, c.height) }
        if (lastConfig?.split ?? 0) != 0, let scr = window.screen ?? NSScreen.main {
            window.setFrame(PanelLink.splitFrame(on: scr), display: false)
            didInitialSize = true
        }
        showPhoneWindow()
        receiver = Receiver(layer: view.videoLayer)
        receiver.onSize = { [weak self, weak view] w, h in
            guard let self, let view, w > 0, h > 0 else { return }
            let before = view.streamSize
            view.streamSize = CGSize(width: w, height: h)
            self.applyShapeLock()
            // "창 비율 고정": the picture came back in another shape (another resolution was picked): the
            // window takes that shape too, instead of keeping the old one with bars beside the picture
            // (also checked when the shape seems the same: the window may have been placed for a shape the
            // phone said before, which the picture then did not have. While the glass of a start is up,
            // the check waits until it has gone: revealPicture)
            _ = before
            if self.didInitialSize { self.refitToShape() }
            (self.window as? VideoWindow)?.reconsiderFullScreen()
            if !self.didInitialSize {   // only once per app launch, not after a stream restart
                self.didInitialSize = true
                self.applyInitialSize(w, h)
            }
        }
        if !PREVIEW {
            receiver.start()
            audio.start()
        }
        setupChrome()
        input.window = window
        input.onCaptureChanged = { [weak self] on in
            self?.updateTitle()
            self?.chrome.setCaptured(on)
            if on { self?.panel.showCaptureHint() }
            // "클립보드 공유": the Mac's text to the PC when control begins, the PC's back when it ends
            if on { ClipboardShare.shared.toPC() } else if self?.phoneStreaming == true { ClipboardShare.shared.fromPC() }
        }
        input.clickFilter = { [weak self] e in
            guard let self else { return .capture }
            return self.chrome.clickUse(at: self.view.chromePoint(e))
        }
        // "마우스 자동 전환": where the picture is, and when the pointer is the app's own controls'
        input.pictureRect = { [weak self] in
            guard let self, let v = self.view, let w = self.window, w.isVisible, w.alphaValue > 0.5 else { return nil }
            return w.convertToScreen(v.convert(v.videoRect(), to: nil))
        }
        input.streamSize = { [weak self] in self?.view?.streamSize ?? .zero }
        input.pillHalf = { [weak self] in max(70, (self?.chromeModel.pillWidth ?? 0) / 2) + 20 }
        input.fullKind = { [weak self] in
            guard let w = self?.window as? VideoWindow else { return 0 }
            return w.covering ? 1 : w.styleMask.contains(.fullScreen) ? 2 : 0
        }
        input.chromeBusy = { [weak self] in
            guard let self else { return false }
            if self.chromeModel.expanded || self.chromeModel.confirmEnd || self.chromeModel.pillShown || self.stage != nil { return true }
            // (the pointer is on the window's buttons: it is there for them, not on its way in to the PC)
            if self.chromeModel.barShown, let w = self.window {
                let q = self.view.convert(w.mouseLocationOutsideOfEventStream, from: nil)
                let p = CGPoint(x: q.x, y: self.view.isFlipped ? q.y : self.view.bounds.height - q.y)
                if self.chromeModel.barFrame.insetBy(dx: -8, dy: -8).contains(p) { return true }
            }
            return false
        }
        InputSender.shared.onStats = { [weak self] st in self?.phone = st }
        InputSender.shared.onRumble = { [weak self] t, n, a, b in self?.gamepads.rumble(type: t, number: n, a: a, b: b) }
        // the phone app's settings (gear button): requests out, the phone's settings screen back (start())
        chromeModel.phone.send = { request in
            guard InputSender.shared.linked else { return false }
            InputSender.shared.sendSettings(request)
            return true
        }
        chromeModel.phone.onApplied = { [weak self] count, restarted in
            self?.panel.settingsApplied(count: count, restarted: restarted)
        }
        // the power button: end the session for good
        chromeModel.endSession = { [weak self] in self?.endSession() }
        chromeModel.backToStart = { [weak self] in self?.backToStart() }
        gamepads.start()   // tells the phone about the controllers if the link is already up
        panel = PanelLink(app: self)
        if let c = lastConfig { panel.onConfig(c) }
        panel.start()
        ClipboardShare.shared.say = { [weak self] text, ok in self?.panel.tell(text, ok: ok) }
        ClipboardShare.shared.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The Android side leaves the screen: its window is hidden, nothing is received from the phone
    private func suspendPhoneMode() {
        input.release()
        if chromeModel.confirmEnd { chromeModel.answerEnd(false) }
        chrome.closePanel()
        receiver.setPaused(true)
        audio.setPaused(true)
        guard let w = window as? VideoWindow else { return }
        // (at once, no motion: the window is going away. With the motion it came back on the screen when the
        // motion ended, next to the computers' window)
        if w.covering { w.toggleFullScreen(moving: false) }
        if w.styleMask.contains(.fullScreen) {
            hideAfterFullScreen = true
            w.toggleFullScreen(nil)
        } else {
            w.orderOut(nil)
        }
    }

    private func resumePhoneMode() {
        hideAfterFullScreen = false
        receiver.setPaused(false)
        audio.setPaused(false)
        if let c = lastConfig { panel.onConfig(c) }
        gamepads.announceAll()
        showPhoneWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The Android window comes on screen. From the first screen it is that window which grows into it:
    /// the first screen's window is stretched to where the picture will be while it turns black
    /// (LauncherModel.leaving), and only then is the real window put in its place.
    private func showPhoneWindow() {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let from = browseWindow, from.isVisible {
            if still || from.isMiniaturized {
                dropStage()
                from.orderOut(nil)
                window.alphaValue = 1
                window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view)
                return
            }
            // by way of the glass (already there if the stream was started from this window)
            if stage == nil { beginStage() }
            if stage != nil { awaitPicture(); return }
            let back = from.frame
            browseSettings.open = nil
            browse.pillSize = CGSize(width: max(chromeModel.pillWidth, 240), height: 38)
            browse.fly(true)
            FrameSpring.run(from, to: window.frame) { [weak self] in
                guard let self, self.mode == .phone, let w = self.window else {
                    from.orderOut(nil); from.setFrame(back, display: false); self?.browse.launching = false; return
                }
                // the real pill is out where the flying one landed, and goes back to its handle a moment later
                self.chrome?.flashPill()
                w.alphaValue = 0
                w.makeKeyAndOrderFront(nil); w.makeFirstResponder(self.view)
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.14
                    w.animator().alphaValue = 1
                }, completionHandler: {
                    from.orderOut(nil); from.setFrame(back, display: false)
                    self.browse.launching = false
                })
            }
            return
        }
        guard let from = launcher, from.isVisible, !from.isMiniaturized, !still else {
            window.alphaValue = 1
            window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view)
            return
        }
        launcher = nil
        from.delegate = nil
        launcherModel.leaving = true
        let target = window.frame
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.38 * SLOW
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.15, 1)
            from.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.mode == .phone, let w = self.window else { from.orderOut(nil); return }
            w.alphaValue = 0
            w.makeKeyAndOrderFront(nil); w.makeFirstResponder(self.view)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.14
                w.animator().alphaValue = 1
            }, completionHandler: { from.orderOut(nil) })
        })
    }

    // MARK: Glass controls over the picture (chrome.swift)

    func setupChrome() {
        chrome = ChromeController(model: chromeModel, over: view)
        view.chrome = chrome
        chromeModel.request = { type, a, b, c, d, e, f in
            sl_host_request(Int32(type), Int32(a), Int32(b), Int32(c), Int32(d), Int32(e), f)
        }
        chromeModel.windowAction = { [weak self] action in
            guard let w = self?.window as? VideoWindow else { return }
            switch action {
            case .close: w.close()
            case .minimize: w.miniaturize(nil)
            case .fullscreen: w.toggleFullScreen(nil)
            }
        }
        chromeModel.windowTile = { [weak self] t in self?.tile(t) }
        chromeModel.openPlainSettings = { [weak self] in
            guard let self, self.mode == .phone else { return }
            PlainSettings.shared.show(self.chromeModel)
        }
        // the settings leave the pill (or come back to it): the menu bar gets its "설정" menu (or loses it)
        chromeModel.pillSettingsChanged = { [weak self] _ in
            guard let self, self.mode == .phone else { return }
            NSApp.mainMenu = self.menuBar.build(mode: .phone)
        }
        chromeModel.pillSettingsMove = { [weak self] on in self?.moveSettings(toPill: on) ?? false }
        (window as! VideoWindow).onCoveringChanged = { [weak self] in self?.windowModeChanged() }
        windowModeChanged()
    }

    /// "설정을 메뉴 막대로 옮기기" and back, shown. Out: what is open under the pill closes, the two buttons
    /// slip out of the pill and fly up to the menu bar's "설정" as a drop of glass while the pill wobbles
    /// narrower, the pill draws back to its small handle, and the "설정" menu drops open to show where they
    /// went. Back: the drop comes down from "설정" into the handle, the pill opens, and the two buttons grow
    /// back into it (it wobbles wider). False: not shown (no window to show it on, "동작 줄이기").
    private func moveSettings(toPill on: Bool) -> Bool {
        let m = chromeModel
        guard mode == .phone, !GlassStage.reduced, let w = window as? VideoWindow, w.isVisible, !w.isMiniaturized,
              w.alphaValue > 0.5, stage == nil, !input.captured else { return false }
        let scr = w.screen ?? NSScreen.main
        // a place in the picture view (from its top left) -> on the screen
        let onScreen = { (r: CGRect) -> NSRect in
            let f = w.frame
            return NSRect(x: f.minX + r.minX, y: f.maxY - r.maxY, width: r.width, height: r.height)
        }
        // the small handle the pill draws back to (and grows out of)
        let handle = { () -> NSRect in
            let f = w.frame
            return NSRect(x: f.midX - 27, y: f.maxY - m.topInset - 6 - 16, width: 54, height: 20)
        }
        let inTitle = { (r: NSRect) -> NSRect in NSRect(x: r.midX - 18, y: r.midY - 9, width: 36, height: 18) }
        m.settingsMoving = true
        if !on {
            // 1. what is open closes (as it always closes), with the pill kept out
            let wasOpen = m.open != nil || m.soundOpen || m.page != .root
            chrome.holdPill()
            if wasOpen { m.collapse() }
            m.settlePillSettings(false)   // (the menu bar has its "설정" from now: it finds its place meanwhile)
            var tries = 0
            let fly = { [weak self] in
                guard let self else { return }
                // 2. the two buttons leave the pill; the drop takes them up to "설정"
                let from = m.iconsFrame.width > 4 && m.pillShown ? onScreen(m.iconsFrame.insetBy(dx: -3, dy: 0)) : handle()
                let title = self.menuBar.settingsTitle(on: scr).rect
                m.showIcons(false)
                PillFlight.run(from: from, to: inTitle(title)) { [weak self] in
                    // 3. the pill draws back to its handle, and 4. the menu shows itself
                    m.settingsMoving = false
                    m.collapse(hidePill: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.32 * SLOW) { [weak self] in
                        guard let self, self.mode == .phone, !m.pillSettings, NSApp.isActive else { return }
                        self.menuBar.openSettingsMenu(on: scr)
                    }
                }
            }
            // (once the panel has closed, and the new menu has its place in the menu bar: asked for until it has)
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
                tries += 1
                guard let self else { t.invalidate(); return }
                let ready = Double(tries) * 0.05 >= (wasOpen ? 0.34 * SLOW : 0.1)
                guard ready, self.menuBar.settingsTitle(on: scr).exact || tries > 20 else { return }
                t.invalidate()
                fly()
            }
        } else {
            // (where "설정" is, asked before the menu goes)
            let title = menuBar.settingsTitle(on: scr).rect
            PlainSettings.shared.close()
            w.makeKeyAndOrderFront(nil)
            m.settlePillSettings(true)
            let shown = m.pillShown
            let to = shown ? onScreen(m.blockFrame.width > 4 ? CGRect(x: m.blockFrame.maxX - 70, y: m.blockFrame.minY + 4, width: 58, height: 30) : .zero)
                           : handle()
            // 1. the drop comes down into the handle (or into the pill, if that is out)
            PillFlight.run(from: inTitle(title), to: to, fadeIn: true) { [weak self] in
                guard let self else { return }
                // 2. the pill opens, and 3. the two buttons grow back into it
                self.chrome.holdPill()
                DispatchQueue.main.asyncAfter(deadline: .now() + (shown ? 0 : 0.26 * SLOW)) { [weak self] in
                    m.showIcons(true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.3 * SLOW) { [weak self] in
                        m.settingsMoving = false
                        self?.chrome.letPillGo()
                    }
                }
            }
        }
        return true
    }

    /// Window <-> full screen (either kind): tell the chrome where the top of the picture is
    func windowModeChanged() {
        guard let w = window as? VideoWindow else { return }
        let full = w.covering || w.styleMask.contains(.fullScreen)
        chromeModel.windowed = !full
        // (macOS forgets a window's smallest size and its fixed shape when its style changes, as it does on
        // the way into and out of the borderless full screen: after one visit there the window could be
        // made any shape and far too small for the controls)
        if !full { applyShapeLock() }
        chromeModel.topInset = w.covering ? (w.screen?.safeAreaInsets.top ?? 0) : 0
        chromeModel.notchSideWidth = w.covering ? (w.screen?.auxiliaryTopLeftArea?.width ?? 0) : 0
        chrome.reset()
    }
    // macOS full screen: no menu bar sliding down over our own controls
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        [.fullScreen, .hideMenuBar, .hideDock]
    }
    func windowDidEnterFullScreen(_ n: Notification) { windowModeChanged() }
    func windowDidExitFullScreen(_ n: Notification) {
        (window as? VideoWindow)?.hideSystemTitleBar()
        windowModeChanged()
        if let next = afterFullScreen, !hideAfterFullScreen {
            afterFullScreen = nil
            next()
            return
        }
        afterFullScreen = nil
        if hideAfterFullScreen {   // left for the first screen while in full screen
            hideAfterFullScreen = false
            if mode != .phone { window.orderOut(nil) }
            return
        }
        if let w = window as? VideoWindow, w.pendingCovering {
            w.pendingCovering = false
            if let scr = w.screen, w.wantsCovering(on: scr) { w.toggleFullScreen(nil) }
        }
    }

    /// The picture's shape (16:9 until it is known)
    private var pictureShape: NSSize {
        if let v = view, v.streamSize.width > 0, v.streamSize.height > 0 { return v.streamSize }
        if let c = lastConfig, c.width > 0, c.height > 0 { return NSSize(width: c.width, height: c.height) }
        return NSSize(width: 16, height: 9)
    }
    /// "창 비율 고정" (the control centre): the window can only be resized in the picture's shape, or freely
    /// (bars beside the picture then)
    private func applyShapeLock() {
        guard let w = window else { return }
        if chromeModel.lockShape { w.contentAspectRatio = pictureShape }
        else { w.contentResizeIncrements = NSSize(width: 1, height: 1) }   // (takes the fixed shape off)
        // never smaller than the pill and a panel under it need (set here: it is lost together with the shape)
        let shape = pictureShape, minW = AppDelegate.windowMin.width
        let minH = chromeModel.lockShape ? max(AppDelegate.windowMin.height, (minW * shape.height / shape.width).rounded(.up)) : AppDelegate.windowMin.height
        w.contentMinSize = chromeModel.lockShape ? NSSize(width: max(minW, (minH * shape.width / shape.height).rounded(.up)), height: minH)
                                                 : AppDelegate.windowMin
    }
    /// The narrowest and lowest the stream's window gets: the pill and the widest page (the phone app's
    /// settings, 560 wide) fit in it, and what is taller than it scrolls
    static let windowMin = NSSize(width: 600, height: 360)
    /// The green button's menu: the window goes to a half of its screen, fills it, or to its middle. With
    /// "창 비율 고정" on it keeps the picture's shape there (as large as fits, against the side it was sent to).
    private func tile(_ t: WindowTile) {
        guard let w = window as? VideoWindow, !w.covering, !w.coverMoving, !w.styleMask.contains(.fullScreen),
              let scr = w.screen ?? NSScreen.main else { return }
        if t == .fullScreen { w.toggleFullScreen(nil); return }
        let v = scr.visibleFrame
        var box = v
        switch t {
        case .left: box = NSRect(x: v.minX, y: v.minY, width: (v.width / 2).rounded(), height: v.height)
        case .right: box = NSRect(x: v.minX + (v.width / 2).rounded(), y: v.minY, width: v.width - (v.width / 2).rounded(), height: v.height)
        case .top: box = NSRect(x: v.minX, y: v.minY + (v.height / 2).rounded(), width: v.width, height: v.height - (v.height / 2).rounded())
        case .bottom: box = NSRect(x: v.minX, y: v.minY, width: v.width, height: (v.height / 2).rounded())
        case .center: box = NSRect(x: (v.midX - w.frame.width / 2).rounded(), y: (v.midY - w.frame.height / 2).rounded(),
                                   width: w.frame.width, height: w.frame.height)
        case .fill, .fullScreen: break
        }
        var target = box
        if chromeModel.lockShape, t != .center {
            let shape = pictureShape
            target = GlassStage.fit(shape.width / shape.height, in: box)
            switch t {
            case .left: target.origin.x = box.minX
            case .right: target.origin.x = box.maxX - target.width
            case .top: target.origin.y = box.maxY - target.height
            case .bottom: target.origin.y = box.minY
            default: break
            }
        }
        let least = w.contentMinSize
        if target.width < least.width || target.height < least.height {
            let k = max(least.width / target.width, least.height / target.height)
            target.size = NSSize(width: (target.width * k).rounded(), height: (target.height * k).rounded())
            if target.maxY > v.maxY { target.origin.y = v.maxY - target.height }
        }
        if GlassStage.reduced { w.setFrame(target, display: true) } else { FrameSpring.run(w, to: target, response: 0.45, damping: 0.86) {} }
    }

    /// The shape is fixed and the window is not in it (the picture's shape changed): it takes the shape,
    /// around the same middle, no larger than it was
    private func refitToShape() {
        guard chromeModel.lockShape, let w = window as? VideoWindow, w.isVisible, !w.covering, !w.coverMoving,
              !w.styleMask.contains(.fullScreen), stage == nil, (lastConfig?.split ?? 0) == 0 else { return }
        let shape = pictureShape
        var target = GlassStage.fit(shape.width / shape.height, in: w.frame)
        let least = w.contentMinSize
        if target.width < least.width || target.height < least.height {
            let k = max(least.width / target.width, least.height / target.height)
            target = NSRect(x: target.midX - target.width * k / 2, y: target.midY - target.height * k / 2,
                            width: target.width * k, height: target.height * k)
        }
        guard abs(target.width - w.frame.width) > 2 || abs(target.height - w.frame.height) > 2 else { return }
        if GlassStage.reduced { w.setFrame(target, display: true) } else { FrameSpring.run(w, to: target, response: 0.45, damping: 0.86) {} }
    }
    /// The switch was turned. On, with bars beside the picture: the bars are glass for a moment and draw in
    /// until the window is just the picture. Off: nothing to be seen (the window can now take any shape).
    private func shapeLockChanged(_ on: Bool) {
        applyShapeLock()
        guard on, let w = window as? VideoWindow, w.isVisible, !w.covering, !w.styleMask.contains(.fullScreen),
              stage == nil else { return }
        let shape = pictureShape
        let target = GlassStage.fit(shape.width / shape.height, in: w.frame)
        guard abs(target.width - w.frame.width) > 2 || abs(target.height - w.frame.height) > 2 else { return }
        if GlassStage.reduced { w.setFrame(target, display: true); return }
        let s = GlassStage(frame: w.frame)
        s.show(under: w)
        w.setFrame(target, display: true)
        FrameSpring.run(s, to: target, response: 0.5, damping: 0.8) { s.leave(0.2) }
    }

    /// First picture after launch: window = 2/3 of the screen width, shaped like the stream
    func applyInitialSize(_ w: Int, _ h: Int) {
        guard let win = window as? VideoWindow, !win.covering, !win.styleMask.contains(.fullScreen),
              let scr = win.screen ?? NSScreen.main else { return }
        let vf = scr.visibleFrame
        var cw = scr.frame.width * 2 / 3
        var ch = cw * CGFloat(h) / CGFloat(w)
        if ch > vf.height * 0.9 { ch = vf.height * 0.9; cw = ch * CGFloat(w) / CGFloat(h) }
        var f = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: cw.rounded(), height: ch.rounded()))
        f.origin = NSPoint(x: vf.midX - f.width / 2, y: vf.midY - f.height / 2)
        win.setFrame(f, display: true, animate: false)
    }
    /// Fresh phone stats (older than 3 s counts as missing)
    var freshPhone: PhoneStats? {
        guard let p = phone, Date().timeIntervalSince(p.time) < 3 else { return nil }
        return p
    }
    func updateTitle() {
        // Shown in Mission Control: the name only, plus the way out while controlling the PC
        window.title = input.captured ? T("Soras   ·   Ctrl+Opt 조작 해제") : "Soras"
    }
}

// MARK: - Where it starts (net/boot.c calls this when the library is loaded, before Moonlight's main())

private var core: AppDelegate?

@_cdecl("selucid_boot")
public func selucid_boot() {
    // One language for the whole app (lang.swift): with nothing picked yet it follows the Mac. Moonlight's
    // side reads the same "appLanguage" and sets its own "AppleLanguages" from it once it starts.
    let prefs = UserDefaults.standard
    FnKeyMode.recover()
    if prefs.string(forKey: "appLanguage") == nil {
        prefs.set("System", forKey: "appLanguage")
    }
    let nc = NotificationCenter.default
    // Moonlight's app delegate opens its main window as soon as the app has launched: held back before that
    nc.addObserver(forName: NSApplication.willFinishLaunchingNotification, object: nil, queue: nil) { _ in
        MoonlightSide.shared.holdMainWindow()
    }
    nc.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: nil) { _ in
        // after Moonlight's own launch work (it puts its menu items in then), whichever of us was told first
        DispatchQueue.main.async {
            guard core == nil else { return }
            let c = AppDelegate()
            core = c
            c.start()
            AnimationProbe.startIfAsked()
        }
    }
}

/// A look at what keeps the screen being drawn while nothing seems to move (GPU in use, the app itself idle):
/// every few seconds, the layers of this app's windows that have an animation running, written to
/// ~/Library/Logs/Selucid-animations.log. Off unless asked for:
///   defaults write app.selucid selucid.debug.animations -bool true    (and start Selucid again)
enum AnimationProbe {
    private static var timer: Timer?
    private static var hidden: [NSView] = []
    private static var hiddenFor = ""
    /// To find which part of a window costs the GPU: the views whose class name contains the text in
    ///   defaults write app.selucid selucid.debug.hide "<text>"
    /// are hidden (and shown again when the text changes)
    private static func hideAsked() {
        let want = UserDefaults.standard.string(forKey: "selucid.debug.hide") ?? ""
        guard want != hiddenFor else { return }
        hiddenFor = want
        for v in hidden { v.isHidden = false }
        hidden = []
        guard !want.isEmpty else { return }
        func walk(_ v: NSView) {
            if NSStringFromClass(type(of: v)).contains(want), !v.isHidden { v.isHidden = true; hidden.append(v); return }
            for s in v.subviews { walk(s) }
        }
        for w in NSApp.windows where w.isVisible { if let f = w.contentView?.superview { walk(f) } }
    }
    /// The views of every showing window, once, to ~/Library/Logs/Selucid-views.log (to pick what to hide):
    ///   defaults write app.selucid selucid.debug.tree -bool true
    private static func treeIfAsked() {
        guard UserDefaults.standard.bool(forKey: "selucid.debug.tree") else { return }
        UserDefaults.standard.set(false, forKey: "selucid.debug.tree")
        var out = ""
        func walk(_ v: NSView, _ depth: Int) {
            let l = v.layer
            let extra = [l?.filters?.isEmpty == false ? "filters" : nil, l?.backgroundFilters?.isEmpty == false ? "backgroundFilters" : nil,
                         l?.mask != nil ? "mask" : nil, l?.shadowOpacity ?? 0 > 0 ? "shadow" : nil, v.isHidden ? "HIDDEN" : nil,
                         l.map { String(describing: type(of: $0)) }].compactMap { $0 }.joined(separator: " ")
            out += String(repeating: "  ", count: depth) + NSStringFromClass(type(of: v)) + " \(v.frame.integral) " + extra + "\n"
            if depth < 14 { for s in v.subviews { walk(s, depth + 1) } }
        }
        for w in NSApp.windows where w.isVisible {
            out += "window \(w.title) \(w.frame) opaque=\(w.isOpaque)\n"
            if let f = w.contentView?.superview { walk(f, 1) }
        }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Selucid-views.log")
        try? out.write(to: url, atomically: true, encoding: .utf8)
    }
    static func startIfAsked() {
        guard UserDefaults.standard.bool(forKey: "selucid.debug.animations"), timer == nil else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Selucid-animations.log")
        try? "".write(to: url, atomically: true, encoding: .utf8)
        let t = Timer(timeInterval: 3, repeats: true) { _ in
            hideAsked()
            treeIfAsked()
            var out = "--- \(Date())\n"
            for w in NSApp.windows where w.isVisible {
                guard let root = w.contentView?.superview?.layer ?? w.contentView?.layer else { continue }
                out += "window \(w.title) \(w.frame)\n"
                func walk(_ l: CALayer, _ depth: Int, _ path: String) {
                    let name = String(describing: type(of: l))
                    let owner = (l.delegate as AnyObject?).map { String(describing: type(of: $0)) } ?? "-"
                    let here = path + "/" + (owner == "-" ? name : owner)
                    if let keys = l.animationKeys(), !keys.isEmpty {
                        let kinds = keys.map { k -> String in
                            guard let a = l.animation(forKey: k) else { return k }
                            let path = (a as? CAPropertyAnimation)?.keyPath ?? "?"
                            return "\(k)[\(type(of: a)) \(path) repeat=\(a.repeatCount) dur=\(a.duration)]"
                        }
                        let f = l.convert(l.bounds, to: root)
                        out += "  \(here) frame=\(f.integral) hidden=\(l.isHidden) :: \(kinds.joined(separator: ", "))\n"
                    }
                    for s in l.sublayers ?? [] { walk(s, depth + 1, depth < 40 ? here : path) }
                }
                walk(root, 0, "")
            }
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(out.data(using: .utf8)!); try? h.close() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
