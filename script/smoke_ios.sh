#!/bin/bash
# Run from the repository root with Xcode and an iOS 17+ runtime.
set -euo pipefail
derived="$1"
output="$2"
mkdir -p "$derived" "$output"
profiles=$(python3 script/iphone_simulators.py)
requested=${KEYLINE_PHONE_PROFILE:-both}
case "$requested" in
    both|large|compact) ;;
    *) echo "Unknown iPhone test profile: $requested" >&2; exit 1 ;;
esac

run_tests() {
    local config="$1" status=0
    local log="$work/$config.log" result="$work/$config.xcresult"
    local screens="$output/$profile/$config"
    local tests=(testSearchLinkReturnsToTitleSearch)
    local options=(-onlyUsePackageVersionsFromResolvedFile)
    if [[ "$config" == Release ]]; then
        options+=("-only-testing:KeylineUITests/KeylineUITests/${tests[0]}")
    else
        tests+=(testAccountSetupAndRelaunch testCalendarFilterBeforePermission
                testDriveTitlesSurviveOfflineLaunch testFileLaunchAndColdSearchLink)
    fi
    xcodebuild -project Keyline.xcodeproj -scheme KeylinePhoneTests -configuration "$config" \
        -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" \
        -parallel-testing-enabled NO -resultBundlePath "$result" \
        "${options[@]}" CODE_SIGN_IDENTITY=- ONLY_ACTIVE_ARCH=YES test \
        2>&1 | tee "$log" | grep -E '([Ee]rror:|[Ww]arning:|Test (Case|Suite)|Executed .*test|TEST (SUCCEEDED|FAILED)|KeylineUITests\.|keyline-smoke-)' || status=$?
    if [[ -d "$result" ]]; then
        mkdir -p "$(dirname "$screens")"
        xcrun xcresulttool export attachments --path "$result" --output-path "$screens" || true
    fi
    if [[ $status -ne 0 ]]; then
        tail -n 65 "$log"
        return "$status"
    fi
    for test in "${tests[@]}"; do
        grep -q "Test Case .* $test.*passed" "$log" || { echo "::error::$test did not pass on $model"; return 1; }
    done
    # Xcode exports attachments with UUIDs. Add stable filenames for review.
    python3 - "$screens" <<'PY'
import json, pathlib, re, shutil, sys
folder = pathlib.Path(sys.argv[1])
manifest = folder / 'manifest.json'
for test in json.loads(manifest.read_text()):
    for item in test.get('attachments', []):
        name = item.get('suggestedHumanReadableName', '').split('_0_')[0]
        if re.fullmatch(r'Keyline-iPhone-[-A-Za-z0-9]+', name):
            shutil.copyfile(folder / item['exportedFileName'], folder / (name + '.png'))
PY
    echo "Passed ${#tests[@]} $config UI tests on $model ($runtime, $profile)." >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

# Only create disposable simulators. Never reuse a developer's phone, accounts
# or documents, even when running locally.
run_phone() (
    set -euo pipefail
    local profile=$1 runtime=$2 model=$3
    local udid work
    work=$(mktemp -d "$derived/Phone-$profile.XXXXXX")
    udid=$(xcrun simctl create "Keyline-$profile-$$" "$model" "$runtime")
    cleanup() {
        xcrun simctl shutdown "$udid" || true
        xcrun simctl delete "$udid" || true
    }
    trap cleanup EXIT
    echo "Booting $profile $model on $runtime"
    xcrun simctl boot "$udid"
    if [[ "$profile" == compact ]]; then
        xcrun simctl bootstatus "$udid" -b >/dev/null
        xcrun simctl ui "$udid" appearance dark
        xcrun simctl ui "$udid" content_size extra-large
    fi
    run_tests Debug
    if [[ "$profile" == compact ]]; then
        run_tests Release
        # Keep the fake account and file seeding out of shipped builds.
        python3 - "$derived/Build/Products/Release-iphonesimulator/Keyline.app/Keyline" <<'PY'
import pathlib, sys
app = pathlib.Path(sys.argv[1]).read_bytes()
if any(marker in app for marker in [b"KEYLINE_UI_DRIVE", b"--keyline-smoke-test"]):
    sys.exit("Simulator fixture present in Release app")
PY
    fi
)

while read -r profile runtime model; do
    if [[ "$requested" == both || "$requested" == "$profile" ]]; then
        run_phone "$profile" "$runtime" "$model" </dev/null
    fi
done <<< "$profiles"
