#!/bin/zsh

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_PATH="$ROOT_DIR/app/ListenArc.xcodeproj"
SPEC_PATH="$ROOT_DIR/app/project.yml"
SCHEME="ListenArc"
# Team and bundle ID from app/Config (Local.xcconfig overrides).
eval "$("$(dirname "$0")/app-identity.sh")"
BUNDLE_ID="$LISTENARC_BUNDLE_ID"
DERIVED_DATA_PATH="${LISTENARC_DERIVED_DATA:-/private/tmp/listenarc-device-derived}"
DEVICE_ID="${1:-${LISTENARC_DEVICE_ID:-}}"
WATCH_DEVICE_ID="${2:-${LISTENARC_WATCH_DEVICE_ID:-}}"

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        print -u2 "Missing required command: $1"
        exit 1
    fi
}

detect_device_id() {
    local inventory
    inventory="$(mktemp)"
    xcrun devicectl list devices --timeout 10 --json-output "$inventory" >/dev/null 2>&1 || true
    python3 - "$inventory" <<'PYTHON'
import json, sys
try:
    devices = json.load(open(sys.argv[1])).get("result", {}).get("devices", [])
except (ValueError, OSError):
    devices = []
phones = [d for d in devices if d.get("hardwareProperties", {}).get("deviceType") == "iPhone"
          and d.get("connectionProperties", {}).get("tunnelState") == "connected"]
if len(phones) == 1:
    print(phones[0]["identifier"])
PYTHON
    rm -f "$inventory"
}

require_command xcodebuild
require_command xcrun
require_command xcodegen
require_command python3

# project.yml is authoritative. Regenerating on every invocation ensures a
# newly added Swift or resource file cannot be omitted by a stale project.
print "Generating $PROJECT_PATH"
xcodegen generate --spec "$SPEC_PATH" --project "$ROOT_DIR/app" --quiet

if [[ -z "$DEVICE_ID" ]]; then
    DEVICE_ID="$(detect_device_id)"
fi

if [[ -z "$DEVICE_ID" ]]; then
    print -u2 "No connected iPhone found. Connect, unlock, and trust this Mac, then retry."
    print -u2 "You can also pass a device identifier: $0 <device-id>"
    exit 2
fi

# A generic iOS build can sign its embedded Watch app with a cached profile
# that authorizes only the phone and Mac. Build for the actual Watch first so
# automatic provisioning can register it and refresh the profile.
if [[ -z "$WATCH_DEVICE_ID" ]]; then
    WATCH_DEVICE_ID="$(xcodebuild -project "$PROJECT_PATH" -scheme ListenArcWatch \
        -showdestinations 2>/dev/null | python3 -c '
import re, sys
ids = set(re.findall(r"platform:watchOS,.*?id:([^,}]+)", sys.stdin.read()))
ids = {x.strip() for x in ids if "placeholder" not in x}
if len(ids) == 1:
    print(next(iter(ids)))
')"
fi
if [[ -z "$WATCH_DEVICE_ID" ]]; then
    print -u2 "No unambiguous Apple Watch destination. Pair the Watch with the iPhone, enable Developer Mode, and let Xcode prepare it."
    print -u2 "Then pass its UDID: $0 <iphone-id> <watch-udid>, or set LISTENARC_WATCH_DEVICE_ID."
    print -u2 "The Watch must be included in its own provisioning profile; the iPhone profile alone is insufficient."
    exit 2
fi

# The same source-derived build number a release gets. A device build is the
# one most likely to be sitting on a phone next to a build from a different
# working tree, so "which of these two is which" has to be answerable in
# Settings rather than by remembering.
eval "$("$ROOT_DIR/scripts/build-number.sh")"

print "Preparing Watch provisioning for $WATCH_DEVICE_ID"
xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme ListenArcWatch \
    -configuration Debug \
    -destination "platform=watchOS,id=$WATCH_DEVICE_ID" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    LISTENARC_GIT_COMMIT="$COMMIT" \
    LISTENARC_SOURCE_HASH="$SOURCE_HASH" \
    build

print "Building $SCHEME for device $DEVICE_ID"
print "  build $BUILD_NUMBER · commit $COMMIT · source $SOURCE_HASH"
xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME" \
    -configuration Debug \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -allowProvisioningUpdates \
    CODE_SIGN_STYLE=Automatic \
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    LISTENARC_GIT_COMMIT="$COMMIT" \
    LISTENARC_SOURCE_HASH="$SOURCE_HASH" \
    build

APP_PATH="$DERIVED_DATA_PATH/Build/Products/Debug-iphoneos/ListenArc.app"
if [[ ! -d "$APP_PATH" ]]; then
    print -u2 "Build completed without producing $APP_PATH"
    exit 1
fi

python3 "$ROOT_DIR/scripts/validate_watch_bundle.py" "$APP_PATH" \
    --device --watch-udid "$WATCH_DEVICE_ID"

print "Installing ListenArc on $DEVICE_ID"
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"
print "ListenArc installed successfully ($BUNDLE_ID)"
