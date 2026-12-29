#!/bin/bash
# Build once. Make the direct download from a copy, before marking the archive
# for TestFlight. No credentials are required in the build or either smoke test.
set -euo pipefail
out="${RUNNER_TEMP:?}"
archive="$out/Keyline-Mac.xcarchive"
app="$archive/Products/Applications/Keyline.app"
xcodebuild -version
xcodebuild -quiet -project Keyline.xcodeproj -scheme Keyline -configuration Release \
    -destination 'generic/platform=macOS' -onlyUsePackageVersionsFromResolvedFile \
    -derivedDataPath "$out/Keyline" -archivePath "$archive" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
    ENABLE_HARDENED_RUNTIME=YES DEBUG_INFORMATION_FORMAT=dwarf-with-dsym archive

# Only the direct distribution copy will receive the updater helper.
direct="$out/direct/Keyline.app"
mkdir -p "$out/direct"
ditto "$app" "$direct"
plutil -insert KeylineTestFlight -bool YES "$app/Contents/Info.plist"
for bundle in "$direct" "$app"; do
    codesign --force --sign - --timestamp=none --options runtime \
        --entitlements Configuration/Keyline.macOS-Local.entitlements "$bundle"
    codesign --verify --strict --deep "$bundle"
    test "$(lipo -archs "$bundle/Contents/MacOS/Keyline")" = arm64
done
python3 -B script/testflight.py "$archive" --mac
name=$(python3 -B script/testflight_archive.py --mac --name)
ditto -c -k --keepParent "$archive" "$out/${name#filename=}"
# Both signed copies have the same executable up to their separate signatures.
test "$(dwarfdump --uuid "$app/Contents/MacOS/Keyline" | awk '{print $2}')" = \
    "$(dwarfdump --uuid "$direct/Contents/MacOS/Keyline" | awk '{print $2}')"
