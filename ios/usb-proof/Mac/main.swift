// usbproof: measures how well the iPhone-to-Mac USB tunnel carries a video-shaped stream.

import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ s: String) -> Never { fputs("usbproof: \(s)\n", stderr); exit(2) }

let usage = """
usage: usbproof list
       usbproof run [--mbps 150] [--fps 120] [--seconds 600] [--local]
       usbproof sender        run the phone's side on this Mac (for testing with --local)
       usbproof make-clip     record Phone/clip.soras, which the iPhone app plays to Soras
       usbproof clip-phone    play it from this Mac on ports 37300 to 37302 (for testing Soras)
"""

var mbps = 150, fps = 120, seconds = 600, local = false
var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(2) }
args.removeFirst()
while !args.isEmpty {
    let a = args.removeFirst()
    if a == "--local" { local = true; continue }
    guard ["--mbps", "--fps", "--seconds"].contains(a), let s = args.first, let v = Int(s), v > 0 else { fail("bad option \(a)\n\(usage)") }
    args.removeFirst()
    switch a { case "--mbps": mbps = v; case "--fps": fps = v; default: seconds = v }
}

func openPort(_ port: UInt16) throws -> Int32 {
    if !local {
        let found = try Usbmux.devices()
        guard let d = found.first else { throw MuxError(description: "no iPhone on USB (plug it in, unlock it, tap Trust)") }
        guard found.count == 1 else { throw MuxError(description: "more than one iPhone or iPad on USB; leave only one connected") }
        return try Usbmux.connect(d, port: port)
    }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    Wire.tune(fd)
    var a = Wire.loopback(port)
    let rc = withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard rc == 0 else { close(fd); throw MuxError(description: "nothing on local port \(port)") }
    return fd
}

switch command {
case "list":
    do {
        let d = try Usbmux.devices()
        if d.isEmpty { print("No iPhone on USB.") }
        for x in d { print("iPhone or iPad …\(x.udid.suffix(6)), USB link \(x.speed / 1_000_000) Mbps") }
    } catch { fail("\(error)") }
case "sender":
    let s = ProofSender()
    if let problem = s.start() { fail(problem) }
    print("sender ready")
    while true { sleep(60) }
case "make-clip":
    do { try MakeClip.run(to: URL(fileURLWithPath: "Phone/clip.soras"), width: 3456, height: 2234, fps: 120, seconds: 4, mbps: 80) } catch { fail("\(error)") }
case "clip-phone":
    guard let clip = Clip(file: URL(fileURLWithPath: "Phone/clip.soras")) else { fail("no clip: run usbproof make-clip first") }
    let phone = ClipPhone(clip: clip, portBase: 37300)
    if let problem = phone.start() { fail(problem) }
    print("clip phone ready")
    while true { sleep(1); print(phone.status) }
case "run":
    do {
        let result = try Measurement(mbps: mbps, fps: fps, seconds: seconds, open: openPort).run()
        exit(result ? 0 : 1)
    } catch { fail("\(error)") }
default:
    print(usage); exit(2)
}
