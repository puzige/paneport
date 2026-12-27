#!/bin/bash
# Build and test without launching, installing or changing a shared host.
set -euo pipefail
cd "$(dirname "$0")/.."
bash Scripts/build.sh
bash Scripts/verify-preview.sh
bash Scripts/test.sh
bash Tests/PickerSmoke.sh
git diff --check
echo 'Use the verified .build/Paneport.app on both machines. No installation performed.'
