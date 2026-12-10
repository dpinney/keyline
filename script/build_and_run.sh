#!/usr/bin/env bash
set -euo pipefail

mode="${1:-run}"
case "$mode" in
    run|--debug|--logs|--telemetry|--verify) ;;
    *) echo "usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac

if [[ "$(uname -s)" != Darwin ]] || ! command -v xcodebuild >/dev/null; then
    echo "Building Keyline for macOS requires Xcode on a Mac." >&2
    exit 1
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
derived="$root/DerivedData"
app="$derived/Build/Products/Debug/Keyline.app"

/usr/bin/pkill -f '/Keyline[.]app/Contents/MacOS/Keyline$' || true
xcodebuild -project "$root/Keyline.xcodeproj" -scheme Keyline -destination "platform=macOS,arch=$(uname -m)" \
    -configuration Debug -derivedDataPath "$derived" build

if [[ "$mode" == --debug ]]; then
    /usr/bin/open -n "$app"
    xcrun lldb --attach-name Keyline
else
    /usr/bin/open -n "$app"
    case "$mode" in
        --logs|--telemetry) /usr/bin/log stream --info --style compact --predicate 'process == "Keyline"' ;;
        --verify) sleep 1; /usr/bin/pgrep -x Keyline ;;
    esac
fi
