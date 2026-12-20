#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

ROOT_DIR="$(cd ../.. && pwd)"
RELEASE_DIR="$ROOT_DIR/Release-linux-x86_64"
BINARY=".build/release/InkWandServer"

echo "==> Checking Linux build prerequisites..."
missing=0
for tool in swift pkg-config; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing: $tool" >&2
        missing=1
    fi
done

# SwiftCrossUI's Linux backend needs GTK3 development headers.
if command -v pkg-config >/dev/null 2>&1 && ! pkg-config --exists gtk+-3.0; then
    echo "Missing: gtk+-3.0 development files (install gtk3 / libgtk-3-dev)" >&2
    missing=1
fi

if [ "$missing" -ne 0 ]; then
    echo "" >&2
    echo "Install prerequisites first, e.g.:" >&2
    echo "  Arch:  sudo pacman -S swift gtk3 libimobiledevice usbmuxd avahi grim" >&2
    echo "  Debian/Ubuntu: sudo apt install swift gtk-3-dev libimobiledevice6 usbmuxd avahi-daemon grim" >&2
    exit 1
fi

echo "==> Building InkWandServer (release)..."
# --product is important: without it SwiftPM also builds WinUIBackend, which
# cannot compile on Linux.
swift build -c release --product InkWandServer

if [ ! -x "$BINARY" ]; then
    echo "Build finished but binary not found at: $BINARY" >&2
    exit 1
fi

echo "==> Copying to $RELEASE_DIR..."
mkdir -p "$RELEASE_DIR"
cp "$BINARY" "$RELEASE_DIR/InkWandServer"
chmod +x "$RELEASE_DIR/InkWandServer"

echo "==> Optional runtime checks..."
if [ ! -e /dev/uinput ]; then
    echo "Warning: /dev/uinput missing. Load it with: sudo modprobe uinput" >&2
fi
if [ ! -r /dev/uinput ] || [ ! -w /dev/uinput ]; then
    echo "Warning: /dev/uinput is not writable. Add your user to the 'input' group or install a udev rule." >&2
fi
if ! command -v grim >/dev/null 2>&1 && ! command -v ffmpeg >/dev/null 2>&1; then
    echo "Warning: neither grim nor ffmpeg found — screen mirroring will not work." >&2
fi
if ! command -v iproxy >/dev/null 2>&1; then
    echo "Warning: iproxy not found — USB mode needs libimobiledevice-tools." >&2
fi
if ! command -v avahi-publish-service >/dev/null 2>&1; then
    echo "Warning: avahi-publish-service not found — Wi-Fi discovery may not work." >&2
fi

echo ""
echo "Done. Run the server with:"
echo "  $RELEASE_DIR/InkWandServer"
