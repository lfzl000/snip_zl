#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
VERSION="${EXT_VERSION:-0.2.1}"
BASE_DOWNLOAD_URL="${BASE_DOWNLOAD_URL:-}"
DOWNLOAD_PREFIX="${BASE_DOWNLOAD_URL:+${BASE_DOWNLOAD_URL%/}/}"

resolve_sign_identity() {
    if [[ -n "${SIGN_IDENTITY:-}" ]]; then
        echo "$SIGN_IDENTITY"
        return
    fi

    local identities
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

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
echo "==> Using extension signing identity: $SIGN_IDENTITY"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

echo "==> Building on-demand extension helpers ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG" --product snipzl-ocr-helper
swift build -c "$CONFIG" --product snipzl-translate-helper

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
OUT_DIR="$ROOT_DIR/build/extensions"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

build_asset() {
    local name="$1"
    cp "$BIN_DIR/$name" "$OUT_DIR/$name"
    chmod +x "$OUT_DIR/$name"
    if [[ "$CONFIG" == "release" ]]; then
        strip -x "$OUT_DIR/$name" 2>/dev/null || true
    fi
    codesign --force --sign "$SIGN_IDENTITY" "$OUT_DIR/$name"
}

build_asset "snipzl-ocr-helper"
build_asset "snipzl-translate-helper"

OCR_SHA="$(shasum -a 256 "$OUT_DIR/snipzl-ocr-helper" | awk '{print $1}')"
OCR_SIZE="$(stat -f%z "$OUT_DIR/snipzl-ocr-helper")"

TRANS_SHA="$(shasum -a 256 "$OUT_DIR/snipzl-translate-helper" | awk '{print $1}')"
TRANS_SIZE="$(stat -f%z "$OUT_DIR/snipzl-translate-helper")"

PUBLISHED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

cat > "$OUT_DIR/extensions-manifest.json" <<EOF
{
  "schemaVersion": 1,
  "publishedAt": "$PUBLISHED_AT",
  "modules": [
    {
      "id": "com.snipzl.ext.ocr",
      "version": "$VERSION",
      "minAppVersion": "0.1.0",
      "downloadURL": "${DOWNLOAD_PREFIX}snipzl-ocr-helper",
      "sizeBytes": $OCR_SIZE,
      "sha256": "$OCR_SHA",
      "executableName": "snipzl-ocr-helper"
    },
    {
      "id": "com.snipzl.ext.translate",
      "version": "$VERSION",
      "minAppVersion": "0.1.0",
      "downloadURL": "${DOWNLOAD_PREFIX}snipzl-translate-helper",
      "sizeBytes": $TRANS_SIZE,
      "sha256": "$TRANS_SHA",
      "executableName": "snipzl-translate-helper"
    }
  ]
}
EOF

echo "==> Extension artifacts ready in $OUT_DIR:"
ls -lh "$OUT_DIR"
