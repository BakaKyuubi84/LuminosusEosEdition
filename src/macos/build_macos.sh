#!/usr/bin/env bash
# Builds Luminosus as a macOS app bundle (Apple Silicon and/or Intel) and
# packages it as a .dmg.
#
# Usage:
#   ./build_macos.sh                      # native build (arm64 on Apple Silicon)
#   ARCHS="x86_64 arm64" ./build_macos.sh # universal build (needs a universal Qt)
#
# Optional environment variables:
#   QMAKE             path to qmake of a Qt 5.15 installation
#                     (default: qmake from PATH, else Homebrew's qt@5)
#   ARCHS             architectures to build, e.g. "arm64", "x86_64" or "x86_64 arm64"
#   CODESIGN_IDENTITY Developer ID to sign with (default: ad-hoc signature "-")
#   JOBS              parallel make jobs (default: number of CPU cores)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ -z "${QMAKE:-}" ]]; then
    if command -v qmake >/dev/null 2>&1; then
        QMAKE="$(command -v qmake)"
    elif command -v brew >/dev/null 2>&1 && [[ -x "$(brew --prefix qt@5 2>/dev/null)/bin/qmake" ]]; then
        QMAKE="$(brew --prefix qt@5)/bin/qmake"
    else
        echo "error: qmake not found. Install Qt 5.15 (e.g. 'brew install qt@5') or set QMAKE." >&2
        exit 1
    fi
fi
QT_BIN_DIR="$(dirname "$QMAKE")"
MACDEPLOYQT="$QT_BIN_DIR/macdeployqt"

ARCHS="${ARCHS:-$(uname -m)}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
BUILD_DIR="$SRC_DIR/../build-macos-${ARCHS// /-}"
APP="$BUILD_DIR/luminosus.app"

echo "Qt:           $("$QMAKE" -query QT_VERSION) ($QMAKE)"
echo "Architecture: $ARCHS"
echo "Build dir:    $BUILD_DIR"

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"
"$QMAKE" "$SRC_DIR/luminosus.pro" CONFIG+=release CONFIG-=debug "LUMINOSUS_MAC_ARCHS=$ARCHS"
make -j"$JOBS"

# Bundle Qt frameworks and QML imports into the app:
rm -rf "$APP/Contents/Frameworks" "$APP/Contents/PlugIns" "$APP/Contents/Resources/qml"
"$MACDEPLOYQT" "$APP" -qmldir="$SRC_DIR/qml" -always-overwrite

# macdeployqt misses indirect @rpath dependencies of Homebrew libraries
# (e.g. libbrotlidec -> libbrotlicommon), which makes the app crash at launch
# on Macs without Homebrew. Bundle anything it left out:
python3 "$SCRIPT_DIR/bundle_dylibs.py" "$APP" "$("$QMAKE" -query QT_INSTALL_LIBS)"

# Apple Silicon refuses to run unsigned arm64 code, so the bundle is always
# signed (ad-hoc unless a Developer ID is given):
SIGN_ARGS=(--force --deep --sign "$CODESIGN_IDENTITY")
if [[ "$CODESIGN_IDENTITY" != "-" ]]; then
    SIGN_ARGS+=(--options runtime --timestamp --entitlements "$SCRIPT_DIR/Luminosus.entitlements")
fi
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"

echo "Executable architectures: $(lipo -archs "$APP/Contents/MacOS/luminosus")"

DMG="$BUILD_DIR/Luminosus-macOS-${ARCHS// /-}.dmg"
rm -f "$DMG"
hdiutil create -volname "Luminosus" -srcfolder "$APP" -ov -format UDZO "$DMG"
echo "Done: $DMG"
