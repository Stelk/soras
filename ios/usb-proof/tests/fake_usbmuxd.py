#!/usr/bin/env python3
"""Stand-in for macOS's usbmuxd: one pretend iPhone whose ports are this Mac's loopback ports.
Usage: fake_usbmuxd.py <socket path>   (then run usbproof with USBPROOF_MUX_SOCKET=<socket path>)"""
import os, plistlib, socket, struct, sys, threading, time

LIMIT = float(os.environ.get("FAKE_MBPS", 0))   # slow the link down to this, 0 = no limit

def exact(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c: raise EOFError
        b += c
    return b

def pump(a, b):
    try:
        while d := a.recv(1 << 16):
            b.sendall(d)
            if LIMIT and len(d) > 64: time.sleep(len(d) * 8 / LIMIT / 1e6)
    except OSError: pass
    for s in (a, b):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass

def serve(c):
    try:
        length, version, kind, tag = struct.unpack("<4I", exact(c, 16))
        assert (version, kind) == (1, 8), (version, kind)
        m = plistlib.loads(exact(c, length - 16))
        def reply(p):
            body = plistlib.dumps(p)
            c.sendall(struct.pack("<4I", 16 + len(body), 1, 8, tag) + body)
        if m["MessageType"] == "ListDevices":
            reply({"DeviceList": [{"DeviceID": 7, "MessageType": "Attached", "Properties": {
                "ConnectionType": "USB", "DeviceID": 7, "SerialNumber": "FAKE-000001", "ConnectionSpeed": 480000000}}]})
            return c.close()
        assert m["MessageType"] == "Connect" and m["DeviceID"] == 7, m
        port = socket.ntohs(m["PortNumber"])
        try: up = socket.create_connection(("127.0.0.1", port))
        except OSError: reply({"MessageType": "Result", "Number": 3}); return c.close()
        up.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        reply({"MessageType": "Result", "Number": 0})
        threading.Thread(target=pump, args=(c, up), daemon=True).start()
        pump(up, c)
    except EOFError: c.close()

path = sys.argv[1]
if os.path.exists(path): os.unlink(path)
srv = socket.socket(socket.AF_UNIX); srv.bind(path); srv.listen(8)
print("fake usbmuxd ready", flush=True)
while True: threading.Thread(target=serve, args=(srv.accept()[0],), daemon=True).start()
