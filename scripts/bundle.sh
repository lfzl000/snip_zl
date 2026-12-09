#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"

resolve_sign_identity() {
    if [[ -n "${SIGN_IDENTITY:-}" ]]; then
        echo "$SIGN_IDENTITY"
        return
    fi

    local identities
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

    # Prefer Developer ID Application > Apple Development > any valid local codesigning cert > ad-hoc (-)
    local match
    match="$(echo "$identities" | grep -E '"Developer ID Application:' | head -n 1 | awk '{print $2}' || true)"
    if [[ -n "$match" ]]; then
        echo "$match"
        return
    fi

    match="$(echo "$identities" | grep -E '"Apple Development:' | head -n 1 | awk '{print $2}' || true)"
    if [[ -n "$match" ]]; then
        echo "$match"
        return
    fi

    match="$(echo "$identities" | grep -E '^\s*[0-9]+\)\s+[A-F0-9]{40}\s+"' | head -n 1 | awk '{print $2}' || true)"
    if [[ -n "$match" ]]; then
        echo "$match"
        return
    fi

    echo "-"
}

SIGN_IDENTITY="$(resolve_sign_identity)"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if [[ "$CONFIG" != "debug" && "$CONFIG" != "release" ]]; then
    echo "Usage: $0 [debug|release]" >&2
    exit 1
fi

echo "==> Building SnipZL ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN_PATH="$BIN_DIR/SnipZL"
APP_DIR="$ROOT_DIR/build/SnipZL.app"

if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: Built executable not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling standalone bundle at $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/SnipZL"
chmod +x "$APP_DIR/Contents/MacOS/SnipZL"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"

if [[ "$CONFIG" == "release" ]]; then
    strip -x "$APP_DIR/Contents/MacOS/SnipZL" 2>/dev/null || true
fi

echo "==> Signing bundle (identity: $SIGN_IDENTITY)..."
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
codesign -dr - "$APP_DIR" 2>&1 || true

echo "==> Linked dynamic libraries:"
otool -L "$APP_DIR/Contents/MacOS/SnipZL"

APP_SIZE_KB="$(du -sk "$APP_DIR" | awk '{print $1}')"
APP_SIZE_MB="$(awk -v kb="$APP_SIZE_KB" 'BEGIN { printf "%.2f", kb / 1024 }')"
echo "==> Done! Bundle ready: $APP_DIR (${APP_SIZE_MB} MB)"
