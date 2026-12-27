#!/bin/bash
set -eu
cd "$(dirname "$0")"
root=${1:-../../.build/background-input}
name="Paneport Input Trial"
identifier=io.paneport.inputtrial
sources=(Probe.swift)
if [[ "${2:-}" == --hybrid ]]; then
    name="Paneport Hybrid Trial"
    identifier=io.paneport.hybridtrial
    sources=(-D HYBRID_TRIAL Probe.swift HybridTrial.swift ../../Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,DirectInput}.swift)
fi
app="$root/$name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -parse-as-library "${sources[@]}" -o "$app/Contents/MacOS/Trial"
cp fixture.py "$app/Contents/Resources/"
cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleExecutable</key><string>Trial</string>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
