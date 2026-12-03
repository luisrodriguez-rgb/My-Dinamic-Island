#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

CONFIG="release"
INSTALL_APP=false
for arg in "$@"; do
    case "$arg" in
        --debug)
            CONFIG="debug"
            ;;
        --install)
            INSTALL_APP=true
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

echo "Building MySoundApp ($CONFIG)..."
swift build -c "$CONFIG" --product MySoundApp

BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/MySoundApp"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: Binary not found at $BIN_PATH" >&2
    exit 1
fi

ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"
if [[ ! -f "$ICON_SRC" ]]; then
    echo "Generating Resources/AppIcon.icns..."
    swift "$ROOT_DIR/scripts/generate-icon.swift"
fi

APP_DIR="$ROOT_DIR/build/MySound.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/MySoundApp"
chmod +x "$MACOS_DIR/MySoundApp"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ICON_SRC" "$RES_DIR/AppIcon.icns"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
plutil -lint "$CONTENTS_DIR/Info.plist"
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Successfully packaged: $APP_DIR"

if [[ "$INSTALL_APP" == true ]]; then
    TARGET_DIR="/Applications"
    if [[ ! -w "$TARGET_DIR" ]]; then
        TARGET_DIR="$HOME/Applications"
        mkdir -p "$TARGET_DIR"
    fi
    DEST_APP="$TARGET_DIR/MySound.app"
    rm -rf "$DEST_APP"
    ditto "$APP_DIR" "$DEST_APP"
    codesign --verify --deep --strict "$DEST_APP"
    touch "$DEST_APP"
    echo "Successfully installed: $DEST_APP"
fi
