// Records a test clip with the Mac's hardware HEVC encoder: a sweeping bar, a bouncing ball and the frame number.

import AppKit
import VideoToolbox

enum MakeClip {
    static func run(to file: URL, width: Int, height: Int, fps: Int, seconds: Int, mbps: Int) throws {
        func check(_ s: OSStatus, _ what: String) throws { if s != noErr { throw MuxError(description: "\(what) failed (\(s))") } }
        var made: VTCompressionSession?
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                             encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
                                             imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                             compressionSessionOut: &made), "creating the encoder")
        let session = made!
        let count = fps * seconds
        for (k, v) in [(kVTCompressionPropertyKey_AllowFrameReordering, false as CFTypeRef), (kVTCompressionPropertyKey_RealTime, false as CFTypeRef),
                       (kVTCompressionPropertyKey_AverageBitRate, mbps * 1_000_000 as CFTypeRef), (kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFTypeRef),
                       (kVTCompressionPropertyKey_MaxKeyFrameInterval, count as CFTypeRef),
                       (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
                       (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
                       (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)] {
            try check(VTSessionSetProperty(session, key: k, value: v), "setting \(k)")
        }
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: width,
                                           kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)
        var frames = [[UInt8]](repeating: [], count: count)
        var problem: String?
        let lock = NSLock()
        let w = CGFloat(width), h = CGFloat(height)
        // film grain, from another place in the same noise for every frame, so the clip needs a game-like bitrate
        let side = 1024
        var grain = [UInt8](repeating: 0, count: side * side)
        arc4random_buf(&grain, grain.count)
        let noise = CGContext(data: &grain, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!
        for n in 0..<count {
            try autoreleasepool {
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &pb)
                guard let pb else { throw MuxError(description: "no picture buffer") }
                CVPixelBufferLockBaseAddress(pb, [])
                let c = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.itur_709)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                let t = CGFloat(n) / CGFloat(count)   // everything returns to its start, so the loop has no jump
                c.setFillColor(CGColor(red: 0.06, green: 0.08, blue: 0.14, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
                for i in 0..<48 {   // a drifting colour grid
                    let x = (CGFloat(i) / 48 + t).truncatingRemainder(dividingBy: 1) * (w + w / 48) - w / 48
                    c.setFillColor(NSColor(hue: CGFloat(i) / 48, saturation: 0.6, brightness: 0.55, alpha: 1).cgColor)
                    c.fill(CGRect(x: x, y: 0, width: w / 60, height: h * 0.25))
                }
                c.saveGState()
                c.clip(to: CGRect(x: 0, y: h * 0.25, width: w, height: h * 0.5))
                c.setAlpha(0.10); c.interpolationQuality = .none
                c.draw(noise, in: CGRect(x: -CGFloat((n * 397) % side), y: -CGFloat((n * 211) % side), width: CGFloat(side), height: CGFloat(side)), byTiling: true)
                c.restoreGState()
                c.setFillColor(.white); c.fill(CGRect(x: t * w, y: h * 0.25, width: 12, height: h * 0.75))
                let r = h * 0.07
                c.setFillColor(NSColor.systemOrange.cgColor)
                c.fillEllipse(in: CGRect(x: w / 2 + cos(t * 2 * .pi) * w * 0.35 - r, y: h * 0.62 + sin(t * 4 * .pi) * h * 0.22 - r, width: 2 * r, height: 2 * r))
                c.setStrokeColor(.white); c.setLineWidth(4); c.stroke(CGRect(x: 2, y: 2, width: w - 4, height: h - 4))   // all four edges must show
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
                let font = NSFont.monospacedDigitSystemFont(ofSize: h * 0.09, weight: .bold)
                NSAttributedString(string: String(format: "Soras iPhone clip  %03d", n), attributes: [.font: font, .foregroundColor: NSColor.white])
                    .draw(at: NSPoint(x: w * 0.05, y: h * 0.85))
                NSAttributedString(string: "\(width) × \(height)  \(fps) Hz  HEVC", attributes: [.font: NSFont.systemFont(ofSize: h * 0.04), .foregroundColor: NSColor.lightGray])
                    .draw(at: NSPoint(x: w * 0.05, y: h * 0.79))
                NSGraphicsContext.restoreGraphicsState()
                CVPixelBufferUnlockBaseAddress(pb, [])
                try check(VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(n), timescale: CMTimeScale(fps)),
                                                          duration: .invalid, frameProperties: n == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                                                          infoFlagsOut: nil) { status, _, sample in
                    let units = status == noErr ? sample.flatMap(units) : nil
                    lock.withLock { if let units { frames[n] = units } else { problem = "frame \(n) was not encoded (\(status))" } }
                }, "encoding")
            }
        }
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "finishing")
        if let problem { throw MuxError(description: problem) }
        try Clip(width: width, height: height, fps: fps, frames: frames).write(to: file)
        let bytes = frames.reduce(0) { $0 + $1.count }
        print(String(format: "%d frames, %.1f MB, %.1f Mbps, largest frame %d KB", count, Double(bytes) / 1e6, Double(bytes) * 8 / Double(seconds) / 1e6, frames.map(\.count).max()! / 1000))
    }

    /// One encoded picture as Soras units: the encoder's length-prefixed NAL units become Annex B
    private static func units(_ sample: CMSampleBuffer) -> [UInt8]? {
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
        let key = info?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        func unit(_ annexB: [UInt8]) -> [UInt8] {
            var head = [UInt8](repeating: 0, count: 5)
            Wire.put(UInt32(annexB.count), into: &head, at: 0)
            head[4] = (key ? 1 : 0) | 2 << 1   // HEVC
            return head + annexB
        }
        let code: [UInt8] = [0, 0, 0, 1]
        var out: [UInt8] = []
        if key {
            for i in 0..<3 {   // VPS, SPS, PPS
                var p: UnsafePointer<UInt8>?, n = 0
                guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                                                                         parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p else { return nil }
                out += unit(code + Array(UnsafeBufferPointer(start: p, count: n)))
            }
        }
        var data = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count, destination: &data) == noErr else { return nil }
        var picture: [UInt8] = [], at = 0
        while at + 4 <= data.count {
            let n = Int(Wire.get(UInt32.self, from: data, at: at))
            guard at + 4 + n <= data.count else { return nil }
            picture += code + data[(at + 4)..<(at + 4 + n)]
            at += 4 + n
        }
        return out + unit(picture)
    }
}
