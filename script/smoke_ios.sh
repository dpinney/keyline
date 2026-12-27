#!/bin/bash
# Run from the repository root with Xcode and an iOS 17+ runtime.
set -euo pipefail
derived="$1"
output="$2"
mkdir -p "$derived" "$output"

# Only create disposable simulators. Never reuse a developer's phone, accounts
# or documents, even when running locally.
profiles=$(python3 script/iphone_simulators.py)
run_phone() (
    set -euo pipefail
    local profile=$1 runtime=$2 model=$3
    local udid work status=0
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

    xcodebuild -project Keyline.xcodeproj -scheme KeylinePhoneTests -configuration Debug \
        -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" \
        -parallel-testing-enabled NO -resultBundlePath "$work/Phone.xcresult" \
        -onlyUsePackageVersionsFromResolvedFile CODE_SIGN_IDENTITY=- ONLY_ACTIVE_ARCH=YES test \
        2>&1 | tee "$work/Phone.log" | grep -E '([Ee]rror:|[Ww]arning:|Test (Case|Suite)|Executed .*test|TEST (SUCCEEDED|FAILED)|KeylineUITests\.|keyline-smoke-)' || status=$?
    if [[ -d "$work/Phone.xcresult" ]]; then
        xcrun xcresulttool export attachments --path "$work/Phone.xcresult" --output-path "$output/$profile" || true
    fi
    if [[ $status -ne 0 ]]; then
        tail -n 65 "$work/Phone.log"
        exit "$status"
    fi
    for test in testAccountSetupAndRelaunch testCalendarFilterBeforePermission testFileLaunchAndColdSearchLink; do
        grep -q "Test Case .* $test.*passed" "$work/Phone.log" || { echo "::error::$test did not pass on $model"; exit 1; }
    done
    # export attachments uses UUIDs. Give screenshots human-readable names as well.
    python3 - "$output/$profile" <<'PY'
import json, pathlib, re, shutil, sys
folder = pathlib.Path(sys.argv[1])
manifest = folder / 'manifest.json'
for test in json.loads(manifest.read_text()):
    for item in test.get('attachments', []):
        name = item.get('suggestedHumanReadableName', '').split('_0_')[0]
        if re.fullmatch(r'Keyline-iPhone-[-A-Za-z0-9]+', name):
            shutil.copyfile(folder / item['exportedFileName'], folder / (name + '.png'))
PY
    echo "Passed iPhone UI tests on $model ($runtime, $profile)." >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
)

while read -r profile runtime model; do
    run_phone "$profile" "$runtime" "$model" </dev/null
done <<< "$profiles"
