#!/bin/bash
# Run from the repository root with Xcode and an iOS 17+ runtime.
set -euo pipefail
derived="$1"
output="$2"
mkdir -p "$derived" "$output"
profiles=$(python3 script/iphone_simulators.py)
requested=${KEYLINE_PHONE_PROFILE:-both}
case "$requested" in
    both|large|compact|compact-debug|compact-release) ;;
    *) echo "Unknown iPhone test profile: $requested" >&2; exit 1 ;;
esac

run_tests() {
    local config="$1" status=0
    local phase="${2:-$config}" action=test
    local log="$work/$phase.log" result="$work/$phase.xcresult"
    local screens="$output/$profile/$phase"
    local tests=(testClipboardRoundTrip testSearchReliability testSearchLinkReturnsToTitleSearch testCalendarFilterBeforePermission testAccountSetupAndRelaunch)
    local options=()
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
        tests+=(testDriveTitlesSurviveOfflineLaunch testFastmailArchiveAndNativePreview testCloudLauncherAndColdSearchLink)
    fi
    xcodebuild -project Keyline.xcodeproj -scheme KeylinePhoneTests -configuration "$config" \
        -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" \
        -parallel-testing-enabled NO -resultBundlePath "$result" \
        "${options[@]}" CODE_SIGN_IDENTITY=- COMPILER_INDEX_STORE_ENABLE=NO ONLY_ACTIVE_ARCH=YES "$action" \
        2>&1 | tee "$log" | grep -E '([Ee]rror:|[Ww]arning:|Test (Case|Suite)|Executed .*test|TEST (SUCCEEDED|FAILED)|KeylineUITests\.|keyline-smoke-|Keyline reliability)' || status=$?
    if [[ -d "$result" ]]; then
        mkdir -p "$(dirname "$screens")"
        # When XCTest restarts a runner, its screen recording may be incomplete
        # and the log tail can describe only the empty replacement test suite.
        # Keep the original failure details beside the screenshots.
        if [[ $status -ne 0 ]]; then
            local summary
            if summary=$(xcrun xcresulttool get test-results summary --path "$result"); then
                printf '%s\n' "$summary" > "$output/$profile/$phase-summary.json"
            fi
        fi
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
    grep -m1 "Keyline reliability |" "$log" >> "${GITHUB_STEP_SUMMARY:-/dev/null}" || true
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
    if [[ -n "${KEYLINE_QUICK_PHONE:-}" ]]; then
        # Quick Apple already booted a fresh phone alongside the Mac build.
        # Accept only that workflow's named, disposable simulator.
        [[ "${GITHUB_ACTIONS:-}" == true && "$requested" == large && "$profile" == large && "$config" == Debug ]]
        udid="$KEYLINE_QUICK_PHONE"
        xcrun simctl list devices -j | python3 -c '
import json,sys
devices = json.load(sys.stdin)["devices"]
if not any(d["udid"] == sys.argv[1] and d["name"] == sys.argv[2] for group in devices.values() for d in group):
    sys.exit("Unexpected quick check simulator")
' "$udid" "Keyline-large-Debug-$GITHUB_RUN_ID"
    else
        udid=$(xcrun simctl create "Keyline-$profile-$config-$$" "$model" "$runtime")
    fi
    cleanup() {
        xcrun simctl shutdown "$udid" || true
        xcrun simctl delete "$udid" || true
    }
    if [[ -z "${KEYLINE_QUICK_PHONE:-}" ]]; then
        trap cleanup EXIT
        echo "Booting $profile $model on $runtime for $config"
        xcrun simctl boot "$udid"
    fi
    if [[ "$profile" == compact ]]; then
        xcrun simctl bootstatus "$udid" -b >/dev/null
        xcrun simctl ui "$udid" appearance dark
        xcrun simctl ui "$udid" content_size extra-large
    fi
    run_tests "$config"
    local bundle service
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
        bundle=$(plutil -extract CFBundleIdentifier raw "$derived/Build/Products/Debug-iphonesimulator/Keyline.app/Info.plist")
        for service in contacts calendar reminders; do
            xcrun simctl privacy "$udid" grant "$service" "$bundle"
        done
        run_tests "$config" Planning
        if [[ "$(xcrun simctl pbpaste "$udid")" != "https://app.fastmail.com/mail/show/proofs" ]]; then
            echo "::error::The reminder did not preserve the synthetic email link"
            exit 1
        fi
    fi
    # Diagnostic timings across real launches, including the optimized app.
    # Ignore availability of the simulator log store when judging pass/fail.
    local predicate='subsystem == "org.pinney.keyline" AND category == "SearchFocus"'
    echo "Search field timings ($profile $config)"
    xcrun simctl spawn "$udid" log show --last 30m --style compact --predicate "$predicate" \
        | grep 'First focus' || true
    if [[ "$config" == Release ]]; then
        # Measure fresh processes without the XCTest runner as well. Keep the
        # installed app with the same settings. Only count PIDs from these launches.
        bundle=$(plutil -extract CFBundleIdentifier raw "$derived/Build/Products/Release-iphonesimulator/Keyline.app/Info.plist")
        local pass launch pid pids=""
        for pass in 1 2 3 4 5 6 7; do
            launch=$(xcrun simctl launch --terminate-running-process "$udid" "$bundle")
            pid=${launch##*: }
            if [[ "$pid" =~ ^[0-9]+$ ]]; then pids="${pids:+$pids|}$pid"; fi
            sleep 2
        done
        echo "Search field timings ($profile Release standalone)"
        xcrun simctl spawn "$udid" log show --last 2m --style compact --predicate "$predicate" \
            | grep -E "Keyline\\[($pids):.*First focus" || true
    fi
)

while read -r profile runtime model; do
    case "$requested" in
        both|"$profile"|"$profile-debug") run_phone "$profile" "$runtime" "$model" Debug </dev/null ;;
    esac
    if [[ "$profile" == compact ]]; then
        # Release starts without Debug's accounts or permissions.
        case "$requested" in
            both|compact|compact-release) run_phone "$profile" "$runtime" "$model" Release </dev/null ;;
        esac
    fi
done <<< "$profiles"
