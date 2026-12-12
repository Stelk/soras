# USB proof

Milestone 1 of Soras for iPhone: can a stock iPhone carry a 120 Hz, video-shaped stream to the Mac over USB?

A small iPhone app listens on loopback ports 27300 and 27302, as the real app will. `usbproof` on the Mac
reaches them through macOS's `usbmuxd`, then measures throughput and latency. The data is random filler,
framed like Soras video, with a key frame five times the normal size every 240 frames.

`usbproof run` checks that it holds the bitrate with 95% of frames under 5 ms.

Measured on an iPhone 13 Pro Max (USB 2.0), 10 minutes each, 2026-12-12: 80 Mbps passes (95% within 3.6 ms);
150 Mbps holds the bitrate but misses the latency target (5.5 ms).

## Run it

1. Open `SorasUSBProof.xcodeproj` in Xcode 16 or later. Under **Signing & Capabilities**, choose your team.
   To keep it out of git, put `DEVELOPMENT_TEAM = <your team ID>` in `Local.xcconfig` instead.
   Run `./build.sh && build/usbproof make-clip` first: the app carries the recorded clip.
2. Select the iPhone and press Run. The first time, iOS asks you to turn on Developer Mode and trust the developer.
3. Choose **Speed test** in the app and keep it on screen. Then on the Mac:

```bash
./build.sh && build/usbproof run
```

Options: `--mbps 80`, `--fps 60`, `--seconds 3600`.

A frame's latency runs from when it was due on the iPhone to when its last byte reached the Mac, so time spent
waiting behind a slow link counts. It does not include the PC, the network or decoding.

## Play a clip in Soras

With **Clip for Soras** chosen, the app acts as a phone with one computer, "Recorded clip", on the three Soras
ports. Open Soras on the Mac, connect, and start it. The app shows the keys and clicks that Soras sends.

`build/usbproof clip-phone` does the same from the Mac on ports 37300 to 37302; make Soras use them with
`defaults write app.selucid testPortBase -int 37300`.

## Test without an iPhone

```bash
build/usbproof sender & build/usbproof run --local --seconds 10; kill %1
```

`tests/fake_usbmuxd.py` stands in for `usbmuxd` too; `FAKE_MBPS=100` slows its link down.
