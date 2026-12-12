// A minimal client for macOS's usbmuxd: lists USB iPhones and opens a TCP port on one of them.
// After a successful connect the same socket carries the port's bytes, so no local port is needed.

import Foundation

struct MuxError: Error, CustomStringConvertible { let description: String }

struct MuxDevice { let id: Int; let udid: String; let speed: Int }

enum Usbmux {
    static var path: String { ProcessInfo.processInfo.environment["USBPROOF_MUX_SOCKET"] ?? "/var/run/usbmuxd" }

    private static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuxError(description: "socket failed") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let p = Array(path.utf8)
        guard p.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw MuxError(description: "socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: p) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { close(fd); throw MuxError(description: "cannot reach usbmuxd: \(String(cString: strerror(errno)))") }
        Wire.tune(fd)
        return fd
    }

    /// Header: four little-endian u32 (total length, version 1, type 8 = property list, tag), then an XML plist
    private static func ask(_ fd: Int32, _ message: [String: Any]) throws -> [String: Any] {
        var m = message
        m["ClientVersionString"] = "soras-usb-proof"
        m["ProgName"] = "usbproof"
        let body = try PropertyListSerialization.data(fromPropertyList: m, format: .xml, options: 0)
        var out = [UInt8](repeating: 0, count: 16)
        for (i, v) in [UInt32(16 + body.count), 1, 8, 1].enumerated() { Wire.put(v.byteSwapped, into: &out, at: i * 4) }
        guard Wire.writeFully(fd, out + body), let head = Wire.readFully(fd, 16) else { throw MuxError(description: "usbmuxd closed the connection") }
        let length = Int(Wire.get(UInt32.self, from: head, at: 0).byteSwapped)
        guard (16...1 << 20).contains(length), let reply = Wire.readFully(fd, length - 16),
              let plist = try PropertyListSerialization.propertyList(from: Data(reply), format: nil) as? [String: Any]
        else { throw MuxError(description: "unexpected answer from usbmuxd") }
        return plist
    }

    static func devices() throws -> [MuxDevice] {
        let fd = try open()
        defer { close(fd) }
        let list = try ask(fd, ["MessageType": "ListDevices"])["DeviceList"] as? [[String: Any]] ?? []
        return list.compactMap {
            guard let p = $0["Properties"] as? [String: Any], p["ConnectionType"] as? String == "USB",
                  let id = p["DeviceID"] as? Int else { return nil }
            return MuxDevice(id: id, udid: p["SerialNumber"] as? String ?? "?", speed: p["ConnectionSpeed"] as? Int ?? 0)
        }
    }

    static func connect(_ device: MuxDevice, port: UInt16) throws -> Int32 {
        let fd = try open()
        do {
            // (the port is sent in network byte order inside the plist's integer)
            let r = try ask(fd, ["MessageType": "Connect", "DeviceID": device.id, "PortNumber": Int(port.bigEndian)])
            switch r["Number"] as? Int {
            case 0: return fd
            case 2: throw MuxError(description: "the iPhone is no longer connected")
            case 3: throw MuxError(description: "port \(port) refused: open Soras USB Proof on the iPhone and keep it on screen")
            case let n: throw MuxError(description: "usbmuxd refused port \(port) (result \(n.map(String.init) ?? "none"))")
            }
        } catch { close(fd); throw error }
    }
}
