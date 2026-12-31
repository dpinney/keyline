#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
hook="$root/ci_scripts/ci_post_clone.sh"
lock=Keyline.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/Configuration" "$tmp/$(dirname "$lock")"
cp "$root/$lock" "$tmp/$lock"
config="$tmp/Configuration/Local.xcconfig"
export CI_PRIMARY_REPOSITORY_PATH="$tmp" CI_TEAM_ID=ABCD123456 KEYLINE_GOOGLE_CLIENT_ID=''
CI_XCODE_CLOUD=FALSE "$hook"
test ! -e "$config"
export CI_XCODE_CLOUD=TRUE
reject() { if "$@" 2>/dev/null; then echo "Expected a rejection"; exit 1; fi; }
reject env CI_TEAM_ID=bad "$hook"
reject env KEYLINE_GOOGLE_CLIENT_ID=$'123-xyz.apps.googleusercontent.com\nOTHER=YES' "$hook"
test ! -e "$config"
"$hook"
grep -Fxq 'DEVELOPMENT_TEAM = ABCD123456' "$config"
grep -Fxq 'ENABLE_HARDENED_RUNTIME[sdk=macosx*] = YES' "$config"
! grep -q 'GOOGLE' "$config" || exit 1
cp "$config" "$tmp/initial"
reject "$hook"
cmp "$tmp/initial" "$config"
rm "$config"
KEYLINE_GOOGLE_CLIENT_ID=12-Ab3.apps.googleusercontent.com "$hook"
grep -Fxq 'KEYLINE_GOOGLE_URL_SCHEME = com.googleusercontent.apps.12-Ab3' "$config"
rm "$config" "$tmp/$lock"
reject "$hook"
echo "Cloud configuration checks passed."
