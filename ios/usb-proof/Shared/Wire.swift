// Wire format and socket helpers shared by the iPhone sender and the Mac reader.
//
// Video port (27300, as in Soras). The Mac first sends a request:
//   [u32 BE bitrate kbps][u32 BE frames per second]
// then the phone sends Soras-framed units until the Mac disconnects:
//   [u32 BE payload length][u8 flags, bit0 = key frame][payload]
//   payload = [u64 BE frame number][u64 BE time the frame was due, phone clock, ns][filler]
// Echo port (27302): the Mac sends 8 bytes, the phone answers with the same 8 bytes + [u64 BE phone clock, ns].

import Foundation

enum Wire {
    static let videoPort: UInt16 = 27300
    static let echoPort: UInt16 = 27302
    static let stampBytes = 16
    static let keyFrameEvery = 240
    static let keyFrameScale = 5

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    static func put<T: FixedWidthInteger>(_ v: T, into b: inout [UInt8], at o: Int) {
        let n = MemoryLayout<T>.size
        for i in 0..<n { b[o + i] = UInt8(truncatingIfNeeded: v >> T((n - 1 - i) * 8)) }
    }

    static func get<T: FixedWidthInteger>(_ t: T.Type, from b: [UInt8], at o: Int) -> T {
        var v: T = 0
        for i in 0..<MemoryLayout<T>.size { v = (v << 8) | T(truncatingIfNeeded: b[o + i]) }
        return v
    }

    static func readFully(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n)
        return readFully(fd, n, into: &buf) ? buf : nil
    }

    static func readFully(_ fd: Int32, _ n: Int, into buf: inout [UInt8]) -> Bool {
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { return false }
            got += r
        }
        return true
    }

    static func writeFully(_ fd: Int32, _ buf: [UInt8], count: Int? = nil) -> Bool {
        let n = count ?? buf.count
        var sent = 0
        while sent < n {
            let r = buf.withUnsafeBytes { send(fd, $0.baseAddress! + sent, n - sent, 0) }
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { return false }
            sent += r
        }
        return true
    }

    static func tune(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))   // no effect on a Unix socket
    }

    static func loopback(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }
}
