#!/bin/bash
# Compile the production Session with inert transport and view types.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage=$(mktemp -d .build/session-test.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
sed '/^import rootshellVNC$/d' Sources/Paneport/Session.swift > "$stage/Session.swift"
swiftc -parse-as-library Sources/Paneport/{Catalog,Endpoint,HostInputRequest,InputComposer,RemoteKeys}.swift "$stage/Session.swift" \
    Tests/SessionModes.swift -o "$stage/check"
"$stage/check"
