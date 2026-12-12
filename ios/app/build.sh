#!/bin/zsh
# Builds the iPhone app and, with a device ID, installs and opens it:  ./build.sh [device ID]
# Signing: Local.xcconfig (ignored by git) holds  DEVELOPMENT_TEAM = <your team ID>
set -e
HERE=${0:A:h}; SRC=$HERE/../../moonlight-ios
[ -f $HERE/Local.xcconfig ] || { echo "put DEVELOPMENT_TEAM = <your team ID> in $HERE/Local.xcconfig"; exit 1; }
xcodebuild -project $SRC/Moonlight.xcodeproj -scheme Moonlight -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath $SRC/build/dd -xcconfig $HERE/Soras.xcconfig $EXTRA build > $SRC/build/soras.log 2>&1 \
  || { grep -E 'error:' $SRC/build/soras.log | sort -u | head; exit 1; }
APP=$SRC/build/dd/Build/Products/Release-iphoneos/Moonlight.app
echo "built $APP"
[ -z "$1" ] || { xcrun devicectl device install app --device $1 $APP | grep bundleID
  xcrun devicectl device process launch --device $1 $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' $APP/Info.plist); }
