#!/bin/bash
# Build into a staging directory on the destination volume. Never replace an installed copy.
set -euo pipefail
umask 022
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"
WORK="${TWIN_BUILD_ROOT:-$ROOT/.work/build}"
DEST="${1:-$ROOT/.work/release/TwinSync.app}"
CONFIG="${CONFIGURATION:-release}"
case "$CONFIG" in debug|release) ;; *) echo 'Use debug or release' >&2; exit 2 ;; esac
case "$DEST" in /*.app) ;; *.app) DEST="$PWD/$DEST" ;; *) echo 'Output must be a new .app bundle' >&2; exit 2 ;; esac
if [[ -e "$DEST" || -L "$DEST" ]]; then
    echo "Choose an unused .app path. Existing output preserved: $DEST" >&2
    exit 1
fi
mkdir -p "$WORK" "$(dirname "$DEST")"
args=(--scratch-path "$WORK" --disable-automatic-resolution -c "$CONFIG")
if [[ "${UNIVERSAL:-0}" == 1 ]]; then args+=(--arch arm64 --arch x86_64); fi
# Only the final signing tool needs the identity, never package resolution or build hooks.
build_swift() {
    env -u MACOS_SIGNING_P12_BASE64 -u MACOS_SIGNING_PASSWORD -u SPARKLE_PRIVATE_KEY \
        -u AMO_JWT_ISSUER -u AMO_JWT_SECRET swift build "${args[@]}" "$@"
}
build_swift
BIN="$(build_swift --show-bin-path)"
OUTPUT="$(mktemp -d "$(dirname "$DEST")/.twinsync-build.XXXXXXXX")"
trap 'if [[ -d "$OUTPUT" && "$(basename "$OUTPUT")" == .twinsync-build.* ]]; then rm -rf -- "$OUTPUT"; fi' EXIT
APP="$OUTPUT/TwinSync.app"
SUPPORT="$APP/Contents/Resources"
SPARKLE="$WORK/artifacts/sparkle/Sparkle"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$SUPPORT"
for component in TwinSync TwinBridge; do
    if [[ "${UNIVERSAL:-0}" == 1 ]]; then
        architectures=" $(lipo -archs "$BIN/$component") "
        [[ "$architectures" == *" arm64 "* && "$architectures" == *" x86_64 "* ]] || { echo "Missing slice for $component" >&2; exit 1; }
    fi
    install -m 0755 "$BIN/$component" "$APP/Contents/MacOS/$component"
    if [[ "$CONFIG" == release ]]; then
        # Do not ship linker debug maps containing the builder's absolute paths.
        # SwiftPM may already have ad-hoc signed a slice. Re-sign after staging.
        executable="$APP/Contents/MacOS/$component"
        if /usr/bin/codesign --display "$executable" >/dev/null 2>&1; then
            /usr/bin/codesign --remove-signature "$executable"
        fi
        /usr/bin/strip -S "$executable"
    fi
done
install -m 0644 Resources/Info.plist "$APP/Contents/Info.plist"
# A source archive may have no .git directory. Official packages are built
# from a checkout and release.py independently checks this signed revision.
if [[ "$(git rev-parse --show-toplevel 2>/dev/null || true)" == "$ROOT" ]]; then
    REVISION="$(git rev-parse --verify HEAD 2>/dev/null || true)"
    if [[ "$REVISION" =~ ^[0-9a-f]{40}$ || "$REVISION" =~ ^[0-9a-f]{64}$ ]]; then
        plutil -insert TwinSyncSourceRevision -string "$REVISION" "$APP/Contents/Info.plist"
    fi
fi
for file in Resources/TwinSync.icns Docs/浏览器导入与导出.md CHANGELOG.md LICENSE LICENSE-MIT LICENSE-APACHE THIRD_PARTY_NOTICES.md; do
    install -m 0644 "$file" "$SUPPORT/$(basename "$file")"
done
install -m 0644 "$SPARKLE/LICENSE" "$SUPPORT/Sparkle-LICENSE.txt"
/usr/bin/ditto --norsrc --noextattr "$SPARKLE/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
bash Extensions/build.sh "$SUPPORT/Extensions"
if [[ -n "${TWIN_ZEN_XPI:-}" ]]; then
    test -f "$TWIN_ZEN_XPI" && test ! -L "$TWIN_ZEN_XPI" || { echo "Expected a signed XPI file." >&2; exit 1; }
    install -m 0644 "$TWIN_ZEN_XPI" "$SUPPORT/TwinSync-Zen.xpi"
    python3 -I -B Scripts/zen_package.py verify "$SUPPORT/TwinSync-Zen.xpi"
fi
plutil -lint "$APP/Contents/Info.plist"
if [[ "${TWIN_STAGE_ONLY:-0}" == 1 ]]; then
    echo "Staged only. Final signing and launch verification are required."
else
    python3 -I -B Scripts/sign.py "$APP"
    codesign --verify --strict --deep --verbose=2 "$APP"
fi
if [[ -e "$DEST" || -L "$DEST" ]]; then echo 'Destination appeared while building.' >&2; exit 1; fi
mv "$APP" "$DEST"
echo "$DEST"
