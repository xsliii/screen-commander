#!/usr/bin/env bash
# Baut eine Release-Version von "Screen Commander.app" für eine Ziel-Architektur.
#
#   scripts/build-app.sh intel      -> dist/intel/Screen Commander.app      (x86_64)
#   scripts/build-app.sh arm        -> dist/arm/Screen Commander.app        (arm64)
#   scripts/build-app.sh universal  -> dist/universal/Screen Commander.app  (arm64 + x86_64)
#
# Signiert wird wie beim normalen Build über Configs/Signing.xcconfig (ad-hoc oder lokale Identität).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${1:-intel}"

case "$TARGET" in
    intel)     ARCHS="x86_64" ;;
    arm)       ARCHS="arm64" ;;
    universal) ARCHS="arm64 x86_64" ;;
    *) echo "Unbekanntes Ziel: $TARGET (intel | arm | universal)" >&2; exit 1 ;;
esac

cd "$ROOT"
command -v xcodegen >/dev/null && xcodegen generate --quiet

DERIVED="$ROOT/build/release-$TARGET"
OUT="$ROOT/dist/$TARGET"

xcodebuild -project ScreenCommander.xcodeproj -scheme ScreenCommander -configuration Release \
    -derivedDataPath "$DERIVED" \
    -destination "generic/platform=macOS" \
    ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO \
    build 2>&1 | grep -E "error:|warning: .*deprecated|BUILD (SUCCEEDED|FAILED)" || true

PRODUCTS="$DERIVED/Build/Products/Release"
[[ -d "$PRODUCTS/Screen Commander.app" ]] || { echo "Build fehlgeschlagen." >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"
ditto "$PRODUCTS/Screen Commander.app" "$OUT/Screen Commander.app"
cp "$PRODUCTS/sccli" "$OUT/sccli"
(cd "$OUT" && ditto -c -k --keepParent "Screen Commander.app" "Screen Commander-$TARGET.zip")

echo
echo "Architekturen:"
lipo -archs "$OUT/Screen Commander.app/Contents/MacOS/Screen Commander"
lipo -archs "$OUT/sccli"
echo "Ausgabe: $OUT"
