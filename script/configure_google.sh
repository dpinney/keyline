#!/bin/bash
# CI only. Keep the checked-out configuration and developer overrides intact.
set +x
set -euo pipefail
export LC_ALL=C

if [[ "${1:-}" == --verify ]]; then
    # Check the built app, including configuration inherited by the simulator.
    config="${XCODE_XCCONFIG_FILE:-}"
    if [[ -n "$config" && "$config" != "${RUNNER_TEMP:-}"/Keyline-Google.*/Google.xcconfig ]]; then
        echo "Unexpected Google configuration." >&2
        exit 1
    fi
    PYTHONPATH="$(cd "$(dirname "$0")" && pwd)" python3 -B - "$config" "${2:?Expected the built Info.plist}" <<'PY'
import os, plistlib, sys
from testflight import verify_google

if sys.argv[1]:
    with open(sys.argv[1], encoding="ascii") as config:
        os.environ["KEYLINE_GOOGLE_CLIENT_ID"] = config.readline().strip().split(" = ")[1]
with open(sys.argv[2], "rb") as info:
    verify_google(plistlib.load(info))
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
