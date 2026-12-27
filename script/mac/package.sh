#!/bin/bash
# Add the independent Launch Services helper only to the downloadable Mac app.
# The installer carries a byte-for-byte copy of that ZIP and its digest.
set -euo pipefail
app="$1"
output="$2"
work="$(mktemp -d "${TMPDIR:-/tmp}/KeylineUpdate.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
helper="$app/Contents/Helpers/Keyline Updater.app"
installer="$work/Install Keyline.app"
archive="$output/Keyline-macOS-arm64.zip"
swiftc -target arm64-apple-macos14.0 -O -parse-as-library script/mac/{Installation,Updater,GitHubRelease}.swift -o "$work/KeylineUpdater"

tool() {
    local bundle="$1" role="$2" resources="$1/Contents/Resources"
    mkdir -p "$bundle/Contents/MacOS" "$resources"
    cp "$work/KeylineUpdater" "$bundle/Contents/MacOS/KeylineUpdater"
    cp script/mac/sign.sh "$resources/sign.sh"
    cp Configuration/Keyline.macOS-Local.entitlements "$resources/Keyline.entitlements"
    cp "$app/Contents/Resources/AppIcon.icns" "$resources/AppIcon.icns"
    if [[ "$role" == installer ]]; then cp "$archive" "$resources/Keyline.zip"; fi
    python3 - "$app" "$bundle" "$role" <<'PY'
import hashlib, plistlib, sys
from pathlib import Path
app, tool, role = sys.argv[1:]
main = plistlib.loads((Path(app)/'Contents/Info.plist').read_bytes())
info = {key: main[key] for key in ('CFBundleVersion', 'CFBundleShortVersionString', 'LSMinimumSystemVersion')}
info.update(CFBundleIdentifier='org.pinney.keyline.' + role, CFBundleName=Path(tool).stem,
            CFBundleExecutable='KeylineUpdater', CFBundlePackageType='APPL',
            CFBundleIconFile='AppIcon', LSUIElement=True, NSHighResolutionCapable=True)
if role == 'installer':
    info['KeylineSHA256'] = hashlib.sha256((Path(tool)/'Contents/Resources/Keyline.zip').read_bytes()).hexdigest()
else:
    info['CFBundleURLTypes'] = [dict(CFBundleTypeRole='Editor', CFBundleURLSchemes=['keyline-update'])]
(Path(tool)/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
PY
    codesign --force --sign - "$bundle"
    codesign --verify --deep --strict "$bundle"
}

tool "$helper" updater
codesign --force --sign - --entitlements Configuration/Keyline.macOS-Local.entitlements "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$archive"
tool "$installer" installer
ditto -c -k --keepParent "$installer" "$output/Keyline-Mac-Installer.zip"
ditto -x -k "$output/Keyline-Mac-Installer.zip" "$work/check"
codesign --verify --strict --deep "$work/check/Install Keyline.app"
cmp "$archive" "$work/check/Install Keyline.app/Contents/Resources/Keyline.zip"
