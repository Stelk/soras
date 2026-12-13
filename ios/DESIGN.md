# Soras for iPhone: design document

Last updated Dec 12, 2026

## Summary

Soras for iPhone receives a PC game stream on the iPhone and passes the compressed video over USB to the MacBook Pro, which decodes and shows it. The phone never re-encodes the picture, so quality is what the PC sent.

**Status:** milestones 1 to 4 are met, and the app works over Wi-Fi and over 5G with a VPN. Milestone 5, daily use, is in progress: recovery is built, and the one-hour tests are still to run.

Soras 1.0.1 already did this with an [Android phone app](https://github.com/Maroso0321/soras-android). The design keeps the Mac app and its phone protocol, and adds two parts:

- **A new iPhone app**, forked from [moonlight-ios](https://github.com/moonlight-stream/moonlight-ios), that speaks the same three-port protocol as the Android app.
- **A new USB transport in the Mac app** that reaches the iPhone through macOS's own `usbmuxd` service, where Android uses `adb`.

The main limit is iOS itself: the iPhone app must stay open and unlocked for the whole session, and the Mac cannot wake or open it.

## Goals and scope

Version 1 succeeds when the Mac shows and controls the PC at the Mac's native 3456×2234 and 120 Hz, using only the iPhone's connection.

**Goals**

- Show the PC's AV1, HEVC or H.264 video on the Mac without re-encoding.
- Use the iPhone app's own Wi-Fi or cellular data. Personal Hotspot stays off.
- Control the PC with the Mac's keyboard, mouse and gamepads.
- Browse the PCs paired on the iPhone, then start and end sessions, from the Mac.
- Keep the Mac app's Android code in place. It is not tested, because no Android phone is available.

**Not in version 1**

- Mirroring the iPhone's screen. Soras uses scrcpy for that, which is Android only.
- A wireless link between iPhone and Mac.
- Streaming while the iPhone is locked or another app is in front.
- Distribution to other people, including the App Store. This build is for personal use.
- Sunshine hosts. Soras supports only [Apollo](https://github.com/ClassicOldSong/Apollo), whose virtual display can match the Mac's screen.

### Target devices

| Device | Target | What it means for the design |
| --- | --- | --- |
| iPhone | iPhone 13 Pro Max, A15 | Lightning at USB 2.0, 480 Mbps raw. No AV1 hardware decoder, which pass-through does not need |
| Mac | 16-inch MacBook Pro, M5 Max | Decodes AV1 in hardware, which Soras requires an M3 or later for. Needs macOS 26 or later |
| PC | Windows with Apollo and its virtual display driver | Creates a display at the exact size and rate the iPhone requests |

## Architecture

The iPhone is a relay: it runs the Moonlight client and hands each received unit to the Mac over a USB tunnel.

```mermaid
flowchart TB
    PC["<b>Windows PC: Apollo</b><br/>Virtual display at 3456×2234, 120 Hz<br/>Encodes AV1, HEVC or H.264"]
    subgraph phone["iPhone: Soras app (new)"]
        Core["<b>Moonlight core</b><br/>Pairing and PC discovery<br/>Receives the stream"]
        Taps["<b>Three taps on loopback</b><br/>27300 video, still compressed<br/>27301 audio, decoded PCM<br/>27302 input and control"]
        Screen["<b>Session screen</b><br/>Keeps the iPhone awake<br/>Black while the Mac is linked"]
    end
    subgraph mac["MacBook Pro: Soras app"]
        Transport["<b>Phone transport (new)</b><br/>usbmuxd for iPhone, adb for Android"]
        Video["<b>Video receiver</b><br/>Hardware decode"]
        Audio["<b>Audio receiver</b><br/>Plays the PCM samples"]
        Input["<b>Input sender</b><br/>Keys, mouse, pads, commands"]
    end
    PC <-->|"Wi-Fi or cellular, with a VPN when away from home"| Core
    Core <--> Taps
    Taps <-->|"Lightning cable, through macOS usbmuxd"| Transport
    Transport --> Video
    Transport --> Audio
    Transport <--> Input
```

### iPhone app

The app ([`app`](app)) is moonlight-ios with Soras's changes kept as a patch. It keeps Moonlight's pairing, discovery, launch and stream code, and puts the taps where it would decode.

- **Video:** a tap replaces `VideoDecoderRenderer` and forwards each unit as it arrives. The stock renderer pulls frames on a display link tied to the phone's screen, which would add waiting time.
- **Codec choice:** stock moonlight-ios offers AV1 only if the phone can decode it. Soras uses what the Mac reports in message 18 instead; otherwise the A15 would never be offered AV1.
- **Audio:** Opus is decoded to PCM on the iPhone, then sent to the Mac in place of the iPhone's speaker.
- **Apollo extras:** the `virtualDisplay` launch option and the `actions/clipboard` endpoint, which moonlight-ios lacks. Apollo must allow this iPhone to launch apps and to read and set the clipboard; without that it answers with error 401.
- **Session screen:** the idle timer is off, and the screen turns black after 20 seconds without a touch while the Mac is linked.

### Mac app

`PhoneTransport` has one main job: open a phone port and return a connected socket. It tries an iPhone first, then Android.

- **iPhone:** ask `usbmuxd` for a connection to the port. The returned socket is the tunnel, so the current readers can use it directly.
- **Android:** run `adb forward` and connect to `127.0.0.1`, exactly as now.
- **Call sites:** video, audio and input all open their ports through it.
- **Phone control:** waking, opening and quitting the phone app, and reading its version, are `adb` shell commands. On iPhone the Mac shows an instruction instead, such as "Open Soras on your iPhone".

### Decisions

| Decision | Chosen | Alternative and why not |
| --- | --- | --- |
| iPhone base | Fork moonlight-ios | A new client on moonlight-common-c: more work for pairing and discovery, with the same GPLv3 terms |
| USB link | `usbmuxd` directly | Bundling `iproxy`: another process and another copy of every byte. Network over USB: needs Personal Hotspot |
| Protocol | Reuse the Android one | A new protocol: two formats to maintain in the Mac app |
| Code location | `ios/` folder in the Soras repo | A separate repo, as Android has: protocol changes would span two repos |

## Session flow and protocol

The iPhone app implements the existing Android protocol byte for byte, so the Mac's decoding, input and menus need no iPhone-specific version.

### Starting a session

1. The user opens Soras on the unlocked iPhone and plugs it into the Mac. On first use, they tap **Trust** on the iPhone.
2. The Mac sees the iPhone through `usbmuxd` and opens port 27302.
3. The iPhone sends its current settings (message 4). The Mac replies with its abilities, including AV1 (message 18).
4. The user chooses Connect with Soras on Your Phone. The Mac asks for the PC list (message 13) and shows the PCs paired on the iPhone.
5. The user picks an app. The iPhone launches it on Apollo at the saved resolution, rate and bitrate.
6. The Mac connects to video and audio. The iPhone asks Apollo for a key frame, and the picture starts there.
7. Ending the session on the Mac (message 12) stops the stream and quits the app on the PC.

### Ports

The iPhone listens on all three ports, on loopback only. If a second connection arrives, the newest one wins. Framing integers are big endian.

| Port | Carries | Format |
| --- | --- | --- |
| 27300 | Video, iPhone to Mac | Length (u32), flags (u8), then the compressed unit. Flag bit 0 = key frame; bits 1–2 = codec (0 AV1, 1 H.264, 2 HEVC) |
| 27301 | Audio, iPhone to Mac | `MOONAUD1`, sample rate (u32), channels (u32), then length-prefixed 16-bit little-endian PCM |
| 27302 | Input and control, both ways | Message type (u8), then a body fixed by type |

For H.264 and HEVC, parameter sets travel as separate units before the key frame's picture, each flagged as a key frame.

### Control messages

| Messages | Purpose | Status on iPhone |
| --- | --- | --- |
| 1–7, 14 | Keyboard, mouse, scroll, gamepads, pointer position | Works. Gamepads tested only with simulated input |
| 1, 2 (to Mac) | Gamepad rumble | Built, never tested |
| 3, 4, 10 (to Mac) | Statistics, current settings, PC latency | Full |
| 8 | Change resolution, rate, bitrate or codec, then restart | Works. A new resolution or rate ends the PC session, which closes a running game; bitrate and codec only reconnect |
| 11 | Show and change phone settings from the Mac | Stream settings only |
| 12 | End the session | Full |
| 13 | List PCs and apps, fetch art, start, quit | Full |
| 15, 16 | Clipboard text, up to 16 MB | Full |
| 17 | Split-screen size | Not supported |
| 18 | What the Mac can decode | Built. AV1 itself is untested |

An unknown message type ends the connection today, so both apps must gate new messages on the flags in message 4. The iPhone should also report its platform, so the Mac shows the right help text. Message 13's PC list is JSON and can carry that field safely.

## Reliability, performance and security

### iOS limits

When the iPhone locks or another app comes forward, iOS may [suspend Soras and reclaim its sockets](https://developer.apple.com/library/prerelease/mac/technotes/tn2277/_index.html). The stream then stops. Version 1 accepts this, keeps the screen awake, and brings the stream back by itself when the user returns to Soras.

Playing audio in the background can prevent suspension, but it is fragile here because the iPhone itself plays no sound. It stays out of version 1.

**Requirement: the iPhone must not lock or close Soras by itself during a session.** Soras turns off iOS auto-lock for as long as the app is open, including while no stream is running. The screen looks off but stays on and unlocked.

The side button, switching apps or a full-screen call can still interrupt it. For long sessions, iOS Guided Access can hold the iPhone in Soras and disable the side button.

### Failure handling

The iPhone rejoins a broken stream by itself for up to 30 minutes. It only returns to a session that is still running on the PC and never starts a new one. Meanwhile the Mac keeps the last picture.

| Event | iPhone | Mac |
| --- | --- | --- |
| Cable pulled | Keeps the PC session. Pauses the stream after 2 minutes without a Mac, and resumes when the Mac is back | Reconnects when the iPhone reappears |
| iPhone locked or app switched | Stream stops. On return, reopens its ports and resumes by itself | Says to unlock the iPhone and open Soras |
| Mac falls behind on video | Clears its 12-unit queue and asks Apollo for a key frame | Waits for the key frame, then continues |
| Mac falls behind on audio | Drops old audio, keeping about 100 ms at most | Continues from the newest samples |
| Wi-Fi and cellular switch | Reconnects to the PC and resumes the running app | Keeps the last picture and shows "Reconnecting" |
| Apollo's secure port stops answering | Cannot rejoin, and shows the PC as offline. Apollo has to be restarted | Shows the PC as offline |

### Performance budget

USB 2.0 is fast enough: the iPhone 13 Pro Max held 150 Mbps for 10 minutes on December 12, 2026. At 80 Mbps, the Wi-Fi default, it also met the latency target.

- **Video:** 80 Mbps is about one sixth of the raw 480 Mbps. At 120 Hz that averages 83 KB a frame, or about 1.4 ms on the wire at the raw rate.
- **Audio:** stereo PCM at 48 kHz adds about 1.5 Mbps.
- **Added latency target:** under 5 ms at the 95th percentile, from receipt on the iPhone to receipt on the Mac.
- **Heat:** normal in short sessions so far, with the battery at 100% on the Mac's cable. The one-hour test, with no touch on the iPhone, is still to run. It must not lock or leave Soras.
- **Cellular data:** 80 Mbps uses about 36 GB an hour, and 20 Mbps about 9 GB. The setting is separate from Wi-Fi: 20 Mbps by default, adjustable from 2 to 80. Wi-Fi defaults to 80 Mbps, adjustable from 5 to 150.

**Measured over USB** with random data framed like Soras video, at 120 frames a second for 10 minutes each. Clock uncertainty is about ±0.2 ms.

| Bitrate | Median | 95% within | 99% within | Slowest | Under 5 ms at 95% |
| --- | --- | --- | --- | --- | --- |
| 80 Mbps | 3.5 ms | 3.6 ms | 3.9 ms | 12.0 ms | Yes |
| 150 Mbps | 5.2 ms | 5.5 ms | 11.1 ms | 20.9 ms | No |

At 80 Mbps, 301 of 72,001 frames took longer than one frame time, matching the number of key frames sent. The test makes those five times larger than other frames.

**Measured with a real stream** on December 12, 2026, HEVC at 3456×2234 and 120 Hz, with a moving pointer on the desktop. These were short runs; a game has not been tried.

| Connection | Bitrate limit | Round trip to the PC | Frames per second | Lost frames |
| --- | --- | --- | --- | --- |
| Home Wi-Fi | 80 Mbps | 3–5 ms | 120 for 10 seconds | 0 |
| 5G with a VPN | 20 Mbps | mostly 40–50 ms, peak 65 ms | 75–90 | 1 in about 40 seconds |

A separate speed test put the mobile network at about 28 ms of the 5G delay and the VPN route at about 15 ms.

### Security

- The three ports bind to loopback, so other devices on the network cannot reach them.
- The USB path depends on the iPhone trusting the Mac. Still to check: that an untrusted Mac is refused.
- The ports have no login, as on Android. Another app on the iPhone or the Mac could in principle connect while Soras is open. On the Mac, returning the tunnel socket directly avoids opening a local port for iPhone.
- The Moonlight pairing key can control the PC. moonlight-ios writes it to a file; Soras keeps it in the iOS Keychain.
- PC addresses, clipboard text and typed keys never go into logs.
- Away from home, the iPhone reaches the PC through a VPN. Apollo's ports, above all its settings page, stay closed on the router.

## Delivery plan

The riskiest part came first: a USB tunnel that carries 120 Hz video from a stock iPhone. Milestones 1 to 4 are met.

1. **USB proof.** A small iPhone app sends dummy data on port 27300 and the Mac reads it through `usbmuxd`. *Done when* it holds 150 Mbps for 10 minutes and the latency is measured. Met on December 12, 2026. Still to check: that an untrusted Mac is refused.
2. **Mac transport.** Add `PhoneTransport` with the `adb` and `usbmuxd` versions. *Done when* the small app can play a recorded clip in the full Soras app. Met on December 12, 2026, with an HEVC clip at 3456×2234, recorded at 120 Hz. AV1 is untested, because the Mac cannot record an AV1 clip.
3. **Picture and sound.** Fork moonlight-ios, pair with Apollo, and add the video and audio taps. *Done when* a stream started on the iPhone plays on the Mac at 3456×2234 and 120 Hz, in both AV1 and HEVC. Met for HEVC on December 12, 2026: picture and sound work, and a moving pointer held 120 frames per second for 10 seconds with no lost frames. Still to check: heavy motion, such as a game. AV1 cannot be tested with this PC for now, because Apollo reports only HEVC and H.264. Basic keyboard and mouse control, planned for milestone 4, is already in the app.
4. **Control.** Add port 27302: input, PC list, start, end and statistics. *Done when* a full session needs no touch on the iPhone after opening the app. Met on December 12, 2026: starting, ending, keyboard, mouse, clipboard text and stream settings all work from the Mac. Controllers and rumble are built but untested with a real controller, and are in the [backlog](BACKLOG.md). Split screen (message 17) is not supported on the iPhone.
5. **Daily use.** Add recovery, the black session screen and a separate cellular bitrate. *Done when* the one-hour test passes on Wi-Fi and on cellular. In progress: all three are built. On December 12, 2026 the stream came back by itself after leaving the app, pulling the cable and turning Wi-Fi off and on. Still to do: both one-hour tests, Wi-Fi dropping while Soras stays on screen, and the paid developer membership.

### Testing

- **Protocol:** record the bytes `selucid/tools/fake_phone.py` sends and check the iPhone's encoder against them in unit tests.
- **Mac without an iPhone:** keep using `fake_phone.py`, which already stands in for a phone on the three ports.
- **On the device:** USB, locking, cellular and heat need the real iPhone. The Simulator cannot cover them.
- **Each release:** pull the cable, lock the iPhone, take a call, and switch from Wi-Fi to cellular during a stream.

### Installing and licensing

- **Signing:** daily use needs a paid Apple Developer Program membership, about $99 a year, so the app is reinstalled about once a year. A free account is enough for the early milestones, but its apps [stop working after 7 days](https://developer.apple.com/support/compare-memberships/). The app is still signed with a free account, so for now it has to be reinstalled every 7 days.
- **License:** Soras, moonlight-ios and moonlight-common-c are all GPLv3. Personal use adds no source-sharing duty; giving the app to anyone else would mean offering them its source.
- **App Store:** out of scope. The Soras author cites open-source license rules as the reason for rebuilding their own iPhone version, so a later release would need a separate legal review.

## Open questions

- **One hour of use:** does the iPhone stay cool, charged and connected on Wi-Fi, and on cellular with a VPN?
- **Apollo's secure port:** it stopped answering once, around a switch from cellular back to Wi-Fi, until Apollo was restarted. Did the iPhone app cause it, and can the app avoid it?
- **Heavy motion:** does a game hold 120 frames per second at 3456×2234?
- **AV1:** untested until a PC that can encode it is available.
