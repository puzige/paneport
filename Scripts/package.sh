#!/bin/bash
# Both Macs use the very same build. The image contains no device state.
set -euo pipefail
cd -P "$(dirname "$0")/.."
app=.build/Paneport.app
codesign --verify --deep --strict "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
name="Paneport-$version-arm64"
stage=$(mktemp -d .build/distribution.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image"
ditto --noextattr --noqtn "$app" "$stage/image/Paneport.app"
ln -s /Applications "$stage/image/Applications"
codesign --verify --deep --strict "$stage/image/Paneport.app"
ditto -c -k --keepParent "$stage/image/Paneport.app" "$stage/$name.zip"
hdiutil create -quiet -fs HFS+ -volname Paneport -format UDZO -srcfolder "$stage/image" "$stage/$name.dmg"
hdiutil verify -quiet "$stage/$name.dmg"
mv "$stage/$name.dmg" "$stage/$name.zip" .build/
(cd .build && shasum -a 256 "$name.dmg" "$name.zip" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
