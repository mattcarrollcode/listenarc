#!/bin/zsh
# Captures App Store screenshots from the simulator with the fictional
# screenshot library (ScreenshotLibrary.swift), then composes them.
#
#   brand/app-store/capture.sh            # iPhone and Apple Watch
#   brand/app-store/capture.sh --keep     # keep the simulators afterwards
#
# Creates fresh "ListenArc Screenshots" simulators (iPhone 17 Pro Max for the
# 6.9" size, Apple Watch Ultra 3 for 49 mm), builds a Debug app signed to run
# locally (the Keychain needs a signed app), and writes captures to a
# temporary directory before compose.sh frames them into brand/app-store/.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/brand/app-store"
DERIVED="${LISTENARC_SCREENSHOT_DERIVED:-/private/tmp/listenarc-shots-derived}"
SHOTS="$(mktemp -d /private/tmp/listenarc-captures.XXXXXX)"
KEEP=0
[[ "${1:-}" == --keep ]] && KEEP=1

runtime() { xcrun simctl list runtimes -j | python3 -c "
import json, sys
names = [r['identifier'] for r in json.load(sys.stdin)['runtimes'] if r['isAvailable'] and r['platform'] == '$1']
print(sorted(names)[-1] if names else '')"; }
IOS_RUNTIME="$(runtime iOS)"
WATCH_RUNTIME="$(runtime watchOS)"
[[ -n "$IOS_RUNTIME" ]] || { print -u2 "No iOS simulator runtime."; exit 1; }

print "==> Building"
xcodegen generate --spec "$ROOT/app/project.yml" --project "$ROOT/app" --quiet
xcodebuild -project "$ROOT/app/ListenArc.xcodeproj" -scheme ListenArc -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
    build -quiet
APP="$DERIVED/Build/Products/Debug-iphonesimulator/ListenArc.app"

PHONE="$(xcrun simctl create 'ListenArc Screenshots' com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max "$IOS_RUNTIME")"
WATCH=""
cleanup() {
    (( KEEP )) && return
    xcrun simctl delete "$PHONE" 2>/dev/null || true
    [[ -n "$WATCH" ]] && xcrun simctl delete "$WATCH" 2>/dev/null || true
}
trap cleanup EXIT

xcrun simctl boot "$PHONE"
xcrun simctl bootstatus "$PHONE" -b >/dev/null
xcrun simctl status_bar "$PHONE" override --time 9:41 --dataNetwork wifi --wifiMode active \
    --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
xcrun simctl install "$PHONE" "$APP"

# Automatic preparation off: the invented feeds and audio do not exist.
ARGS=(-screenshotLibrary 1 -autoPrepareQueuedEpisodes NO -prepareWhilePlaying NO)

# A new simulator compiles its render pipelines on the app's first launch,
# which can take most of a minute; shots taken before that come out blank.
# The warm-up launch also seeds the library.
warm_up() {
    xcrun simctl launch "$1" "$2" "${@:3}" >/dev/null
    sleep 60
    xcrun simctl terminate "$1" "$2" 2>/dev/null || true
}
warm_up "$PHONE" app.listenarc "${ARGS[@]}"

shoot() {
    local name="$1" appearance="$2"; shift 2
    xcrun simctl ui "$PHONE" appearance "$appearance"
    xcrun simctl terminate "$PHONE" app.listenarc 2>/dev/null || true
    xcrun simctl launch "$PHONE" app.listenarc "${ARGS[@]}" "$@" >/dev/null
    # An appearance change re-renders from scratch; 6 s sometimes caught it blank.
    sleep 10
    xcrun simctl io "$PHONE" screenshot "$SHOTS/$name.png" >/dev/null 2>&1
    print "    $name"
}

print "==> iPhone"
shoot home-light light
shoot welcome-dark dark -debugScreen welcome
shoot player-dark dark -debugScreen player
shoot transcript-light light -debugScreen transcript
shoot episode-dark dark -debugScreen episode

if [[ -n "$WATCH_RUNTIME" ]]; then
    print "==> Apple Watch"
    WATCH="$(xcrun simctl create 'ListenArc Screenshots Watch' com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-3-49mm "$WATCH_RUNTIME")"
    xcrun simctl boot "$WATCH"
    xcrun simctl bootstatus "$WATCH" -b >/dev/null
    xcrun simctl status_bar "$WATCH" override --time 9:41 2>/dev/null || true
    xcrun simctl install "$WATCH" "$APP/Watch/ListenArcWatch.app"
    warm_up "$WATCH" app.listenarc.watchkitapp
    # The seeded phone wrote the same episodes as a Watch library.
    LIBRARY="$(xcrun simctl get_app_container "$PHONE" app.listenarc data)/tmp/watch-library"
    EPISODES="$(xcrun simctl get_app_container "$WATCH" app.listenarc.watchkitapp data)/Documents/Episodes"
    mkdir -p "$EPISODES"
    cp "$LIBRARY"/* "$EPISODES/"
    for preview in library player; do
        xcrun simctl terminate "$WATCH" app.listenarc.watchkitapp 2>/dev/null || true
        xcrun simctl launch "$WATCH" app.listenarc.watchkitapp -watchPreview "$preview" >/dev/null
        sleep 6
        xcrun simctl io "$WATCH" screenshot "$SHOTS/watch-$preview.png" >/dev/null 2>&1
        print "    watch-$preview"
    done
else
    print -u2 "No watchOS simulator runtime (xcodebuild -downloadPlatform watchOS); skipping the Watch."
fi

zsh "$OUT/compose.sh" "$SHOTS"
print "Captures kept in $SHOTS"
