#!/usr/bin/env bash
#
# Archive ListenArc and upload it to App Store Connect.
#
#   scripts/release.sh                 # archive, export, upload
#   scripts/release.sh --no-upload     # archive and export an .ipa only
#   scripts/release.sh --version 1.1   # override the marketing version
#
# Versioning
# ----------
# CFBundleVersion accepts only digits and periods (max 18 characters), so a
# git hash cannot go in it — App Store Connect rejects the build outright.
# Instead:
#
#   CFBundleVersion         20260824.1655   UTC date and time, always increasing
#   CFBundleShortVersionString  1.0         marketing version
#   ListenArcGitCommit      0de2059         custom key, shown in Settings
#
# So a build still identifies as "1.0 (20260824.1655)" with 0de2059 attached,
# which is the same information in a form Apple accepts.
#
# Authentication
# --------------
# Uses an App Store Connect API key. Set these, or pass nothing and the script
# will tell you what is missing:
#
#   ASC_KEY_ID      e.g. 2X9R4HXF34
#   ASC_ISSUER_ID   e.g. 57246542-96fe-1a63-e053-0824d011072a
#   ASC_KEY_PATH    path to AuthKey_<KEY_ID>.p8
#
# Create one at App Store Connect → Users and Access → Integrations → App Store
# Connect API, with the "App Manager" role.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$REPO_ROOT/app"
PROJECT="$APP_DIR/ListenArc.xcodeproj"
SCHEME="ListenArc"
BUILD_DIR="$APP_DIR/.build-release"
ARCHIVE="$BUILD_DIR/ListenArc.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"

MARKETING_VERSION="1.0"
UPLOAD=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-upload) UPLOAD=0; shift ;;
    --version) MARKETING_VERSION="${2:?--version needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option '$1' (try --help)" >&2; exit 2 ;;
  esac
done

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
fail() { printf '\033[31merror:\033[0m %s\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------- preflight

command -v xcodegen >/dev/null || fail "xcodegen not found (brew install xcodegen)"
[[ -d "$APP_DIR" ]] || fail "app directory missing at $APP_DIR"

COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
BUILD_NUMBER="$(date -u +%Y%m%d.%H%M)"

if ! git -C "$REPO_ROOT" diff --quiet HEAD -- "$APP_DIR"; then
  echo "warning: uncommitted changes under app/ — $COMMIT will not describe this build"
fi

if [[ $UPLOAD -eq 1 ]]; then
  : "${ASC_KEY_ID:?set ASC_KEY_ID (App Store Connect API key id)}"
  : "${ASC_ISSUER_ID:?set ASC_ISSUER_ID (App Store Connect issuer id)}"
  : "${ASC_KEY_PATH:?set ASC_KEY_PATH (path to AuthKey_<id>.p8)}"
  [[ -f "$ASC_KEY_PATH" ]] || fail "no API key file at $ASC_KEY_PATH"
fi

echo "version      $MARKETING_VERSION"
echo "build        $BUILD_NUMBER"
echo "commit       $COMMIT"
echo "upload       $([[ $UPLOAD -eq 1 ]] && echo yes || echo 'no (--no-upload)')"

# ------------------------------------------------------------------ archive

step "Generating project"
( cd "$APP_DIR" && xcodegen generate >/dev/null )

step "Archiving"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates \
  MARKETING_VERSION="$MARKETING_VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  LISTENARC_GIT_COMMIT="$COMMIT" \
  | grep -E '^(.*(error|warning):|\*\* )' || true

[[ -d "$ARCHIVE" ]] || fail "archive was not produced"

# Confirm what actually landed in the bundle rather than trusting the flags.
PLIST="$ARCHIVE/Products/Applications/ListenArc.app/Info.plist"
echo "archived as $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST") \
($(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$PLIST")) \
commit $(/usr/libexec/PlistBuddy -c 'Print ListenArcGitCommit' "$PLIST")"

# ------------------------------------------------------------------- export

step "Exporting"
OPTIONS="$BUILD_DIR/ExportOptions.plist"
DESTINATION=$([[ $UPLOAD -eq 1 ]] && echo upload || echo export)
cat > "$OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$DESTINATION</string>
  <key>teamID</key><string>DDVFBD62K8</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST

EXPORT_ARGS=(
  -exportArchive
  -archivePath "$ARCHIVE"
  -exportOptionsPlist "$OPTIONS"
  -exportPath "$EXPORT_DIR"
  -allowProvisioningUpdates
)
if [[ $UPLOAD -eq 1 ]]; then
  EXPORT_ARGS+=(
    -authenticationKeyPath "$ASC_KEY_PATH"
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  )
fi

xcodebuild "${EXPORT_ARGS[@]}" | grep -E '^(.*(error|warning):|\*\* |Upload)' || true

if [[ $UPLOAD -eq 1 ]]; then
  step "Uploaded"
  echo "$MARKETING_VERSION ($BUILD_NUMBER) — commit $COMMIT"
  echo "Processing takes a few minutes; watch App Store Connect → TestFlight."
else
  step "Exported"
  echo "$EXPORT_DIR"
fi
