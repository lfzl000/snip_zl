#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT_DIR/scripts/bundle.sh" release
"$ROOT_DIR/scripts/package-extensions.sh" release

STAGING_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGING_DIR"' EXIT
ditto "$ROOT_DIR/build/SnipZL.app" "$STAGING_DIR/SnipZL.app"
ditto "$ROOT_DIR/build/extensions" "$STAGING_DIR/extensions"
ditto -c -k --sequesterRsrc "$STAGING_DIR" "$ROOT_DIR/build/SnipZL.zip"
echo "==> Release archive: $ROOT_DIR/build/SnipZL.zip"
