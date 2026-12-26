#!/bin/bash
# Build locally. Only --install copies files to the logged-in user's home.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --install ) ]]; then
    echo 'Usage: bash Host/build.sh [--install]' >&2
    exit 2
fi
stage="$PWD/.build/LoomRetina"
app="$stage/Paneport Host.app"
dest="$HOME/Library/Application Support/LoomRetina"
if [[ $# -eq 1 && ( -e "$dest" || -L "$dest" ) ]]; then
    echo "Existing host directory left untouched: $dest" >&2
    exit 1
fi
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
flags=(-Wall -Wextra -O2 -mmacosx-version-min=15.0)
xcrun clang "${flags[@]}" -fobjc-arc -fblocks Host.m Video.m \
    -framework Cocoa -framework ScreenCaptureKit -framework CoreMedia \
    -framework CoreVideo -framework VideoToolbox -framework ImageIO \
    -o "$app/Contents/MacOS/PaneportHost"
xcrun clang "${flags[@]}" cli.c -o "$stage/capture"
cp "$stage/capture" "$stage/stream"
plutil -lint "$app/Contents/Info.plist"
for executable in "$app" "$stage/capture" "$stage/stream"; do
    codesign --force --sign "${PANEPORT_SIGN_IDENTITY:--}" "$executable"
    codesign --verify --strict "$executable"
done
echo "Built $stage"
if [[ $# -eq 1 ]]; then
    mkdir -p "$(dirname "$dest")"
    mkdir -m 700 "$dest"
    # Only copy the application and clients. Never copy sockets or lock files.
    ditto "$app" "$dest/Paneport Host.app"
    cp "$stage/capture" "$stage/stream" "$dest/"
    echo "Installed $dest"
    echo 'Open Paneport Host on this Mac to grant Screen Recording access.'
fi
