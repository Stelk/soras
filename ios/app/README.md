# Soras for iPhone

[moonlight-ios](https://github.com/moonlight-stream/moonlight-ios) with Soras's changes: the iPhone receives the
PC's stream and passes it on to Soras on the Mac through the cable. It shows no picture and plays no sound itself.

- `SorasLink.swift`: the three links to the Mac (video, sound, control)
- `moonlight-ios.patch`: the changes to Moonlight's own files, for the commit named in `setup.sh`
- `setup.sh`: gets the source and libraries into `moonlight-ios/` at the top of the repository (ignored by git)
- `build.sh [device ID]`: builds, installs and opens the app

After changing Moonlight's files, save them with `git -C moonlight-ios diff > ios/app/moonlight-ios.patch`.

The stream is always 3456×2234 at 120 Hz and 80 Mbps. The codec setting decides between AV1 ("Auto"), HEVC and H.264.
The Mac's keyboard and mouse control the PC. Controllers, settings and the clipboard are not passed on yet.
