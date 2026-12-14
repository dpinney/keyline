#!/bin/bash
# Build a standalone Mac helper that signs and installs Keyline locally in Xcode.
set -euo pipefail

archive="${1:?Pass the destination zip path}"
[[ "$archive" = /* ]] || archive="$PWD/$archive"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/KeylineInstaller.XXXXXX")"
trap 'rm -rf "$work"' EXIT

name="Keyline iPhone Installer.app"
bundle="$work/$name"
resources="$bundle/Contents/Resources"
project="$work/project"
mkdir -p "$resources" "$bundle/Contents/MacOS" "$project"

# Only ship inputs from this commit. Avoid local credentials, signing overrides,
# generated builds and Xcode user state, even on a developer's own Mac.
git archive --format=tar HEAD -- \
    Keyline.xcodeproj/project.pbxproj Keyline.xcodeproj/xcshareddata/xcschemes \
    Configuration/Assets.xcassets Configuration/Defaults.xcconfig Configuration/Info.plist \
    Configuration/PrivacyInfo.xcprivacy 'Configuration/*.entitlements' \
    'Sources/*.swift' 'UITests/*.swift' script/install_iphone.sh | tar -xf - -C "$project"

# Ask Xcode for the exact target version and resolve dependencies without
# requiring a signing account, iPhone simulator, or a Mac build of Keyline.
xcodebuild -quiet -project Keyline.xcodeproj -scheme Keyline -configuration Release \
    -destination 'generic/platform=iOS' -showBuildSettings -json CODE_SIGNING_ALLOWED=NO > "$work/settings.json"
lock=Keyline.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
if [[ -s "$lock" ]]; then
    mkdir -p "$project/$(dirname "$lock")"
    cp "$lock" "$project/$lock"
fi
if [[ -n "${KEYLINE_GOOGLE_CLIENT_ID:-}" ]]; then
    # Generate a new override from the validated public iOS client ID. Isolate
    # both the environment file and temporary directory from other CI steps.
    (
        cd "$project"
        XCODE_XCCONFIG_FILE= GITHUB_ENV="$work/env" RUNNER_TEMP="$work" \
            bash "$OLDPWD/script/configure_google.sh"
        config=$(sed -n 's/^XCODE_XCCONFIG_FILE=//p' "$work/env")
        [[ "$config" == "$work"/Keyline-Google.*/Google.xcconfig ]]
        cp "$config" Configuration/Local.xcconfig
    )
fi
ditto -c -k --norsrc "$project" "$resources/Project.zip"

mkdir "$work/AppIcon.iconset"
for size in 16 32 128 256 512; do
    src="$project/Configuration/Assets.xcassets/AppIcon.appiconset/Keyline-$size"
    dst="$work/AppIcon.iconset/icon_${size}x${size}"
    cp "$src@1x.png" "$dst.png"
    cp "$src@2x.png" "$dst@2x.png"
done
iconutil -c icns "$work/AppIcon.iconset" -o "$resources/AppIcon.icns"

python3 - "$work/settings.json" "$bundle/Contents/Info.plist" "$(git rev-parse --short=12 HEAD)" <<'PY'
import json, plistlib, sys
with open(sys.argv[1]) as f:
    app, = (row["buildSettings"] for row in json.load(f) if row.get("target") == "Keyline")
with open(sys.argv[2], "wb") as f:
    plistlib.dump({
        "CFBundleName": "Keyline iPhone Installer",
        "CFBundleDisplayName": "Keyline iPhone Installer",
        "CFBundleExecutable": "KeylineInstaller",
        "CFBundleIdentifier": "org.pinney.keyline.iphoneinstaller",
        "CFBundlePackageType": "APPL",
        "CFBundleIconFile": "AppIcon.icns",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleShortVersionString": app["MARKETING_VERSION"],
        "CFBundleVersion": app["CURRENT_PROJECT_VERSION"],
        "KeylineRevision": sys.argv[3],
        "LSMinimumSystemVersion": "14.0",
        "NSHighResolutionCapable": True,
        "NSPrincipalClass": "NSApplication",
    }, f)
PY

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 -O -target arm64-apple-macosx14.0 \
    script/InstallerProject.swift script/iPhoneInstaller.swift -o "$bundle/Contents/MacOS/KeylineInstaller"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --deep --strict "$bundle"
ditto -c -k --sequesterRsrc --keepParent "$bundle" "$work/Installer.zip"

# Smoke-test the exact download, away from the repository and build products.
ditto -x -k "$work/Installer.zip" "$work/unpacked"
unpacked="$work/unpacked/$name"
codesign --verify --deep --strict "$unpacked"
executable="$unpacked/Contents/MacOS/KeylineInstaller"
lipo "$executable" -verify_arch arm64
(
    cd "$work/unpacked"
    "$executable" --self-test
    "$executable" > "$work/launch.log" 2>&1 &
    pid=$!
    sleep 4
    if ! kill -0 "$pid" 2>/dev/null; then
        cat "$work/launch.log"
        exit 1
    fi
    kill "$pid"
    wait "$pid" || true
)
mv "$work/Installer.zip" "$archive"
shasum -a 256 "$archive"
