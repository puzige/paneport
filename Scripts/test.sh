#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -parse-as-library Sources/Paneport/{Endpoint,Chrome,RemoteKeys}.swift Tests/Basic.swift -o .build/basic-tests
.build/basic-tests
node --check Resources/Chrome.js
node Tests/Controller.js
bash Host/build.sh
if [[ -d .build/Paneport.app ]]; then
    codesign --verify --deep --strict .build/Paneport.app
    test -f .build/Paneport.app/Contents/Resources/Chrome.js
    test -f .build/Paneport.app/Contents/Resources/AppIcon.icns
    plutil -lint .build/Paneport.app/Contents/Info.plist
fi
