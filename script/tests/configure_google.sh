#!/bin/bash
set -euo pipefail
script="$(cd "$(dirname "$0")"/.. && pwd)/configure_google.sh"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
cd "$temp"
export RUNNER_TEMP="$temp/runner temp"
export GITHUB_ENV="$temp/job variables"
unset KEYLINE_GOOGLE_CLIENT_ID XCODE_XCCONFIG_FILE
mkdir "$RUNNER_TEMP" Configuration
echo 'KEEP_ME = YES' > Configuration/Local.xcconfig

bash "$script"
PYTHONPATH="$(dirname "$script")" python3 -B - <<'PY'
import plistlib
from testflight import google_client

client = google_client()
scheme = ".".join(reversed(client.split(".")))
with open("default.plist", "wb") as f:
    plistlib.dump({"GIDClientID": client, "CFBundleURLTypes": [{"CFBundleURLSchemes": [scheme]}]}, f)
with open("empty.plist", "wb") as f:
    plistlib.dump({}, f)
PY
bash "$script" --verify default.plist
if bash "$script" --verify empty.plist > log 2>&1; then
    echo "Missing built-in sign-in configuration was accepted." >&2
    exit 1
fi
test ! -e "$GITHUB_ENV"

id="123456789-Abc09.apps.googleusercontent.com"
scheme="com.googleusercontent.apps.123456789-Abc09"
for bad in "$scheme" "$id.fake" "$id"$'\nOTHER=YES' '$(touch injected)' \
    '123-abc.appsXgoogleusercontent.com' '123-abc-d.apps.googleusercontent.com' \
    'unconfigured.apps.googleusercontent.com' "$(printf '%0256d' 1)$id" \
    '{"client_secret":"never-print-this"}'; do
    if KEYLINE_GOOGLE_CLIENT_ID="$bad" bash "$script" > log 2>&1; then
        echo "Accepted invalid configuration." >&2
        exit 1
    fi
    if grep -Fq -e "$bad" log; then
        echo "Configuration error included input." >&2
        exit 1
    fi
done
test ! -e "$GITHUB_ENV"
test ! -e injected
export KEYLINE_GOOGLE_CLIENT_ID="$id"
if XCODE_XCCONFIG_FILE="$temp/Configuration/Local.xcconfig" bash "$script" > log 2>&1; then
    echo "Overrode an existing Xcode configuration." >&2
    exit 1
fi
test ! -e "$GITHUB_ENV"
bash "$script" > log 2>&1
test ! -s log
test "$(cat Configuration/Local.xcconfig)" = 'KEEP_ME = YES'
unset KEYLINE_GOOGLE_CLIENT_ID
export XCODE_XCCONFIG_FILE="$(sed -n 's/^XCODE_XCCONFIG_FILE=//p' "$GITHUB_ENV")"
grep -Fxq "KEYLINE_GOOGLE_CLIENT_ID = $id" "$XCODE_XCCONFIG_FILE"
grep -Fxq "KEYLINE_GOOGLE_URL_SCHEME = $scheme" "$XCODE_XCCONFIG_FILE"

python3 - "$id" "$scheme" <<'PY'
import plistlib, sys
client, scheme = sys.argv[1:]
for name, value, callback in [("good", client, scheme), ("bad-id", "", scheme), ("bad-url", client, "")]:
    with open(name + ".plist", "wb") as f:
        plistlib.dump({"GIDClientID": value, "CFBundleURLTypes": [
            {"CFBundleURLSchemes": ["keyline"]}, {"CFBundleURLSchemes": [callback]}
        ]}, f, fmt=plistlib.FMT_BINARY)
PY
bash "$script" --verify good.plist
for bad in bad-id.plist bad-url.plist; do
    if bash "$script" --verify "$bad" > log 2>&1; then
        echo "Missed incorrect app metadata." >&2
        exit 1
    fi
    if grep -Fq -e "$id" -e "$scheme" log; then exit 1; fi
done
echo "Google build configuration tests passed."
