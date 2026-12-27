#!/bin/bash
# Run from the repository root on a Mac with Xcode and an iOS runtime.
set -euo pipefail
derived="${1:?Pass the iOS derived data path}"
output="${2:?Pass an output directory for screenshots}"
minimum="17.0"
mkdir -p "$derived"

# Create an isolated device, even on a developer's Mac. Never reuse a personal
# simulator or include its accounts, files or notifications in the screenshot.
choice="$(python3 - "$minimum" <<'PY'
import json, subprocess, sys

def version(s):
    return tuple(map(int, s.split(".")))

minimum = version(sys.argv[1])
runtimes = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"]))["runtimes"]
ios = [r for r in runtimes if r["isAvailable"] and ".iOS-" in r["identifier"]]
for runtime in sorted(ios, key=lambda r: version(r["version"]), reverse=True):
    if version(runtime["version"]) < minimum:
        continue
    models = [t["identifier"] for t in runtime.get("supportedDeviceTypes", [])
              if ".iPhone-" in t["identifier"]]
    # Older simctl versions omit device types from runtime metadata.
    model = next((m for m in models if m.endswith("iPhone-18-Pro-Max")),
                 next((m for m in models if m.endswith("-Pro-Max")),
                      models[0] if models else "com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro"))
    print(runtime["identifier"], model)
    break
PY
)"

if [[ -z "$choice" ]]; then
    echo "::error::No iOS simulator runtime for iOS $minimum or later. All iPhone tests are required."
    exit 1
fi

read -r runtime model <<< "$choice"
echo "Booting $model on $runtime"
udid="$(xcrun simctl create "Keyline-Smoke-$$" "$model" "$runtime")"
cleanup() {
    xcrun simctl shutdown "$udid" || true
    xcrun simctl delete "$udid" || true
}
trap cleanup EXIT
xcrun simctl boot "$udid"
result="$derived/Phone-$$.xcresult"
# XCTest opens the app by URL and checks the actual text field, even on
# systems where simctl openurl triggers a system confirmation sheet.
status=0
xcodebuild -project Keyline.xcodeproj -scheme KeylinePhoneTests -configuration Debug \
    -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" \
    -parallel-testing-enabled NO -resultBundlePath "$result" \
    CODE_SIGN_IDENTITY=- ONLY_ACTIVE_ARCH=YES test \
    2>&1 | tee "$derived/Phone-$$.log" | grep -E '([Ee]rror:|[Ww]arning:|Test (Case|Suite)|Executed .*test|TEST (SUCCEEDED|FAILED)|KeylineUITests\.|keyline-smoke-)' || status=$?
if [[ -d "$result" ]]; then
    xcrun xcresulttool export attachments --path "$result" --output-path "$output" || true
fi
if [[ $status -ne 0 ]]; then
    tail -n 65 "$derived/Phone-$$.log"
    exit "$status"
fi
grep -q 'testAccountSetupAndRelaunch.*passed' "$derived/Phone-$$.log"
grep -q 'testCalendarFilterBeforePermission.*passed' "$derived/Phone-$$.log"
grep -q 'testFileLaunchAndColdSearchLink.*passed' "$derived/Phone-$$.log"
echo "Verified Fastmail setup, encrypted index and learning exchange, Calendar before access, account setup, saved client ID, bookmark restoration, title and text search, deep link and Quick Look on $model ($runtime)." >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
# Give the human-readable attachments stable names, independent of XCTest UUIDs.
python3 - "$output" <<'PY'
import json, pathlib, shutil, sys
folder = pathlib.Path(sys.argv[1])
manifest = folder / 'manifest.json'
if manifest.exists():
    for test in json.loads(manifest.read_text()):
        for item in test.get('attachments', []):
            name = item.get('suggestedHumanReadableName', '').split('_0_')[0]
            if name in ['Keyline-iPhone-Apple-Sources', 'Keyline-iPhone-Bookmarks', 'Keyline-iPhone-Calendar', 'Keyline-iPhone-Simulator', 'Keyline-iPhone-Simulator-search', 'Keyline-iPhone-QuickLook', 'Keyline-iPhone-Abbreviation', 'Keyline-iPhone-Drive', 'Keyline-iPhone-Mail', 'Keyline-iPhone-iCloud-Mail', 'Keyline-iPhone-Fastmail', 'Keyline-iPhone-Sync', 'Keyline-iPhone-Settings']:
                shutil.copyfile(folder / item['exportedFileName'], folder / (name + '.png'))
PY
