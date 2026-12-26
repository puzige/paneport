#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "$(uname -sm)" != "Darwin arm64" ]]; then
    echo 'Paneport requires an Apple silicon Mac.' >&2
    exit 1
fi
mkdir -p .build
bash Scripts/prepare.sh
engine="$(cd "${PANEPORT_ENGINE_DIR:-$PWD/.build/engine}" && pwd -P)"

stage=$(mktemp -d .build/package.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Paneport.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/Licenses"
plutil -lint Resources/Info.plist
cp Resources/Info.plist "$app/Contents/"
cp Resources/AppIcon.icns Resources/Chrome.js "$resources/"
cp Vendor/rootshell-vnc.LICENSE "$resources/Licenses/"
for license in "$engine"/scratch/checkouts/*/{LICENSE.*,NOTICE.txt}; do
    [[ -f "$license" ]] || continue
    name=$(basename "$(dirname "$license")")
    cp "$license" "$resources/Licenses/$name-$(basename "$license")"
done
python3 Scripts/link.py "$engine" "$stage"
strip -S -x "$app/Contents/MacOS/Paneport"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
if [[ -e .build/Paneport.app ]]; then mv .build/Paneport.app "$stage/old.app"; fi
if ! mv "$app" .build/; then
    if [[ -d "$stage/old.app" ]]; then mv "$stage/old.app" .build/Paneport.app; fi
    exit 1
fi
echo "Built .build/Paneport.app"
