#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="InkWandServer"
BUNDLE_PATH=".build/bundler/apps/${APP_NAME}/${APP_NAME}.app"
DEST_APP="/Applications/${APP_NAME}.app"

echo "==> Building ${APP_NAME}.app (release, macOS)..."
swift bundler bundle -p macOS -c release

if [ ! -d "$BUNDLE_PATH" ]; then
  echo "Build finished but app bundle not found at: $BUNDLE_PATH" >&2
  exit 1
fi

echo "==> Installing to ${DEST_APP}..."
rm -rf "$DEST_APP"
cp -R "$BUNDLE_PATH" "$DEST_APP"
# Ad-hoc sign after copy (safe even if already signed; matches local-dev workflow)
codesign --force --deep --sign - "$DEST_APP" >/dev/null 2>&1 || true

echo "==> Launching ${DEST_APP}..."
pkill -x "$APP_NAME" >/dev/null 2>&1 || true
open "$DEST_APP"

echo "Done. ${APP_NAME}.app installed to /Applications and launched."
