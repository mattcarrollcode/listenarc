#!/bin/zsh

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_PATH="$ROOT_DIR/app/ListenArc.xcodeproj"
SPEC_PATH="$ROOT_DIR/app/project.yml"
SCHEME="ListenArc"
BUNDLE_ID="app.listenarc"
DERIVED_DATA_PATH="${LISTENARC_DERIVED_DATA:-/private/tmp/listenarc-device-derived}"
DEVICE_ID="${1:-${LISTENARC_DEVICE_ID:-}}"

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        print -u2 "Missing required command: $1"
        exit 1
    fi
}

detect_device_id() {
    local devices
    devices="$(xcrun devicectl list devices --timeout 10 2>/dev/null || true)"
    print -r -- "$devices" | awk '
        tolower($0) ~ /connected|available \(paired\)/ {
            for (i = 1; i <= NF; i++) {
                if (length($i) == 36 && $i ~ /-/) {
                    print $i
                    exit
                }
            }
        }
    '
}

require_command xcodebuild
require_command xcrun
require_command xcodegen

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

# The same source-derived build number a release gets. A device build is the
# one most likely to be sitting on a phone next to a build from a different
# working tree, so "which of these two is which" has to be answerable in
# Settings rather than by remembering.
eval "$("$ROOT_DIR/scripts/build-number.sh")"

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
    DEVELOPMENT_TEAM=DDVFBD62K8 \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    LISTENARC_GIT_COMMIT="$COMMIT" \
    LISTENARC_SOURCE_HASH="$SOURCE_HASH" \
    build

APP_PATH="$DERIVED_DATA_PATH/Build/Products/Debug-iphoneos/ListenArc.app"
if [[ ! -d "$APP_PATH" ]]; then
    print -u2 "Build completed without producing $APP_PATH"
    exit 1
fi

print "Installing ListenArc on $DEVICE_ID"
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"
print "ListenArc installed successfully ($BUNDLE_ID)"
