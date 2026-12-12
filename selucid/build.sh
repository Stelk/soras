#!/bin/bash
# Builds Selucid.app next to this script. One app, three sides:
#   - Moonlight (moonlight-macos-enhanced, built from its source with Selucid's changes: build_moonlight.sh):
#     the program itself
#   - Selucid's own side (first screen + the Android picture): the Swift files here -> libSelucidCore.dylib,
#     which the program is made to load at start (add_dylib.py). moonlight.swift is where the two meet.
#   - scrcpy: its server (the part that runs on the phone; from scrcpy's own release, fetched by
#     get_scrcpy.sh) goes into the app as it is; the part that shows the picture is Selucid's own
#     (scrcpy.swift, scrcpy_link.swift, scrcpy_mirror.swift).
# Needs Xcode (for Moonlight).
set -e
cd "$(dirname "$0")"
APP=Soras.app   # (shown as Soras; inside it is still Selucid: bundle id app.selucid, program Selucid)
VERSION=1.0.1
LIB=libSelucidCore.dylib
mkdir -p build
# Xcode installed but not usable yet (its license has not been accepted): the Command Line Tools do the job
if ! clang --version >/dev/null 2>&1 && [ -d /Library/Developer/CommandLineTools ]; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi

# 1. Selucid's side as a library.
# Settings host: rules + request cards, and the ENet network door (C++17, ENet linked statically).
# Nothing but selucid_boot is visible from outside, so this ENet and the one inside Moonlight never meet.
OBJ=$(mktemp -d)
clang++ -std=c++17 -O2 -Wall -target arm64-apple-macos26.0 -I/opt/homebrew/include \
  -c net/panel_host.cpp -o "$OBJ/panel_host.o"
clang -O2 -Wall -target arm64-apple-macos26.0 -c net/boot.c -o "$OBJ/boot.o"
printf '_selucid_boot\n' > build/exports.txt
# every text in two languages (lang.swift): each Korean text goes through T("…") and has its English
python3 tools/check_lang.py . > build/lang.log || { cat build/lang.log; echo "번역 검사 실패 (build/lang.log)"; exit 1; }
# Moonlight's texts in the other languages: checked, not required (a missing one shows in English; for now new
# texts are made in Korean only and translated later in one go). What is missing is in build/strings_<lang>.log.
for lang in ja de es zh-Hant; do
  python3 moonlight/strings_tool.py check ../moonlight-enhanced $lang > build/strings_$lang.log 2>&1 || true
done
# Liquid Glass (chrome.swift) needs macOS 26
swiftc -O -target arm64-apple-macos26.0 -emit-library -parse-as-library -module-name SelucidCore \
  -o build/$LIB main.swift input.swift panel_link.swift chrome.swift settings.swift menubar.swift launcher.swift moonlight.swift scrcpy.swift scrcpy_link.swift scrcpy_mirror.swift backdrop.swift glass_stage.swift moonlight_stream.swift theme.swift phone_browse.swift lang.swift phone_transport.swift lang_*.swift \
  -import-objc-header net/selucid_net.h "$OBJ/panel_host.o" "$OBJ/boot.o" /opt/homebrew/lib/libenet.a -lc++ \
  -framework AppKit -framework GameController -framework CoreHaptics -framework AVFoundation -framework CoreMedia -framework IOKit -framework ScreenCaptureKit -framework CoreImage \
  -Xlinker -install_name -Xlinker @executable_path/../Frameworks/$LIB \
  -Xlinker -exported_symbols_list -Xlinker build/exports.txt 2> build/swift.log \
  || { cat build/swift.log; exit 1; }
grep -v "was built for newer 'macOS' version" build/swift.log || true
rm -rf "$OBJ"

# 2. Moonlight, from its source
# (SKIP_MOONLIGHT=1: use the Moonlight that is already built, e.g. while its source is being worked on)
[ -n "${SKIP_MOONLIGHT:-}" ] || ./build_moonlight.sh
MOON=../moonlight-enhanced
SRC=$MOON/build/dd/Build/Products/Release/MoonlightEnhanced.app

# 3. The app: Moonlight's bundle under Selucid's name, loading Selucid's library
rm -rf "$APP"
cp -R "$SRC" "$APP"
BIN="$APP/Contents/MacOS/Selucid"
mv "$APP/Contents/MacOS/MoonlightEnhanced" "$BIN"
# what Moonlight's program and its file-sharing extension are allowed to do: signed in below
cp "$MOON/Moonlight.entitlements" build/app.entitlements
cp "$MOON/FileProviderExtension/FileProvider.entitlements" build/appex.entitlements
# the linker's own signature has to go before the program can be changed
codesign --remove-signature "$BIN" 2>/dev/null || true
python3 add_dylib.py "$BIN" "@executable_path/../Frameworks/$LIB"
cp build/$LIB "$APP/Contents/Frameworks/"

# App icon
TMP=$(mktemp -d)
swiftc -O -o "$TMP/make_icon" make_icon.swift -framework AppKit
"$TMP/make_icon" "$TMP/Selucid.iconset"
iconutil -c icns "$TMP/Selucid.iconset" -o "$APP/Contents/Resources/Selucid.icns"
rm -rf "$TMP"

# Bundle adb so the Android side works without Homebrew
ADB_SRC=$(readlink -f "$(command -v adb || echo /opt/homebrew/bin/adb)")
cp "$ADB_SRC" "$APP/Contents/Resources/adb"

# scrcpy: only its server, the part that adb starts on the phone (unchanged, as released). What
# shows the phone's picture is Selucid itself (scrcpy_link.swift, scrcpy_mirror.swift).
./get_scrcpy.sh
SCRCPY=../scrcpy-release
cp "$SCRCPY/scrcpy-server" "$APP/Contents/Resources/scrcpy-server"
cp "$SCRCPY/LICENSE" "$APP/Contents/Resources/scrcpy-LICENSE.txt"
# Soras's own license (GPLv3, as Moonlight's) and the list of the open source it is made of
cp ../LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp ../THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"

# Moonlight's Info.plist (permissions, game category) under Selucid's identity.
PB=/usr/libexec/PlistBuddy
PLIST="$APP/Contents/Info.plist"
setkey() { $PB -c "Set :$1 $2" "$PLIST" 2>/dev/null || $PB -c "Add :$1 string $2" "$PLIST"; }
setkey CFBundleExecutable Selucid
setkey CFBundleIdentifier app.selucid
setkey CFBundleName Soras
setkey CFBundleDisplayName Soras
setkey CFBundleIconFile Selucid
setkey CFBundleShortVersionString $VERSION
setkey CFBundleVersion $VERSION
# the phone app that goes with this one (the first screen asks for it to be updated when the phone has an older one)
PHONE_CODE=$(sed -n 's/^ *versionCode *= *\([0-9]*\).*/\1/p' "$(dirname "$0")/../artemis/app/build.gradle" 2>/dev/null | head -1)
[ -n "$PHONE_CODE" ] && setkey SorasPhoneVersionCode "$PHONE_CODE"
setkey LSMinimumSystemVersion 26.0
setkey NSHumanReadableCopyright "Soras · GPLv3 · based on Moonlight macOS Enhanced (© SkyHua and contributors)"
# the languages Selucid adds beyond Moonlight's own (en, zh-Hans, and ko which goes into Moonlight's build):
# their folders go straight into the app (Moonlight's language manager finds them there)
for lang in ja de es zh-Hant; do
  mkdir -p "$APP/Contents/Resources/$lang.lproj"
  cp moonlight/$lang.lproj/*.strings "$APP/Contents/Resources/$lang.lproj/"
done
# the app's name is also written in Moonlight's translations, which would win over the name above
for strings in "$APP"/Contents/Resources/*.lproj/InfoPlist.strings; do
  $PB -c "Delete :CFBundleName" -c "Delete :CFBundleDisplayName" "$strings" >/dev/null 2>&1 || true
done
# the icon in Moonlight's asset catalog would win over ours
$PB -c "Delete :CFBundleIconName" "$PLIST" 2>/dev/null || true
# Moonlight must not update itself: an update would put the plain Moonlight app in Selucid's place.
# Without its update key Moonlight leaves its updater off ("Check for Updates…" stays greyed out).
for key in SUPublicEDKey SUFeedURL SUEnableAutomaticChecks; do $PB -c "Delete :$key" "$PLIST" 2>/dev/null || true; done
# its file-sharing extension has to carry the app's identity in front of its own
$PB -c "Set :CFBundleIdentifier app.selucid.FileProvider" "$APP/Contents/PlugIns/RemoteFileProvider.appex/Contents/Info.plist"

# Sign from the inside out, each piece with what it was allowed before.
# With the Mac's own build certificate (a keychain of its own in ~/.selenite, never in the repository)
# the app stays the same app from one build to the next, so permissions given to it (Screen Recording)
# are kept. Without it: ad hoc, and macOS may ask again after each build.
KC="$HOME/.selenite/selucid-codesign.keychain-db"
if [ -f "$KC" ] && [ -f "$HOME/.selenite/selucid-codesign.pass" ] &&
   security unlock-keychain -p "$(cat "$HOME/.selenite/selucid-codesign.pass")" "$KC" 2>/dev/null; then
  SIGN=(--keychain "$KC" -s "Selucid Self-Signed")
else
  echo "no build certificate: signing ad hoc"
  SIGN=(-s -)
fi
sign() { codesign --force "${SIGN[@]}" "$@" >/dev/null 2>&1 || { echo "signing failed: ${*: -1}"; exit 1; }; }
sign --deep "$APP/Contents/Frameworks/Sparkle.framework"
sign "$APP/Contents/Frameworks/$LIB"
sign "$APP/Contents/Resources/adb"
sign "$APP/Contents/MacOS/moonlight-usbd"
for helper in "$APP"/Contents/Library/LaunchServices/*; do sign "$helper"; done
sign --entitlements build/appex.entitlements "$APP/Contents/PlugIns/RemoteFileProvider.appex"
sign --entitlements build/app.entitlements "$APP"
codesign -v --deep "$APP"
echo "built $APP"
