// How Soras reaches a port of the phone's Soras app over USB.
//
//   iPhone:   macOS's own usbmuxd. A connection to the port becomes the socket itself, so no port is
//             opened on this Mac and the readers use the socket as they use any other.
//   Android:  adb forward, then 127.0.0.1 (unchanged; the forwarding is done by the callers).
//
// An iPhone is tried first. If none is there, or Soras is not open on it, the Android way is used, so an
// iPhone that only charges from this Mac does not get in the way of an Android phone.
// iOS lets nothing be started, woken or quit from the Mac: those parts of PhoneWatch do nothing then.

import Combine
import Darwin
import Foundation

struct IPhoneDevice: Equatable {
    let id: Int
    let speed: Int   // bits per second
    /// As the first screen shows an Android phone's cable
    var cable: String { speed >= 5_000_000_000 ? "USB 3 · \(speed / 1_000_000_000) Gbps" : speed > 0 ? "USB 2.0 · \(speed / 1_000_000) Mbps" : "" }
}

/// The iPhone on the cable, for the screens that show how the phone is connected
final class IPhoneOnCable: ObservableObject {
    static let shared = IPhoneOnCable()
    @Published private(set) var device: IPhoneDevice?

    /// Asks usbmuxd. Not for the main thread.
    func look() {
        let d = Usbmux.devices().first
        DispatchQueue.main.async { if self.device != d { self.device = d } }
    }
}

enum PhoneTransport {
    private static let lock = NSLock()
    private static var iPhoneAnswered = false

    /// The Soras app last reached was on an iPhone
    static var onIPhone: Bool { lock.withLock { iPhoneAnswered } }

    /// A socket to this port of the phone's Soras app, or -1. Not for the main thread.
    static func open(_ port: UInt16) -> Int32 {
        if !TEST_PORTS {
            for d in Usbmux.devices() {
                let fd = Usbmux.connect(d, port: port)
                if fd >= 0 { lock.withLock { iPhoneAnswered = true }; return fd }
            }
        }
        // (no iPhone, or Soras is not open on it: an Android phone plugged in since gets its adb forward again)
        lock.withLock { iPhoneAnswered = false }
        return local(port)
    }

    private static func local(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        tune(fd)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc != 0 { close(fd); return -1 }
        return fd
    }

    fileprivate static func tune(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))   // (no effect on usbmuxd's socket)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }
}

/// The little of usbmuxd's protocol that is needed. Each message: four little-endian u32 (length with this
/// header, version 1, type 8 = property list, a number of our own), then an XML property list.
enum Usbmux {
    private static let path = "/var/run/usbmuxd"

    static func devices() -> [IPhoneDevice] {
        let fd = open()
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        let list = ask(fd, ["MessageType": "ListDevices"])?["DeviceList"] as? [[String: Any]] ?? []
        return list.compactMap {
            // (an iPhone known over Wi-Fi is in the list too: only the cable counts)
            guard let p = $0["Properties"] as? [String: Any], p["ConnectionType"] as? String == "USB",
                  let id = p["DeviceID"] as? Int else { return nil }
            return IPhoneDevice(id: id, speed: p["ConnectionSpeed"] as? Int ?? 0)
        }
    }

    /// -1 when the port is not open there (Soras is not on the iPhone's screen)
    static func connect(_ device: IPhoneDevice, port: UInt16) -> Int32 {
        let fd = open()
        guard fd >= 0 else { return -1 }
        let answer = ask(fd, ["MessageType": "Connect", "DeviceID": device.id, "PortNumber": Int(port.bigEndian)])
        guard answer?["Number"] as? Int == 0 else { close(fd); return -1 }
        wait(fd, seconds: 0)   // from here on the socket is the port's; how long to wait is its reader's affair
        return fd
    }

    private static func open() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        PhoneTransport.tune(fd)
        wait(fd, seconds: 3)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 { close(fd); return -1 }
        return fd
    }

    private static func wait(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func ask(_ fd: Int32, _ message: [String: Any]) -> [String: Any]? {
        var m = message
        m["ClientVersionString"] = "soras"
        m["ProgName"] = "Soras"
        guard let body = try? PropertyListSerialization.data(fromPropertyList: m, format: .xml, options: 0) else { return nil }
        var out = Data()
        for v in [UInt32(16 + body.count), 1, 8, 1] { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        out.append(body)
        var sent = 0
        while sent < out.count {
            let r = out.withUnsafeBytes { send(fd, $0.baseAddress! + sent, out.count - sent, 0) }
            if r <= 0 { return nil }
            sent += r
        }
        guard let head = read(fd, 16) else { return nil }
        let length = Int(head[0]) | Int(head[1]) << 8 | Int(head[2]) << 16 | Int(head[3]) << 24
        guard length > 16, length <= 1 << 20, let reply = read(fd, length - 16) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(reply), format: nil)) as? [String: Any]
    }

    private static func read(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n); var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }
}
