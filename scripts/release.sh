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
# The build number comes from the source, not the clock — see
# scripts/build-number.sh for why it has the shape it does.
#
#   CFBundleVersion             1284.734920118  commits.source-digest
#   CFBundleShortVersionString  1.0             marketing version
#   ListenArcGitCommit          0de2059         custom key, shown in Settings
#   ListenArcSourceHash         8efc085ad6dd    custom key, shown in Settings
#
# So a build identifies as "1.0 (1284.734920118)", and rebuilding the same
# source produces that same number rather than a new one — which is what makes
# "is this the build I tested?" answerable.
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
RUN_ID="${LISTENARC_RELEASE_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
BUILD_ROOT="${LISTENARC_RELEASE_BUILD_ROOT:-$APP_DIR/.build-release}"
mkdir -p "$BUILD_ROOT"
BUILD_DIR="$(mktemp -d "$BUILD_ROOT/$RUN_ID.XXXXXX")"
ARCHIVE="$BUILD_DIR/ListenArc.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
PLIST_BUDDY="${LISTENARC_PLIST_BUDDY:-/usr/libexec/PlistBuddy}"

MARKETING_VERSION="1.0"
UPLOAD=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-upload) UPLOAD=0; shift ;;
    --version) MARKETING_VERSION="${2:?--version needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option '$1' (try --help)" >&2; exit 2 ;;
  esac
done

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
fail() { printf '\033[31merror:\033[0m %s\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------- preflight

command -v xcodegen >/dev/null || fail "xcodegen not found (brew install xcodegen)"
[[ -d "$APP_DIR" ]] || fail "app directory missing at $APP_DIR"

eval "$("$REPO_ROOT/scripts/build-number.sh")"

# Refused, not warned. The build number's first field is the commit count, so
# two dirty builds at the same commit are ordered only by their hash — which
# can fall as easily as rise, and App Store Connect rejects a build number
# that does not increase. A clean tree is what makes the ordering a guarantee
# instead of a coin flip. It also means the commit in Settings is true.
if [[ $UPLOAD -eq 1 ]]; then
  CURRENT_BRANCH="$(git -C "$REPO_ROOT" branch --show-current)"
  RELEASE_BRANCH="${LISTENARC_RELEASE_BRANCH:-main}"
  [[ "$CURRENT_BRANCH" == "$RELEASE_BRANCH" ]] \
    || fail "uploads must be made from $RELEASE_BRANCH (currently $CURRENT_BRANCH)"
  # This exact path set is also what build-number.sh hashes. Porcelain reports
  # staged, unstaged, deleted, and untracked build inputs while allowing an
  # unrelated documentation or plan edit.
  if [[ -n "$(git -C "$REPO_ROOT" status --porcelain=v1 --untracked-files=all -- app/ListenArc app/Shared app/Widgets app/Watch app/Packages/AdDetectionCore/Package.swift app/Packages/AdDetectionCore/Sources/AdDetectionCore app/project.yml)" ]]; then
    fail "uncommitted app inputs — commit them, or use --no-upload"
  fi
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
echo "source       $SOURCE_HASH"
echo "upload       $([[ $UPLOAD -eq 1 ]] && echo yes || echo 'no (--no-upload)')"

# ------------------------------------------------------------------ archive

step "Generating project"
( cd "$APP_DIR" && xcodegen generate >/dev/null )

step "Archiving"
mkdir -p "$BUILD_DIR"
ARCHIVE_LOG="$BUILD_DIR/archive.log"
set +e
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
  LISTENARC_SOURCE_HASH="$SOURCE_HASH" 2>&1 \
  | tee "$ARCHIVE_LOG" \
  | grep -E '^(.*(error|warning):|\*\* )'
ARCHIVE_STATUS=${PIPESTATUS[0]}
set -e
if [[ $ARCHIVE_STATUS -ne 0 ]]; then
  fail "archive failed (complete log: $ARCHIVE_LOG)"
fi

[[ -d "$ARCHIVE" ]] || fail "archive was not produced"

# Confirm what actually landed in the bundle rather than trusting the flags.
PLIST="$ARCHIVE/Products/Applications/ListenArc.app/Info.plist"
[[ -f "$PLIST" ]] || fail "archive is missing ListenArc.app/Info.plist"
echo "archived as $("$PLIST_BUDDY" -c 'Print CFBundleShortVersionString' "$PLIST") \
($("$PLIST_BUDDY" -c 'Print CFBundleVersion' "$PLIST")) \
commit $("$PLIST_BUDDY" -c 'Print ListenArcGitCommit' "$PLIST") \
source $("$PLIST_BUDDY" -c 'Print ListenArcSourceHash' "$PLIST")"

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

EXPORT_LOG="$BUILD_DIR/export.log"
set +e
xcodebuild "${EXPORT_ARGS[@]}" 2>&1 \
  | tee "$EXPORT_LOG" \
  | grep -E '^(.*(error|warning):|\*\* |Upload)'
EXPORT_STATUS=${PIPESTATUS[0]}
set -e
if [[ $EXPORT_STATUS -ne 0 ]]; then
  fail "export failed (complete log: $EXPORT_LOG)"
fi

if [[ $UPLOAD -eq 1 ]]; then
  step "Uploaded"
  echo "$MARKETING_VERSION ($BUILD_NUMBER) — commit $COMMIT, source $SOURCE_HASH"
  echo "Processing takes a few minutes; watch App Store Connect → TestFlight."
else
  shopt -s nullglob
  IPA_FILES=("$EXPORT_DIR"/*.ipa)
  [[ ${#IPA_FILES[@]} -gt 0 ]] || fail "export succeeded without producing an .ipa"
  step "Exported"
  echo "$EXPORT_DIR"
fi
