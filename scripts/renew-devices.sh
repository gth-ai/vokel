#!/usr/bin/env bash
set -euo pipefail

# Automatic local renewal of 7-day free Personal Team provisioning profiles for Vokel
# over local Wi-Fi / USB via Xcode + devicectl.
#
# Local machine configuration (kept outside git): ~/.config/vokel/renew.env
# Example ~/.config/vokel/renew.env:
#   DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
#   DEVICES=("0000XXXX-XXXXXXXXXXXXXXXX" "0000YYYY-YYYYYYYYYYYYYYYY")
#   MIN_DAYS_REMAINING=3

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG_FILE="${VOKEL_RENEW_CONFIG:-$HOME/.config/vokel/renew.env}"
BUNDLE_IDS=("ca.gth.vokel" "ca.gth.vokel.controls" "ca.gth.vokel.keyboard")
MIN_DAYS_REMAINING="${MIN_DAYS_REMAINING:-3}"
FORCE=0
DRY_RUN=0
CLI_DEVICES=()

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --min-days) MIN_DAYS_REMAINING="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run] [--min-days N] [DEVICE_UDID ...]"
      exit 0
      ;;
    *) CLI_DEVICES+=("$1"); shift ;;
  esac
done

if [[ ${#CLI_DEVICES[@]} -gt 0 ]]; then
  DEVICES=("${CLI_DEVICES[@]}")
fi

if [[ -n "${DEVELOPER_DIR:-}" ]]; then
  export DEVELOPER_DIR
fi

notify() {
  local title="$1"
  local body="$2"
  /usr/bin/osascript -e "display notification \"${body//\"/\\\"}\" with title \"${title//\"/\\\"}\"" >/dev/null 2>&1 || true
}

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

if [[ ${#DEVICES[@]:-0} -eq 0 ]]; then
  log "ERROR: No devices configured. Pass UDIDs or create $CONFIG_FILE."
  exit 1
fi

# Compute minimum remaining hours across matching provisioning profiles.
MIN_REMAINING_HOURS=$(python3 - "${BUNDLE_IDS[@]}" <<'PY'
import datetime, glob, os, plistlib, subprocess, sys

bundle_ids = sys.argv[1:]
profile_dirs = [
    os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
    os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles"),
]

best_exp_by_bid = {}
now = datetime.datetime.now(datetime.timezone.utc)

for d in profile_dirs:
    for path in glob.glob(os.path.join(d, "*.mobileprovision")):
        try:
            xml = subprocess.check_output(["security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL)
            plist = plistlib.loads(xml)
        except Exception:
            continue
        ent = plist.get("Entitlements", {})
        app_id = ent.get("application-identifier", "")
        exp = plist.get("ExpirationDate")
        if not exp:
            continue
        if exp.tzinfo is None:
            exp = exp.replace(tzinfo=datetime.timezone.utc)
        for bid in bundle_ids:
            if app_id.endswith("." + bid):
                prev = best_exp_by_bid.get(bid)
                if prev is None or exp > prev:
                    best_exp_by_bid[bid] = exp

if len(best_exp_by_bid) < len(bundle_ids):
    print("-1")
    sys.exit(0)

min_hours = min((exp - now).total_seconds() / 3600.0 for exp in best_exp_by_bid.values())
print(f"{min_hours:.1f}")
PY
)

THRESHOLD_HOURS=$(python3 -c "print(f'{float(${MIN_DAYS_REMAINING}) * 24.0:.1f}')")
NEEDS_RENEWAL=$(python3 -c "print(1 if float('${MIN_REMAINING_HOURS}') < float('${THRESHOLD_HOURS}') else 0)")

log "Minimum provisioning profile lifetime remaining: ${MIN_REMAINING_HOURS}h (threshold: ${THRESHOLD_HOURS}h, force=${FORCE})"

if [[ "$FORCE" -eq 0 && "$NEEDS_RENEWAL" -eq 0 ]]; then
  log "Profiles still valid. Nothing to renew."
  exit 0
fi

# Find currently reachable paired devices over local Wi-Fi or USB.
DEV_LIST="$(xcrun devicectl list devices 2>/dev/null || true)"
REACHABLE=()
for udid in "${DEVICES[@]}"; do
  if echo "$DEV_LIST" | grep -F "$udid" | grep -qiE "available|connected"; then
    REACHABLE+=("$udid")
  fi
done

if [[ ${#REACHABLE[@]} -eq 0 ]]; then
  log "No configured iPhone/iPad is currently reachable on local Wi-Fi/USB. Will retry on next cycle."
  exit 0
fi

log "Reachable devices for renewal: ${REACHABLE[*]}"

if [[ "$DRY_RUN" -eq 1 ]]; then
  log "Dry run requested: skipping xcodebuild and devicectl install."
  exit 0
fi

cd "$ROOT"
BUILD_LOG="$(mktemp -t vokel-renew-build.XXXXXX)"
trap 'rm -f "$BUILD_LOG"' EXIT

FIRST_DEVICE="${REACHABLE[0]}"
log "Building signed Release Vokel for $FIRST_DEVICE..."
if ! xcodebuild build \
  -project Vokel.xcodeproj \
  -scheme Vokel \
  -configuration Release \
  -destination "platform=iOS,id=$FIRST_DEVICE" \
  -derivedDataPath build/DerivedData \
  -allowProvisioningUpdates >"$BUILD_LOG" 2>&1; then
  if grep -q "User interaction is not allowed" "$BUILD_LOG"; then
    log "Keychain interaction required to refresh Apple Developer profile."
    notify "Vokel : renouvellement requis" "Déverrouille le Mac ou lance ⌘R dans Xcode pour renouveler le certificat 7 jours."
  else
    log "Build failed. Last lines:"
    tail -n 20 "$BUILD_LOG"
    notify "Vokel : échec du renouvellement" "Consulte ~/Library/Logs/vokel-renew.log."
  fi
  exit 1
fi

APP="$ROOT/build/DerivedData/Build/Products/Release-iphoneos/Vokel.app"
INSTALLED_COUNT=0
for udid in "${REACHABLE[@]}"; do
  log "Installing refreshed Vokel on $udid..."
  if xcrun devicectl device install app --device "$udid" "$APP" >>"$BUILD_LOG" 2>&1; then
    INSTALLED_COUNT=$((INSTALLED_COUNT + 1))
    log "Successfully renewed Vokel on $udid."
  else
    log "WARNING: Failed to install Vokel on $udid."
  fi
done

if [[ "$INSTALLED_COUNT" -gt 0 ]]; then
  notify "Vokel renouvelé (7 jours)" "Certificat et app mis à jour sans fil sur ${INSTALLED_COUNT} appareil(s)."
fi
