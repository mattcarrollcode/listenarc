#!/usr/bin/env bash
#
# Archive ListenArc and upload it to App Store Connect.
#
#   scripts/release.sh                 # archive, export, upload
#   scripts/release.sh --no-upload     # archive and export an .ipa only
#   scripts/release.sh --version 1.1   # override the marketing version
#   scripts/release.sh --distribute-only 86.41184980 --version 1.0
#                                    # assign an already-uploaded build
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
# Uses an App Store Connect API key. Set these in the repo-root .env (shell
# assignments, optionally exported) or in your environment. .env values take
# precedence. Relative ASC_KEY_PATH values are resolved from the repo root.
#
#   ASC_KEY_ID      e.g. 2X9R4HXF34
#   ASC_ISSUER_ID   e.g. 57246542-96fe-1a63-e053-0824d011072a
#   ASC_KEY_PATH    path to AuthKey_<KEY_ID>.p8
#
# Create one at App Store Connect → Users and Access → Integrations → App Store
# Connect API, with the "Admin" role: exporting with only an API key signs
# with Xcode's cloud-managed distribution certificate, which lesser roles
# cannot use ("Cloud signing permission error"). This is the default mode and
# needs no interactive sign-in. Alternatively, set ASC_AUTH_MODE=xcode-account
# to sign and upload with the account in Xcode Settings; its session can lapse
# and must then be renewed interactively.

# External testing (optional)
# ---------------------------
# Set ASC_BETA_GROUP_ID or ASC_BETA_GROUP_NAME in .env to assign each uploaded
# build to that existing external group. API credentials above are required
# even with xcode-account signing. ASC_PROCESSING_TIMEOUT defaults to 1800
# seconds. Beta review approval is still required when Apple requests it.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$REPO_ROOT/.env" ]]; then
  set -a
  # Local configuration is trusted shell syntax, like this script itself.
  source "$REPO_ROOT/.env"
  set +a
fi
if [[ -n "${ASC_KEY_PATH:-}" && "$ASC_KEY_PATH" != /* ]]; then
  ASC_KEY_PATH="$REPO_ROOT/$ASC_KEY_PATH"
fi
ASC_AUTH_MODE="${ASC_AUTH_MODE:-api-key}"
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
DISTRIBUTE_BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --distribute-only) DISTRIBUTE_BUILD="${2:?--distribute-only needs a build number}"; shift 2 ;;
    --no-upload) UPLOAD=0; shift ;;
    --version) MARKETING_VERSION="${2:?--version needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo pipefail/{ /^set -euo pipefail/d; p; }' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option '$1' (try --help)" >&2; exit 2 ;;
  esac
done

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
fail() { printf '\033[31merror:\033[0m %s\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------- preflight

case "$ASC_AUTH_MODE" in
  api-key|xcode-account) ;;
  *) fail "ASC_AUTH_MODE must be api-key or xcode-account" ;;
esac

[[ -z "$DISTRIBUTE_BUILD" || $UPLOAD -eq 1 ]] || fail "--distribute-only cannot be combined with --no-upload"
DISTRIBUTE=0
if [[ -n "${ASC_BETA_GROUP_ID:-}${ASC_BETA_GROUP_NAME:-}" ]]; then DISTRIBUTE=1; fi
[[ -z "$DISTRIBUTE_BUILD" || $DISTRIBUTE -eq 1 ]] || fail "configure ASC_BETA_GROUP_ID or ASC_BETA_GROUP_NAME"

command -v xcodegen >/dev/null || fail "xcodegen not found (brew install xcodegen)"
[[ -d "$APP_DIR" ]] || fail "app directory missing at $APP_DIR"

eval "$("$REPO_ROOT/scripts/build-number.sh")"

# Refused, not warned. The build number's first field is the commit count, so
# two dirty builds at the same commit are ordered only by their hash — which
# can fall as easily as rise, and App Store Connect rejects a build number
# that does not increase. A clean tree is what makes the ordering a guarantee
# instead of a coin flip. It also means the commit in Settings is true.
if [[ $UPLOAD -eq 1 && -z "$DISTRIBUTE_BUILD" ]]; then
  CURRENT_BRANCH="$(git -C "$REPO_ROOT" branch --show-current)"
  RELEASE_BRANCH="${LISTENARC_RELEASE_BRANCH:-main}"
  [[ "$CURRENT_BRANCH" == "$RELEASE_BRANCH" ]] \
    || fail "uploads must be made from $RELEASE_BRANCH (currently $CURRENT_BRANCH)"
  # This exact path set is also what build-number.sh hashes. Porcelain reports
  # staged, unstaged, deleted, and untracked build inputs while allowing an
  # unrelated documentation or plan edit.
  if [[ -n "$(git -C "$REPO_ROOT" status --porcelain=v1 --untracked-files=all -- app/ListenArc app/Shared app/Widgets app/Watch app/Packages/AdDetectionCore/Package.swift app/Packages/AdDetectionCore/Sources/AdDetectionCore app/Packages/LibraryTransferCore/Package.swift app/Packages/LibraryTransferCore/Sources app/project.yml)" ]]; then
    fail "uncommitted app inputs — commit them, or use --no-upload"
  fi
fi

AUTH_ARGS=()
if [[ ( "$ASC_AUTH_MODE" == api-key && ( $UPLOAD -eq 1 || -n "${ASC_KEY_PATH:-}" ) ) || ( $UPLOAD -eq 1 && $DISTRIBUTE -eq 1 ) ]]; then
  : "${ASC_KEY_ID:?set ASC_KEY_ID (App Store Connect API key id)}"
  : "${ASC_ISSUER_ID:?set ASC_ISSUER_ID (App Store Connect issuer id)}"
  : "${ASC_KEY_PATH:?set ASC_KEY_PATH (path to AuthKey_<id>.p8)}"
  [[ -f "$ASC_KEY_PATH" ]] || fail "no API key file at $ASC_KEY_PATH"
  KEY_FILENAME="${ASC_KEY_PATH##*/}"
  if [[ "$KEY_FILENAME" =~ ^AuthKey_([A-Z0-9]{10})\.p8$ ]]; then
    [[ "${BASH_REMATCH[1]}" == "$ASC_KEY_ID" ]] \
      || fail "ASC_KEY_ID does not match the downloaded AuthKey filename; use the Key ID associated with this .p8 file"
  fi
  if [[ "$ASC_AUTH_MODE" == api-key ]]; then
    AUTH_ARGS=(
      -authenticationKeyPath "$ASC_KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
  fi
fi

if [[ $UPLOAD -eq 1 && $DISTRIBUTE -eq 1 ]]; then
  command -v python3 >/dev/null || fail "python3 is required for TestFlight distribution"
  command -v openssl >/dev/null || fail "openssl is required for API authentication"
  export ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH
  export ASC_BETA_GROUP_ID="${ASC_BETA_GROUP_ID:-}" ASC_BETA_GROUP_NAME="${ASC_BETA_GROUP_NAME:-}"
  export ASC_PROCESSING_TIMEOUT="${ASC_PROCESSING_TIMEOUT:-1800}"
  python3 "$REPO_ROOT/scripts/testflight.py" preflight
fi
if [[ -n "$DISTRIBUTE_BUILD" ]]; then
  python3 "$REPO_ROOT/scripts/testflight.py" distribute --version "$MARKETING_VERSION" --build "$DISTRIBUTE_BUILD"
  exit 0
fi

echo "version      $MARKETING_VERSION"
echo "build        $BUILD_NUMBER"
echo "commit       $COMMIT"
echo "source       $SOURCE_HASH"
echo "auth         $ASC_AUTH_MODE"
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
  ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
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
ARCHIVED_VERSION="$("$PLIST_BUDDY" -c 'Print CFBundleShortVersionString' "$PLIST")"
ARCHIVED_BUILD="$("$PLIST_BUDDY" -c 'Print CFBundleVersion' "$PLIST")"
ARCHIVED_COMMIT="$("$PLIST_BUDDY" -c 'Print ListenArcGitCommit' "$PLIST")"
ARCHIVED_SOURCE="$("$PLIST_BUDDY" -c 'Print ListenArcSourceHash' "$PLIST")"
[[ "$ARCHIVED_VERSION" == "$MARKETING_VERSION" && "$ARCHIVED_BUILD" == "$BUILD_NUMBER" \
   && "$ARCHIVED_COMMIT" == "$COMMIT" && "$ARCHIVED_SOURCE" == "$SOURCE_HASH" ]] \
  || fail "archived build identity differs from the requested source; refusing export (archive: $ARCHIVE)"
echo "archived as $ARCHIVED_VERSION ($ARCHIVED_BUILD) commit $ARCHIVED_COMMIT source $ARCHIVED_SOURCE"
# Project generation also writes build inputs. Refuse to publish an identity
# calculated before a generator change or an edit made while archiving.
eval "$("$REPO_ROOT/scripts/build-number.sh" | sed 's/^/AFTER_/')"
[[ "$AFTER_BUILD_NUMBER" == "$BUILD_NUMBER" && "$AFTER_SOURCE_HASH" == "$SOURCE_HASH" \
   && "$AFTER_COMMIT" == "$COMMIT" ]] || fail "source changed while archiving; rerun the release"

# ------------------------------------------------------------------- export

step "Exporting"
OPTIONS="$BUILD_DIR/ExportOptions.plist"
TEAM_ID="$(eval "$("$REPO_ROOT/scripts/app-identity.sh")"; echo "$DEVELOPMENT_TEAM")"
[[ -n "$TEAM_ID" ]] || fail "no DEVELOPMENT_TEAM in app/Config"
DESTINATION=$([[ $UPLOAD -eq 1 ]] && echo upload || echo export)
cat > "$OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$DESTINATION</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>iCloudContainerEnvironment</key><string>Production</string>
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
if [[ ${#AUTH_ARGS[@]} -gt 0 ]]; then EXPORT_ARGS+=("${AUTH_ARGS[@]}"); fi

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
  if [[ $DISTRIBUTE -eq 1 ]]; then
    step "Assigning build to external TestFlight group"
    python3 "$REPO_ROOT/scripts/testflight.py" distribute --version "$MARKETING_VERSION" --build "$BUILD_NUMBER"
  else
    echo "Processing takes a few minutes; watch App Store Connect → TestFlight."
  fi
else
  shopt -s nullglob
  IPA_FILES=("$EXPORT_DIR"/*.ipa)
  [[ ${#IPA_FILES[@]} -gt 0 ]] || fail "export succeeded without producing an .ipa"
  step "Exported"
  echo "$EXPORT_DIR"
fi
