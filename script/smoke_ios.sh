#!/bin/bash
# Usage: bash script/smoke_ios.sh path/to/Keyline.app screenshot.png
set -euo pipefail
app="${1:?Pass the built Simulator .app}"
screenshot="${2:?Pass a screenshot path}"
bundle="$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"
minimum="$(plutil -extract MinimumOSVersion raw "$app/Info.plist")"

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
    model = next((m for m in models if m.endswith("-Pro-Max")),
                 models[0] if models else "com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro")
    print(runtime["identifier"], model)
    break
PY
)"

if [[ -z "$choice" ]]; then
    message="Skipped iPhone launch test. No iOS Simulator runtime for iOS $minimum or later is available."
    echo "::warning::$message"
    echo "$message" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    exit 0
fi

read -r runtime model <<< "$choice"
echo "Booting $model on $runtime"
udid="$(xcrun simctl create "Keyline-Smoke-$$" "$model" "$runtime")"
cleanup() {
    xcrun simctl shutdown "$udid" || true
    xcrun simctl delete "$udid" || true
}
trap cleanup EXIT
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$app"
launch="$(xcrun simctl launch "$udid" "$bundle" --keyline-smoke-test)"
echo "$launch"
pid="${launch##* }"
[[ "$pid" =~ ^[1-9][0-9]*$ ]]
report="$(xcrun simctl get_app_container "$udid" "$bundle" data)/Documents/keyline-smoke.txt"
for ((i=0; i<90; i++)); do
    kill -0 "$pid"
    [[ -s "$report" ]] && break
    sleep 1
done
if [[ ! -s "$report" ]]; then
    echo "::error::No Keyline smoke result after 90 seconds."
    exit 1
fi
result="$(cat "$report")"
if [[ "$result" != PASS ]]; then
    echo "::error::Keyline file smoke test failed. $result"
    exit 1
fi
echo "Keyline file smoke test passed."
sleep 1
xcrun simctl io "$udid" screenshot "$screenshot"
test -s "$screenshot"
kill -0 "$pid"
xcrun simctl openurl "$udid" 'keyline://search?q=aster'
route="$(dirname "$report")/keyline-route.txt"
for ((i=0; i<15; i++)); do
    [[ -s "$route" ]] && break
    sleep 1
done
[[ -s "$route" && "$(cat "$route")" == PASS ]] || { echo "::error::Search deep link did not select Aster Report.txt"; exit 1; }
sleep 1
search="${screenshot%.png}-search.png"
xcrun simctl io "$udid" screenshot "$search"
test -s "$search"
# A successful URL request alone would not catch a startup or routing crash.
kill -0 "$pid"
echo "captured=true" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "Keyline passed its file smoke test and stayed running after keyline://search?q=aster on $model ($runtime)." >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
