# Soras for iPhone

[moonlight-ios](https://github.com/moonlight-stream/moonlight-ios) with Soras's changes: the iPhone receives the
PC's stream and passes it on to Soras on the Mac through the cable. It shows no picture and plays no sound itself.
The design is in [`DESIGN.md`](../DESIGN.md).

- `SorasLink.swift`: the three links to the Mac (video, sound, control)
- `SorasSettings.swift`: the settings the Mac shows and changes
- `SorasCurtain.swift`: the black screen while nobody touches the iPhone
- `moonlight-ios.patch`: the changes to Moonlight's own files, for the commit named in `setup.sh`
- `setup.sh`: gets the source and libraries into `moonlight-ios/` at the top of the repository (ignored by git)
- `build.sh [device ID]`: builds, installs and opens the app

After changing Moonlight's files, save them with `git -C moonlight-ios diff --ignore-submodules=dirty > ios/app/moonlight-ios.patch`.

The Mac's keyboard, mouse, controllers (with rumble) and clipboard text reach the PC. Resolution, frame rate, bitrate and
codec are changed from the Mac (`SorasSettings.swift`). The split screen is not on the iPhone.

A stream that breaks off is started again for up to 30 minutes (`Comeback` in `SorasLink.swift`). Without a Mac it pauses
after two minutes. The pairing key is in the iPhone's Keychain.
