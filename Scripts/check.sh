#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"
WORK="${TWIN_BUILD_ROOT:-$ROOT/.work/build}"
export PYTHONDONTWRITEBYTECODE=1
mkdir -p "$WORK"
swift --version
node --version
plutil -lint Resources/Info.plist
for script in Scripts/*.sh Extensions/build.sh; do bash -n "$script"; done
swift test --scratch-path "$WORK" --disable-automatic-resolution -Xswiftc -warnings-as-errors
swift build --scratch-path "$WORK" --disable-automatic-resolution -c release -Xswiftc -warnings-as-errors
node --test Extensions/tests/*.test.mjs
python3 Scripts/release-test.py
python3 -I -B Scripts/zen-package-test.py
python3 -I -B Scripts/zen-amo-test.py
python3 -I -B Scripts/sign-test.py
python3 -I -B Scripts/smoke-test.py
