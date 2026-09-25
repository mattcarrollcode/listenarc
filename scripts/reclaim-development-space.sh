#!/bin/bash
# Cleanup candidates from the September 18, 2026 disk audit.
# Default: print commands only. --delete: permanently delete the listed data.
# Close Xcode, Simulator, development servers, and apps using these caches first.
# Run as mwc, NOT with sudo. macOS may deny removal of protected cache entries.
# Simulator runtimes must be downloaded again before simulator testing.
# Optional data is excluded: podcast training/benchmark data, Claude VM bundles,
# Autodesk installations, ~/.cformers/models, and other personal files.
set -u
set -o pipefail

mode="${1:---dry-run}"
if [[ $# -gt 1 || ( "$mode" != --dry-run && "$mode" != --delete ) ]]; then
    echo "Usage: bash $0 [--dry-run|--delete]" >&2
    exit 2
fi
if [[ "$(id -un)" != mwc || "$EUID" -eq 0 ]]; then
    echo 'Run this script as mwc, without sudo.' >&2
    exit 2
fi

failures=0
run() {
    printf '\n'
    printf '%q ' "$@"
    printf '\n'
    if [[ "$mode" == --delete ]]; then
        if ! "$@"; then
            printf 'FAILED: inspect the error above; continuing with other candidates.\n' >&2
            failures=$((failures + 1))
        fi
    fi
}

# Use Apple's tools for registered devices and runtime disk images.
# Do not directly delete system MobileAsset folders or mounted runtime volumes.
run /usr/bin/xcrun simctl shutdown all
run /usr/bin/xcrun simctl delete all
run /usr/bin/xcrun simctl runtime delete all

# Exact, audited directories: no broad project or /private/tmp deletion.
targets=(
    '~/dev/meshsync/target'
    '~/dev/meshsync/fuzz/target'
    '~/dev/meshsync/services/derp/target'
    '~/dev/meshsync/services/push/target'
    '~/dev/meshsync/.verification'
    '~/Library/Developer/Xcode/DerivedData'
    '~/Library/Developer/Xcode/iOS DeviceSupport'
    'app/.build'
    'app/.build-app-audit'
    'app/.build-app-audit-release'
    'app/.build-plan'
    'app/.build-playback'
    'app/.build-release'
    '/private/tmp/listenarc-account-export'
    '/private/tmp/listenarc-ad-quality-build'
    '/private/tmp/listenarc-ad-quality-device'
    '/private/tmp/listenarc-carplay-build'
    '/private/tmp/listenarc-carplay-device'
    '/private/tmp/listenarc-chapters-derived'
    '/private/tmp/listenarc-complication-build'
    '/private/tmp/listenarc-flow-release'
    '/private/tmp/listenarc-swift-module-cache'
    '/private/tmp/listenarc-upgrade-final-release'
    '/private/tmp/listenarc-uv-cache'
    '/private/tmp/listenarc-verify-derived'
    '/private/tmp/listenarc-watch-release'
    '/private/tmp/listenarc-watch-rewrite'
)
for target in "${targets[@]}"; do
    if [[ -e "$target" || -L "$target" ]]; then
        run /bin/rm -rf -- "$target"
    fi
done

# Keep cache root directories; remove their contents, including hidden entries.
# ~/.cache contains downloaded ML models as well as package caches.
shopt -s nullglob dotglob
for cache in '~/.cache' '~/.npm' '~/Library/Caches'; do
    if [[ -L "$cache" ]]; then
        printf 'Skipping symlinked cache root: %s\n' "$cache" >&2
        failures=$((failures + 1))
        continue
    fi
    for entry in "$cache"/*; do
        run /bin/rm -rf -- "$entry"
    done
done

printf '\n'
if [[ "$mode" == --dry-run ]]; then
    echo 'Preview only. Nothing deleted. Use --delete to execute these commands.'
else
    /bin/df -h /System/Volumes/Data
    echo "Cleanup finished with $failures failed or skipped operations."
    echo 'Preserved optional data, source code, and ~/Library/Developer/Xcode/Archives.'
fi
if (( failures > 0 )); then exit 1; fi
