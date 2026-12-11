#!/bin/bash
# CI only. Keep the checked-out configuration and developer overrides intact.
set +x
set -euo pipefail
export LC_ALL=C

if [[ "${1:-}" == --verify ]]; then
    # Check the built app, including configuration inherited by the simulator.
    config="${XCODE_XCCONFIG_FILE:-}"
    [[ "$config" == "${RUNNER_TEMP:-}"/Keyline-Google.*/Google.xcconfig ]] || exit 0
    python3 - "$config" "${2:?Expected the built Info.plist}" <<'PY'
import plistlib, sys

with open(sys.argv[1], encoding="ascii") as f:
    client = f.readline().strip().split(" = ")[1]
with open(sys.argv[2], "rb") as f:
    info = plistlib.load(f)
scheme = ".".join(reversed(client.split(".")))
if info.get("GIDClientID") != client or not any(
    scheme in entry.get("CFBundleURLSchemes", []) for entry in info.get("CFBundleURLTypes", [])
):
    sys.exit("Keyline did not embed the configured Google client and callback scheme.")
PY
    exit 0
fi

client="${KEYLINE_GOOGLE_CLIENT_ID:-}"
[[ -n "$client" ]] || exit 0
if [[ ${#client} -gt 255 || ! "$client" =~ ^[0-9]+-[a-zA-Z0-9]+\.apps\.googleusercontent\.com$ ]]; then
    echo 'KEYLINE_GOOGLE_CLIENT_ID must be the public iOS OAuth client ID ending in .apps.googleusercontent.com.' >&2
    exit 1
fi
if [[ -n "${XCODE_XCCONFIG_FILE:-}" ]]; then
    echo 'An Xcode configuration override is already active. Refusing to replace it.' >&2
    exit 1
fi

# Xcode applies this override to every subsequent xcodebuild in the job.
: "${GITHUB_ENV:?Run this script from GitHub Actions}"
directory="$(mktemp -d "${RUNNER_TEMP:?}/Keyline-Google.XXXXXX")"
config="$directory/Google.xcconfig"
{
    printf 'KEYLINE_GOOGLE_CLIENT_ID = %s\n' "$client"
    printf 'KEYLINE_GOOGLE_URL_SCHEME = com.googleusercontent.apps.%s\n' "${client%.apps.googleusercontent.com}"
} > "$config"
printf 'XCODE_XCCONFIG_FILE=%s\n' "$config" >> "$GITHUB_ENV"
