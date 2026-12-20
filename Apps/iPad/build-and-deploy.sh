#!/usr/bin/env bash
set -uo pipefail

cd "$(dirname "$0")"

sweetpad build --project InkWand.xcodeproj --scheme InkWand \
  --destination 'generic/platform=iOS' --json --non-interactive \
  -- -derivedDataPath "$HOME/builds/InkWand" -allowProvisioningUpdates > build.json

if python3 -c 'import json, sys; sys.exit(0 if json.load(open("build.json")).get("ok") else 1)'; then
  app_path="$(python3 -c 'import json; print(json.load(open("build.json"))["data"]["productPath"])')"
  sweetpad device install "$app_path" \
    --device 00008101-00160DA11AF0801E --json --non-interactive

  sweetpad app launch --project InkWand.xcodeproj --scheme InkWand \
    --device-id 00008101-00160DA11AF0801E --derived-data-path "$HOME/builds/InkWand" \
    --json --non-interactive
else
  cat build.json
  exit 1
fi
