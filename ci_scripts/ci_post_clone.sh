#!/bin/bash
# Xcode Cloud supplies the team. Keep developer workstations and GitHub builds independent.
set +x
set -euo pipefail
[[ "${CI_XCODE_CLOUD:-}" == TRUE ]] || exit 0
cd "${CI_PRIMARY_REPOSITORY_PATH:?Missing Xcode Cloud checkout}"
[[ -s Keyline.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved ]] ||
  { echo "Commit Xcode's Package.resolved before starting the build." >&2; exit 1; }
[[ "${CI_TEAM_ID:-}" =~ ^[A-Z0-9]{10}$ ]] ||
  { echo "Xcode Cloud did not supply a valid development team." >&2; exit 1; }
client="${KEYLINE_GOOGLE_CLIENT_ID:-}"
if [[ -n "$client" ]]; then
  [[ ${#client} -le 255 && "$client" =~ ^[0-9]+-[a-zA-Z0-9]+\.apps\.googleusercontent\.com$ ]] ||
    { echo "Expected the public Google iOS OAuth client ID." >&2; exit 1; }
fi
# Only create an override in this fresh checkout. Never replace a developer's local settings.
file=Configuration/Local.xcconfig
[[ ! -e "$file" && ! -L "$file" ]] || { echo "Local configuration already exists." >&2; exit 1; }
set -C
{
  printf 'DEVELOPMENT_TEAM = %s\n' "$CI_TEAM_ID"
  printf '%s\n' 'ENABLE_HARDENED_RUNTIME[sdk=macosx*] = YES'
  if [[ -n "$client" ]]; then
    printf 'KEYLINE_GOOGLE_CLIENT_ID = %s\n' "$client"
    printf 'KEYLINE_GOOGLE_URL_SCHEME = com.googleusercontent.apps.%s\n' "${client%.apps.googleusercontent.com}"
  fi
} > "$file"
