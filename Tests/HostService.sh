#!/bin/bash
# The fake controller only exchanges synthetic JSON. Loopback TLS only. No Chrome or TCC calls.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage=$(mktemp -d .build/host-test.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
cp Tests/HostService.js "$stage/Chrome.js"
swiftc -parse-as-library Sources/Paneport/{Catalog,PeerIdentity,PeerLink,HostService}.swift \
    Tests/HostServiceTests.swift -o "$stage/check"
"$stage/check"
swiftc -parse-as-library Sources/Paneport/{Catalog,PeerIdentity,PeerLink,HostService,Endpoint,DeviceCenter,Chrome,Thumbnails}.swift \
    Tests/PairedChrome.swift -o "$stage/integration"
"$stage/integration"
