#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -parse-as-library Sources/Paneport/{Endpoint,Catalog,RemoteKeys,ScreenSharing}.swift Tests/Basic.swift -o .build/basic-tests
.build/basic-tests
swiftc -parse-as-library -D DESKTOP_GEOMETRY_TESTS Sources/Paneport/DesktopView.swift Tests/DesktopGeometry.swift -o .build/desktop-tests
.build/desktop-tests
bash Tests/SessionModes.sh
node --check Resources/Chrome.js
node Tests/Controller.js
swiftc -parse-as-library Sources/Paneport/PeerIdentity.swift Tests/Identity.swift -o .build/identity-tests
.build/identity-tests
swiftc -parse-as-library Sources/Paneport/{DeviceCenter,Endpoint,PeerIdentity,PeerLink}.swift Tests/Devices.swift -o .build/device-tests
.build/device-tests
bash Tests/HostService.sh
bash Host/build.sh
if [[ -d .build/Paneport.app ]]; then
    codesign --verify --deep --strict .build/Paneport.app
    test -f .build/Paneport.app/Contents/Resources/Chrome.js
    test -f .build/Paneport.app/Contents/Resources/AppIcon.icns
    plutil -lint .build/Paneport.app/Contents/Info.plist
fi
