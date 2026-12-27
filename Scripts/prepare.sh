#!/bin/bash
# Prepare the pinned engine in the private SwiftPM build directory.
set -euo pipefail
cd -P "$(dirname "$0")/.."
root="${PANEPORT_ENGINE_DIR:-$PWD/.build/engine}"
revision=3d960bc74ea3429cd0d536eddd0bdbd21dfd39e3
if [[ -z "${PANEPORT_ENGINE_DIR:-}" && ! -d "$root/core" ]]; then
    mkdir -p "$root"
    git clone --depth 1 --branch v0.1.62 https://github.com/kitknox/rootshell-vnc.git "$root/core"
fi
if [[ "$(git -C "$root/core" rev-parse HEAD)" != "$revision" ]]; then
    echo 'Unexpected engine revision. Start with a clean .build/engine directory.' >&2
    exit 1
fi
if [[ -n "${PANEPORT_ENGINE_DIR:-}" ]]; then
    # Check a trusted prebuilt engine without updating the checkout or cache.
    cmp Vendor/Package.resolved "$root/core/Package.resolved"
    git -C "$root/core" apply --reverse --check "$PWD/Vendor/swift61.patch"
    git -C "$root/core" apply --reverse --check "$PWD/Vendor/no-keychain.patch"
    exit 0
fi
if git -C "$root/core" diff --quiet HEAD; then
    git -C "$root/core" apply "$PWD/Vendor/swift61.patch"
fi
git -C "$root/core" apply --reverse --check "$PWD/Vendor/swift61.patch"
if ! git -C "$root/core" apply --reverse --check "$PWD/Vendor/no-keychain.patch" 2>/dev/null; then
    git -C "$root/core" apply "$PWD/Vendor/no-keychain.patch"
fi
python3 Scripts/state-compat.py "$root/core"
cp Vendor/Package.resolved "$root/core/"
# link.py consumes the native SwiftPM object manifest, including on CLT-only hosts.
swift build --build-system native --package-path "$root/core" --target rootshellVNC \
    --cache-path "$root/swift-cache" --scratch-path "$root/scratch" \
    --force-resolved-versions --jobs 4 \
    -Xswiftc -Xfrontend -Xswiftc -solver-expression-time-threshold=60000 \
    -Xswiftc -O -Xswiftc -file-prefix-map -Xswiftc "$root=Engine" \
    -Xcc "-ffile-prefix-map=$root=Engine" -Xcxx "-ffile-prefix-map=$root=Engine"
