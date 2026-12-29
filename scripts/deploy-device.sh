#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <DEVICE_UDID> [BUNDLE_ID]"
  echo "Tip: run 'xcrun devicectl list devices' to find your iPhone or iPad UDID."
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE_UDID="$1"
BUNDLE_ID="${2:-ca.gth.vokel}"

cd "$ROOT"
echo "Building Release for device $DEVICE_UDID..."
xcodebuild build \
  -project Vokel.xcodeproj \
  -scheme Vokel \
  -configuration Release \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath build/DerivedData \
  -allowProvisioningUpdates

APP="$ROOT/build/DerivedData/Build/Products/Release-iphoneos/Vokel.app"
echo "Installing Vokel on $DEVICE_UDID..."
xcrun devicectl device install app --device "$DEVICE_UDID" "$APP"
echo "Launching Vokel..."
xcrun devicectl device process launch --device "$DEVICE_UDID" "$BUNDLE_ID" || true
