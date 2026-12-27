#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
app=".build/Paneport Window Trial.app"
mkdir -p "$app/Contents/MacOS"
swiftc -parse-as-library -D PANEPORT_WINDOW_TRIAL Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,LocalRecords,PeerIdentity,PeerLink,WindowInventory,NativeWindows,HostService,DirectInput}.swift Tests/NativeBackground/{TrialTarget,TrialMarker,Trial}.swift -o "$app/Contents/MacOS/Trial"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Paneport Window Trial</string>
<key>CFBundleIdentifier</key><string>io.paneport.windowtrial</string>
<key>CFBundleExecutable</key><string>Trial</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
