// A recorded clip, already cut into Soras's video units, so the phone only has to send it.
//
// File: "SORASCL1", then u32 BE width, height, frames per second, frame count; then for each frame
// [u32 BE byte count][that many bytes of Soras-framed units: u32 BE length, u8 flags, payload].
// The first frame is a key frame with its parameter sets as units of their own before the picture.

import Foundation

struct Clip {
    static let magic = Array("SORASCL1".utf8)
    let width: Int, height: Int, fps: Int
    let frames: [[UInt8]]

    init(width: Int, height: Int, fps: Int, frames: [[UInt8]]) {
        self.width = width; self.height = height; self.fps = fps; self.frames = frames
    }

    init?(file: URL) {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count > 24, Array(data.prefix(8)) == Clip.magic else { return nil }
        func u32(_ o: Int) -> Int { Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3]) }
        width = u32(8); height = u32(12); fps = u32(16)
        var list: [[UInt8]] = [], at = 24
        for _ in 0..<u32(20) {
            guard at + 4 <= data.count, at + 4 + u32(at) <= data.count else { return nil }
            let n = u32(at)
            list.append([UInt8](data[(at + 4)..<(at + 4 + n)]))
            at += 4 + n
        }
        guard !list.isEmpty, (1...1000).contains(fps) else { return nil }
        frames = list
    }

    func write(to file: URL) throws {
        var head = Clip.magic + [UInt8](repeating: 0, count: 16)
        for (i, v) in [width, height, fps, frames.count].enumerated() { Wire.put(UInt32(v), into: &head, at: 8 + i * 4) }
        var out = Data(head)
        for f in frames {
            var n = [UInt8](repeating: 0, count: 4)
            Wire.put(UInt32(f.count), into: &n, at: 0)
            out.append(contentsOf: n); out.append(contentsOf: f)
        }
        try out.write(to: file)
    }
}
