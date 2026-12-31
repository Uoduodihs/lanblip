#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Lanblip"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

UNIVERSAL=0
MAKE_DMG=0

for arg in "$@"; do
    case "$arg" in
        --universal)
            UNIVERSAL=1
            ;;
        --dmg)
            MAKE_DMG=1
            ;;
        -h|--help)
            echo "Usage: ./build.sh [--universal] [--dmg]"
            echo "  --universal   Build arm64 + x86_64 universal binary"
            echo "  --dmg         Package Lanblip.app into a distributable .dmg"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Resources/Info.plist")"

cd "$ROOT_DIR"

if [[ "$UNIVERSAL" -eq 1 ]]; then
    echo "Building $APP_NAME v$VERSION (release, universal arm64 + x86_64)..."
    swift build -c release --arch arm64 --arch x86_64
    BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/$APP_NAME"
    ARCH_LABEL="universal"
else
    ARCH_LABEL="$(uname -m)"
    echo "Building $APP_NAME v$VERSION (release, $ARCH_LABEL)..."
    swift build -c release
    BIN_PATH="$(swift build -c release --show-bin-path)/$APP_NAME"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Prefer a stable local signing identity (keeps macOS TCC screen-recording permission across rebuilds)
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Lanblip Dev"'; then
        SIGN_IDENTITY="Lanblip Dev"
    else
        SIGN_IDENTITY="-"
    fi
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "Signing with ad-hoc identity (set CODESIGN_IDENTITY or create a 'Lanblip Dev' cert for stable TCC)"
    codesign --force --deep --sign - "$APP_BUNDLE"
elif [[ "$SIGN_IDENTITY" == Developer\ ID* ]]; then
    echo "Signing with Developer ID (Hardened Runtime): $SIGN_IDENTITY"
    codesign --force --deep --options runtime --entitlements "$ROOT_DIR/Resources/Lanblip.entitlements" --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
    echo "Signing with identity: $SIGN_IDENTITY"
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

echo "Built: $APP_BUNDLE"
du -sh "$APP_BUNDLE"

if [[ "$MAKE_DMG" -eq 1 ]]; then
    DMG_STAGING="$BUILD_DIR/dmg-staging"
    DMG_PATH="$BUILD_DIR/${APP_NAME}-${VERSION}-${ARCH_LABEL}.dmg"
    rm -rf "$DMG_STAGING" "$DMG_PATH"
    mkdir -p "$DMG_STAGING"
    cp -R "$APP_BUNDLE" "$DMG_STAGING/$APP_NAME.app"
    ln -s /Applications "$DMG_STAGING/Applications"

    echo "Packaging DMG: $DMG_PATH"
    hdiutil create \
        -volname "$APP_NAME $VERSION" \
        -srcfolder "$DMG_STAGING" \
        -ov \
        -format UDZO \
        "$DMG_PATH" >/dev/null
    rm -rf "$DMG_STAGING"
    echo "Created: $DMG_PATH"
    du -sh "$DMG_PATH"
fi
