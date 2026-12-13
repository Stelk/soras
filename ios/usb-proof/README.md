# USB proof

A small test app and a Mac tool from the start of Soras for iPhone. They answered the first question: can an ordinary
iPhone carry a 120 Hz, video-shaped stream to the Mac over USB? It can, and the real app is now in [`../app`](../app).

This folder is still useful for two things:

- **Speed test:** measure a cable or an iPhone without a PC.
- **Recorded clip:** test Soras on the Mac without a PC or a stream.

`Shared/Wire.swift` and `Shared/LoopbackServer.swift` are also part of the real app, so build both after changing them.

## Results

iPhone 13 Pro Max (USB 2.0), 120 frames per second, 10 minutes each, 2026-12-12. The target was 95% of frames under 5 ms.

| Bitrate | Held the bitrate | 95% of frames within | Target met |
| --- | --- | --- | --- |
| 80 Mbps | yes | 3.6 ms | yes |
| 150 Mbps | yes | 5.5 ms | no |

That is why the real app uses 80 Mbps unless told otherwise, and 150 Mbps at most.

## Install the test app

Needs Xcode 16 or later and an iPhone with iOS 17 or later.

1. Build the Mac tool and record the clip, which the iPhone app carries:

   ```bash
   ./build.sh && build/usbproof make-clip
   ```

2. Put `DEVELOPMENT_TEAM = <your team ID>` in `Local.xcconfig`, which git ignores.
3. Open `SorasUSBProof.xcodeproj`, select the iPhone and press Run. The first time, iOS asks you to turn on Developer
   Mode and trust the developer.

The test app and the real app use the same ports, so have only one of them open.

## Speed test

Choose **Speed test** in the app and keep it on screen. Then on the Mac:

```bash
build/usbproof run --mbps 80
```

Without options it asks for 150 Mbps at 120 frames per second for 10 minutes; `--fps` and `--seconds` change the rest.
`build/usbproof list` shows the iPhone and the speed of its link.

The data is random filler, framed like Soras video, with a key frame five times the normal size every 240 frames. A
frame's latency runs from when it was due on the iPhone to when its last byte reached the Mac, so time spent waiting
behind a slow link counts. It does not include the PC, the network or decoding.

## Play the clip in Soras

With **Clip for Soras** chosen, the app acts as a phone with one computer, "Recorded clip", on Soras's three ports
(27300 to 27302). In Soras on the Mac, choose **Connect with Soras on Your Phone** and start it. The test app shows the
keys and clicks that Soras sends.

The Mac can play the phone's part as well, on ports 37300 to 37302:

```bash
defaults write app.selucid testPortBase -int 37300
build/usbproof clip-phone
```

Restart Soras after changing the ports, and put them back afterwards, or it will not find the iPhone:

```bash
defaults delete app.selucid testPortBase
```

## Test without an iPhone

The speed test over this Mac's own ports:

```bash
build/usbproof sender & build/usbproof run --local --mbps 80 --seconds 10; kill %1
```

`tests/fake_usbmuxd.py` stands in for macOS's `usbmuxd` as well, so the code that finds and reaches the iPhone is tested
too. `FAKE_MBPS=100` in front of it slows the link down:

```bash
python3 tests/fake_usbmuxd.py /tmp/fake-usbmuxd & build/usbproof sender & sleep 1
USBPROOF_MUX_SOCKET=/tmp/fake-usbmuxd build/usbproof run --mbps 80 --seconds 10; kill %1 %2
```
