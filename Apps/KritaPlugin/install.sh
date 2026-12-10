#!/usr/bin/env bash
# Links the InkWand Krita plugin into Krita's pykrita folder.
#
# Nothing is copied: the repository stays the single source of truth, so a
# `git pull` updates the plugin and only a Krita restart is needed.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
target="${XDG_DATA_HOME:-$HOME/.local/share}/krita/pykrita"

mkdir -p "$target"

ln -sfn "$here/inkwand" "$target/inkwand"
ln -sf "$here/kritapykrita_inkwand.desktop" "$target/kritapykrita_inkwand.desktop"

echo "InkWand Krita plugin linked:"
echo "  $target/inkwand"
echo "  $target/kritapykrita_inkwand.desktop"
echo
echo "Next: restart Krita, then enable 'InkWand' in"
echo "  Settings > Configure Krita > Python Plugin Manager"
echo "and restart Krita once more. The bridge listens on 127.0.0.1:${INKWAND_KRITA_BRIDGE_PORT:-24819}."
