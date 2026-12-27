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
    local phase="${2:-$config}" action=test
    local log="$work/$phase.log" result="$work/$phase.xcresult"
    local screens="$output/$profile/$phase"
    local tests=(testSearchLinkReturnsToTitleSearch testCalendarFilterBeforePermission testSystemFilesPinAfterExport)
    local options=(-onlyUsePackageVersionsFromResolvedFile)
    if [[ "$phase" == Planning ]]; then
        action=test-without-building
        tests=(testPlanningFromContactAndMail)
        options+=("-only-testing:KeylineUITests/KeylineUITests/testPlanningFromContactAndMail")
    elif [[ "$config" == Release ]]; then
        for test in "${tests[@]}"; do
            options+=("-only-testing:KeylineUITests/KeylineUITests/$test")
        done
    else
        options+=("-skip-testing:KeylineUITests/KeylineUITests/testPlanningFromContactAndMail")
        tests+=(testAccountSetupAndRelaunch testDriveTitlesSurviveOfflineLaunch testFileLaunchAndColdSearchLink)
    fi
    xcodebuild -project Keyline.xcodeproj -scheme KeylinePhoneTests -configuration "$config" \
        -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" \
        -parallel-testing-enabled NO -resultBundlePath "$result" \
        "${options[@]}" CODE_SIGN_IDENTITY=- ONLY_ACTIVE_ARCH=YES "$action" \
        2>&1 | tee "$log" | grep -E '([Ee]rror:|[Ww]arning:|Test (Case|Suite)|Executed .*test|TEST (SUCCEEDED|FAILED)|KeylineUITests\.|keyline-smoke-)' || status=$?
    if [[ -d "$result" ]]; then
        mkdir -p "$(dirname "$screens")"
        xcrun xcresulttool export attachments --path "$result" --output-path "$screens" || true
    fi
    # Keep one copy per screenshot and preserve Xcode's attachment references,
    # including the recordings from a failed UI test.
    if [[ -f "$screens/manifest.json" ]]; then
        python3 - "$screens" <<'PYTHON'
import json, pathlib, re, sys

folder = pathlib.Path(sys.argv[1])
manifest = folder / 'manifest.json'
entries = json.loads(manifest.read_text())
for test in entries:
    for item in test.get('attachments', []):
        name = item.get('suggestedHumanReadableName', '').split('_0_')[0]
        if re.fullmatch(r'Keyline-iPhone-[-A-Za-z0-9]+', name):
            destination = folder / (name + '.png')
            if not destination.exists():
                (folder / item['exportedFileName']).rename(destination)
                item['exportedFileName'] = destination.name
manifest.write_text(json.dumps(entries, indent=2))
# Temporary PR-only visual QA of disposable fixtures, removed after review.
import os, subprocess, base64
if os.getenv("GITHUB_HEAD_REF") == "codex/keyline-shared-launcher" and folder.name in ("Debug", "Planning"):
    for label in ["Simulator-search", "Destinations", "Send", "Event", "Reminder"]:
        src = folder / ("Keyline-iPhone-" + label + ".png")
        if not src.exists():
            continue
        preview = folder / ("review-" + label + ".jpg")
        subprocess.run(["sips", "--resampleHeight", "820", "-s", "format", "jpeg", "-s", "formatOptions", "80",
                        str(src), "--out", str(preview)], check=True)
        encoded = base64.b64encode(preview.read_bytes()).decode('ascii')
        for offset in range(0, len(encoded), 2500):
            print("KL-PREVIEW", label, offset, encoded[offset:offset+2500])
PYTHON
    elif [[ $status -eq 0 ]]; then
        echo "::error::No screenshot manifest for $profile $config"
        return 1
    fi
    if [[ $status -ne 0 ]]; then
        tail -n 65 "$log"
        return "$status"
    fi
    for test in "${tests[@]}"; do
        grep -q "Test Case .* $test.*passed" "$log" || { echo "::error::$test did not pass on $model"; return 1; }
    done
    echo "$phase UI tests passed on $model ($runtime, $profile). Total passed: ${#tests[@]}." >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

# Only create disposable simulators. Never reuse a developer's phone, accounts
# or documents, even when running locally.
run_phone() (
    set -euo pipefail
    local profile=$1 runtime=$2 model=$3 config=$4
    local work
    work=$(mktemp -d "$derived/Phone-$profile.XXXXXX")
    # Keep the ID in this subshell. Bash drops function locals before the
    # EXIT trap when a nested command fails.
    udid=$(xcrun simctl create "Keyline-$profile-$config-$$" "$model" "$runtime")
    cleanup() {
        xcrun simctl shutdown "$udid" || true
        xcrun simctl delete "$udid" || true
    }
    trap cleanup EXIT
    echo "Booting $profile $model on $runtime for $config"
    xcrun simctl boot "$udid"
    if [[ "$profile" == compact ]]; then
        xcrun simctl bootstatus "$udid" -b >/dev/null
        xcrun simctl ui "$udid" appearance dark
        xcrun simctl ui "$udid" content_size extra-large
    fi
    run_tests "$config"
    if [[ "$config" == Release ]]; then
        python3 script/verify_iphone.py "$derived/Build/Products/Release-iphonesimulator/Keyline.app"
    elif [[ "$(xcrun simctl pbpaste "$udid")" != "https://docs.google.com/spreadsheets/d/doc/edit" ]]; then
        # Verify the synthetic spreadsheet link without visiting Google or
        # printing pasteboard contents in build logs.
        echo "::error::Copy link did not copy the expected Google Sheets URL"
        exit 1
    fi
    if [[ "$profile" == large && "$config" == Debug ]]; then
        # Check both sides of the privacy boundary. Only grant the named
        # simulator access after testing search with no permissions.
        local bundle service
        bundle=$(plutil -extract CFBundleIdentifier raw "$derived/Build/Products/Debug-iphonesimulator/Keyline.app/Info.plist")
        for service in contacts calendar reminders; do
            xcrun simctl privacy "$udid" grant "$service" "$bundle"
        done
        run_tests "$config" Planning
    fi
)

while read -r profile runtime model; do
    if [[ "$requested" == both || "$requested" == "$profile" ]]; then
        run_phone "$profile" "$runtime" "$model" Debug </dev/null
        if [[ "$profile" == compact ]]; then
            # Release must start without Debug's saved documents or grants.
            run_phone "$profile" "$runtime" "$model" Release </dev/null
        fi
    fi
done <<< "$profiles"
