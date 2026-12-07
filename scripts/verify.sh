#!/bin/zsh

set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODEL_ROOT="$REPOSITORY_ROOT/ad-detection-model"
APP_ROOT="$REPOSITORY_ROOT/app"
DERIVED_DATA="${LISTENARC_DERIVED_DATA:-/private/tmp/listenarc-verify-derived}"
SIMULATOR_DESTINATION="${LISTENARC_SIMULATOR_DESTINATION:-}"

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        print -u2 "Missing required command: $1"
        return 1
    fi
}

verify_resources() {
    local required=(
        "$APP_ROOT/project.yml"
        "$APP_ROOT/ListenArc/Info.plist"
        "$APP_ROOT/ListenArc/Resources/StructureModel/manifest.json"
        "$APP_ROOT/ListenArc/Resources/StructureModel/structure-config.json"
        "$APP_ROOT/ListenArc/Resources/StructureModel/merges.bin"
        "$APP_ROOT/ListenArc/Resources/StructureModel/StructureModel.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
        "$APP_ROOT/Packages/AdDetectionCore/Package.swift"
    )
    local resource_path
    for resource_path in "${required[@]}"; do
        if [[ ! -f "$resource_path" ]]; then
            print -u2 "Missing required app/package resource: $resource_path (the model's large files come from scripts/fetch-model.sh)"
            return 1
        fi
    done
    for resource_path in "${required[@]}"; do
        # An old checkout may still hold the Git LFS pointer in place of the file.
        if head -c 80 "$resource_path" | grep -q 'version https://git-lfs.github.com/spec/v1'; then
            print -u2 "Unresolved model resource: $resource_path (run scripts/fetch-model.sh)"
            return 1
        fi
    done
    print "Resource validation passed (${#required[@]} required files)."
}

verify_fast() {
    require_command python3
    require_command swift
    require_command node
    # Synthetic fixtures only; the optional corpus tier validates local data.
    python3 -B -m unittest discover -s "$MODEL_ROOT/tests" -v
    python3 -m unittest discover -s "$REPOSITORY_ROOT/scripts/diagnostics" -v
    if ! python3 -c 'import pytest' 2>/dev/null; then
        print -u2 "Missing pytest for python3. Install pytest in the active Python environment (see README prerequisites)."
        return 1
    fi
    python3 -m pytest "$REPOSITORY_ROOT/scripts/tests" -q
    node --test "$REPOSITORY_ROOT/brand/website/tests/site.test.js"
    local swift_module_cache="/private/tmp/listenarc-swift-module-cache"
    mkdir -p "$swift_module_cache"
    CLANG_MODULE_CACHE_PATH="$swift_module_cache" \
        SWIFTPM_MODULECACHE_OVERRIDE="$swift_module_cache" \
        swift test --disable-sandbox --package-path "$APP_ROOT/Packages/AdDetectionCore"
    CLANG_MODULE_CACHE_PATH="$swift_module_cache" \
        SWIFTPM_MODULECACHE_OVERRIDE="$swift_module_cache" \
        swift test --disable-sandbox --package-path "$APP_ROOT/Packages/LibraryTransferCore"
    "$REPOSITORY_ROOT/scripts/test-library-transfer-native.sh"
    "$REPOSITORY_ROOT/scripts/test-shared-native.sh"
    verify_resources
}

verify_corpus() {
    require_command python3
    # The transcripts are not published (ad-detection-model/corpus-backups/README.md),
    # so a public checkout has no corpus to validate.
    if [[ ! -d "$MODEL_ROOT/data/text-corpus-v1" ]]; then
        print "Corpus tier skipped: no ad-detection-model/data/text-corpus-v1 (private)."
        return 0
    fi
    python3 "$MODEL_ROOT/corpus.py"
}

discover_simulator_destination() {
    if [[ -n "$SIMULATOR_DESTINATION" ]]; then
        return
    fi

    require_command xcrun
    local inventory="$DERIVED_DATA/available-simulators.json"
    mkdir -p "$DERIVED_DATA"
    xcrun simctl list devices available -j > "$inventory"
    SIMULATOR_DESTINATION="$(python3 - "$inventory" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    inventory = json.load(handle)

candidates = []
for runtime, devices in inventory.get("devices", {}).items():
    version_match = re.search(r"\.iOS-(\d+)(?:-(\d+))?", runtime)
    if version_match is None:
        continue
    version = tuple(int(value or 0) for value in version_match.groups())
    for device in devices:
        if device.get("isAvailable") and device.get("name", "").startswith("iPhone"):
            candidates.append((version, device.get("name", ""), device.get("udid", ""), runtime))

if not candidates:
    raise SystemExit("No available iPhone simulator runtime was discovered")

version, name, udid, runtime = sorted(candidates, reverse=True)[0]
print(f"platform=iOS Simulator,id={udid}")
print(f"Using {name} from {runtime}", file=sys.stderr)
PY
)"
}

generate_project() {
    require_command xcodegen
    xcodegen generate --spec "$APP_ROOT/project.yml" --project "$APP_ROOT" --quiet
}

# The ListenArc scheme embeds the Apple Watch app, and Xcode refuses to build
# it without watchOS installed. Without it, test the iPhone app alone.
watch_platform_installed() {
    xcrun simctl list runtimes 2>/dev/null | grep -q "^watchOS"
}

generate_project_without_watch() {
    require_command xcodegen
    local spec="$APP_ROOT/project.nowatch.yml"
    sed '/- target: ListenArcWatch$/d' "$APP_ROOT/project.yml" > "$spec"
    xcodegen generate --spec "$spec" --project "$APP_ROOT" --quiet
    rm -f "$spec"
}

verify_simulator() {
    require_command xcodebuild
    require_command python3
    discover_simulator_destination
    local embeds_watch=1
    if watch_platform_installed; then
        generate_project
    else
        embeds_watch=0
        print -u2 "watchOS is not installed (Xcode → Settings → Components): testing the iPhone app without building the Apple Watch app."
        generate_project_without_watch
    fi
    local test_status=0
    xcodebuild \
        -project "$APP_ROOT/ListenArc.xcodeproj" \
        -scheme ListenArc \
        -configuration Debug \
        -destination "$SIMULATOR_DESTINATION" \
        -derivedDataPath "$DERIVED_DATA" \
        CODE_SIGNING_ALLOWED=NO \
        test || test_status=$?
    if (( test_status == 0 && embeds_watch )); then
        python3 "$REPOSITORY_ROOT/scripts/validate_watch_bundle.py" \
            "$DERIVED_DATA/Build/Products/Debug-iphonesimulator/ListenArc.app" || test_status=$?
    fi
    # Leave the project as project.yml describes it, watch app included.
    (( embeds_watch )) || generate_project
    return $test_status
}

verify_sdk() {
    require_command xcodebuild
    generate_project
    xcodebuild \
        -project "$APP_ROOT/ListenArc.xcodeproj" \
        -scheme ListenArc \
        -configuration Debug \
        -destination 'generic/platform=iOS' \
        -derivedDataPath "$DERIVED_DATA" \
        CODE_SIGNING_ALLOWED=NO \
        build-for-testing
}

verify_device() {
    require_command xcodebuild
    if [[ -z "${LISTENARC_DEVICE_ID:-}" ]]; then
        print -u2 "Set LISTENARC_DEVICE_ID to a connected, unlocked, trusted iPhone identifier."
        return 2
    fi
    generate_project
    xcodebuild \
        -project "$APP_ROOT/ListenArc.xcodeproj" \
        -scheme ListenArc \
        -configuration Debug \
        -destination "platform=iOS,id=$LISTENARC_DEVICE_ID" \
        -derivedDataPath "$DERIVED_DATA" \
        -allowProvisioningUpdates \
        test
}

usage() {
    print "usage: $0 {fast|resources|corpus|sdk|simulator|device|all}"
}

case "${1:-fast}" in
    fast) verify_fast ;;
    resources) verify_resources ;;
    corpus) verify_corpus ;;
    sdk) verify_sdk ;;
    simulator) verify_simulator ;;
    device) verify_device ;;
    all)
        verify_fast
        verify_corpus
        verify_simulator
        ;;
    *) usage; exit 64 ;;
esac
