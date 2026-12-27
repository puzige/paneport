#!/bin/bash
# The fake controller only exchanges synthetic JSON. Loopback TLS only. No Chrome or TCC calls.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage=$(mktemp -d .build/host-test.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
cp Tests/HostService.js "$stage/Chrome.js"
host=(Sources/Paneport/{Catalog,RemoteKeys,HostInputRequest,LocalRecords,PeerIdentity,PeerLink,WindowInventory,NativeWindows,HostService}.swift Tests/WindowInventoryTests.swift)
swiftc -parse-as-library "${host[@]}" Sources/Paneport/DirectInput.swift Tests/{HostServiceTests,HostServiceInput}.swift -o "$stage/check"
"$stage/check"
swiftc -parse-as-library "${host[@]}" Sources/Paneport/{Endpoint,DeviceCenter,Chrome,Thumbnails,PopupImage}.swift \
    Tests/PairedChrome.swift -o "$stage/integration"
"$stage/integration"
