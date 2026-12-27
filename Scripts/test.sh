#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -parse-as-library Sources/Paneport/{Endpoint,Catalog,RemoteKeys,ScreenSharing}.swift Tests/Basic.swift -o .build/basic-tests
.build/basic-tests
swiftc -parse-as-library Sources/Paneport/{Catalog,PopupImage}.swift Tests/PopupGeometry.swift -o .build/popup-tests
.build/popup-tests
swiftc -parse-as-library -D DESKTOP_GEOMETRY_TESTS Sources/Paneport/DesktopView.swift Tests/DesktopGeometry.swift -o .build/desktop-tests
.build/desktop-tests
bash Tests/SessionModes.sh
swiftc -parse-as-library Tests/NativeBackground/{TrialTarget,TrialTargetTests}.swift -o .build/trial-target-tests
.build/trial-target-tests
swiftc -typecheck -parse-as-library -D PANEPORT_WINDOW_TRIAL Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,LocalRecords,PeerIdentity,PeerLink,WindowInventory,NativeWindows,HostService,DirectInput}.swift \
    Tests/NativeBackground/{TrialTarget,TrialMarker,Trial}.swift
# Check the real-window harness without opening Chrome or requesting permissions.
swiftc -typecheck -parse-as-library -D HYBRID_TRIAL Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,DirectInput}.swift \
    Tests/BackgroundInput/{Probe,HybridTrial}.swift
swiftc -typecheck -parse-as-library -D HYBRID_TRIAL Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,DirectInput}.swift \
    Tests/BackgroundInput/{Probe,HoverTrial}.swift
(cd Tests/BackgroundInput && /usr/bin/python3 -B test_report.py)
swiftc -parse-as-library Sources/Paneport/{Endpoint,LocalRecords,ScreenLogins}.swift Tests/ScreenLoginTests.swift -o .build/login-tests
.build/login-tests
node --check Resources/Chrome.js
node Tests/Controller.js
swiftc -parse-as-library Sources/Paneport/{LocalRecords,PeerIdentity}.swift Tests/Identity.swift -o .build/identity-tests
.build/identity-tests
swiftc -parse-as-library Sources/Paneport/{DeviceCenter,Endpoint,LocalRecords,PeerIdentity,PeerLink}.swift Tests/Devices.swift -o .build/device-tests
.build/device-tests
bash Tests/HostService.sh
bash Host/build.sh
if [[ -d .build/Paneport.app ]]; then
    codesign --verify --deep --strict .build/Paneport.app
    test -f .build/Paneport.app/Contents/Resources/Chrome.js
    test -f .build/Paneport.app/Contents/Resources/AppIcon.icns
    plutil -lint .build/Paneport.app/Contents/Info.plist
fi
