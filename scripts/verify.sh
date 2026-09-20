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
        "$APP_ROOT/ListenArc/Resources/vocab.txt"
        "$APP_ROOT/ListenArc/Resources/AdModel/engine-policy.json"
        "$APP_ROOT/ListenArc/Resources/AdModel/admodel-config.json"
        "$APP_ROOT/ListenArc/Resources/AdModel/AdEpisode.mlpackage/Data/com.apple.CoreML/model.mlmodel"
        "$APP_ROOT/ListenArc/Resources/AdModel/AdEpisode.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
        "$APP_ROOT/ListenArc/Resources/AdModel/AdClassifier.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
        "$APP_ROOT/ListenArc/Resources/AdModel/AdClassifier.mlpackage/Data/com.apple.CoreML/model.mlmodel"
        "$APP_ROOT/Packages/AdDetectionCore/Package.swift"
        "$APP_ROOT/Packages/AdDetectionCore/Sources/AdDetectionCore/AdEngine.swift"
        "$APP_ROOT/Packages/AdDetectionCore/Sources/AdEngineReplay/main.swift"
    )
    local resource_path
    for resource_path in "${required[@]}"; do
        if [[ ! -f "$resource_path" ]]; then
            print -u2 "Missing required app/package resource: $resource_path"
            return 1
        fi
    done
    for resource_path in "${required[@]}"; do
        if head -c 80 "$resource_path" | grep -q 'version https://git-lfs.github.com/spec/v1'; then
            print -u2 "Unresolved Git LFS resource: $resource_path (run git lfs pull)"
            return 1
        fi
    done
    print "Resource validation passed (${#required[@]} required files)."
}

verify_fast() {
    require_command uv
    require_command swift
    require_command node
    python3 -m unittest discover -s "$REPOSITORY_ROOT/scripts/diagnostics" -v
    (
        cd "$MODEL_ROOT"
        UV_CACHE_DIR="$MODEL_ROOT/.uv-cache" uv lock --check --offline
        UV_CACHE_DIR="$MODEL_ROOT/.uv-cache" uv run --offline --no-sync python -m unittest -v
        # Historical W7 and manifest-dependent corpus classes require the removed
        # model pipeline. Keep the independent benchmark/replay helper tests.
        UV_CACHE_DIR="$MODEL_ROOT/.uv-cache" uv run --offline --no-sync python -m pytest \
            ../scripts/tests ../benchmarks/scripts/test_benchmarks.py \
            ../benchmarks/scripts/test_replay_ad_engine.py \
            ../benchmarks/scripts/test_cleanup_pcm.py \
            ../benchmarks/matrix/test_matrix.py \
            ../benchmarks/matrix/test_matrix_helpers.py \
            -k 'not LexicalEvaluatorTests and not ReplayCorpusTests' -q
    )
    node --test "$REPOSITORY_ROOT/website/tests/site.test.js"
    node --test "$MODEL_ROOT/test_browser_adapter.mjs" "$MODEL_ROOT/review/test-review.cjs"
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
    require_command uv
    (
        cd "$MODEL_ROOT"
        UV_CACHE_DIR="$MODEL_ROOT/.uv-cache" uv run --offline --no-sync python collect.py audit
    )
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
