#!/usr/bin/env bash
# Build, sign, install and open the development build on a paired iPhone.
set -euo pipefail

usage() {
    echo 'Usage: bash script/install_iphone.sh [--team ABCDE12345] [--device IPHONE_UDID]'
    echo 'Defaults to the configured Xcode team, then a single local Apple Development team.'
}
fail() { echo "Keyline: $*" >&2; exit 1; }

team=""
requested=""
while (( $# )); do
    case "$1" in
        --team)
            [[ ${2:-} =~ ^[A-Z0-9]{10}$ ]] || fail "Use your 10-character Apple team ID with --team."
            team="$2"; shift 2 ;;
        --device)
            [[ ${2:-} =~ ^[0-9A-Fa-f-]+$ ]] || fail "Supply the iPhone UDID after --device."
            requested="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

[[ $(uname -s) == Darwin ]] && xcrun --find devicectl >/dev/null 2>&1 ||
    fail "Use a Mac with full Xcode 16+ selected in Xcode Settings → Locations → Command Line Tools."
command -v python3 >/dev/null || fail "Install the Python 3 command-line tools to read Xcode's device list."

# Match the hardware UDID used by both xcodebuild and devicectl. A paired
# simulator, unavailable device or iPad must never become the fallback.
udid=$(xcrun xcdevice list --timeout 5 | python3 -c '
import json, re, sys
try:
    devices = json.load(sys.stdin)
except ValueError:
    sys.exit("Could not read the device list. Check xcrun xcdevice list in Terminal.")
phones = {}
for d in devices:
    if (d.get("platform") == "com.apple.platform.iphoneos"
            and d.get("simulator") is False and d.get("available") is True
            and (d.get("modelCode") or d.get("modelName") or "").startswith("iPhone")
            and re.fullmatch(r"[A-Fa-f0-9-]+", d.get("identifier") or "")):
        phones[d["identifier"].upper()] = d
requested = sys.argv[1].upper()
if not phones:
    sys.exit("No iPhone available. Connect and unlock it, trust this Mac, pair in Xcode, and enable Developer Mode in Settings → Privacy & Security.")
if (requested and requested not in phones) or (not requested and len(phones) > 1):
    for key, d in phones.items():
        print(d.get("name", "iPhone"), "--device", key, file=sys.stderr)
    sys.exit("Select an available iPhone with --device UDID.")
phone = phones[requested] if requested else next(iter(phones.values()))
print("Building for", phone.get("name", "iPhone"), file=sys.stderr)
print(phone["identifier"])
' "$requested")

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
derived="$root/DerivedData/iPhone"
app="$derived/Build/Products/Debug-iphoneos/Keyline.app"
build=(xcodebuild -quiet -project "$root/Keyline.xcodeproj" -scheme Keyline
       -configuration Debug -destination "platform=iOS,id=$udid" -derivedDataPath "$derived")

# Respect the actual target settings, including conditional xcconfig overrides.
# The parenthesized ID in an identity's display name can belong to the person.
# Match valid signing identities to public certificates and read the team from OU.
if [[ -z "$team" && -z "${DEVELOPMENT_TEAM:-}" ]]; then
    team=$(python3 - "${build[@]}" <<'PY'
import hashlib, json, re, ssl, subprocess, sys

def output(*cmd, **kwargs):
    try:
        return subprocess.check_output(cmd, text=True, **kwargs)
    except (OSError, subprocess.CalledProcessError):
        sys.exit(f"Could not read signing information from {cmd[0]}.")

settings = json.loads(output(*sys.argv[1:], "-showBuildSettings", "-json"))
targets = [t["buildSettings"] for t in settings if t.get("target") == "Keyline"]
if len(targets) != 1:
    sys.exit("Could not identify the Keyline target settings.")
if targets[0].get("DEVELOPMENT_TEAM", "").strip():
    sys.exit(0)

identities = output("security", "find-identity", "-v", "-p", "codesigning")
valid = set(re.findall(r'^\s*\d+\)\s+([0-9A-F]{40})\s+"APPLE DEVELOPMENT:', identities.upper(), re.M))
if not valid:
    sys.exit(0)  # Leave first-time provisioning to Xcode.

pems = output("security", "find-certificate", "-a", "-c", "Apple Development:", "-p")
teams = set()
for pem in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pems, re.S):
    fingerprint = hashlib.sha1(ssl.PEM_cert_to_DER_cert(pem)).hexdigest().upper()
    if fingerprint not in valid:
        continue
    subject = output("openssl", "x509", "-noout", "-subject", "-nameopt", "sep_multiline", input=pem + "\n")
    units = re.findall(r"^\s*OU\s*=\s*([A-Z0-9]{10})\s*$", subject, re.M)
    if len(units) == 1:
        teams.add(units[0])
        valid.remove(fingerprint)
if valid:
    sys.exit("Could not verify every Apple Development team.")
if len(teams) != 1:
    sys.exit("Multiple Apple Development teams: " + ", ".join(sorted(teams)))
print(teams.pop())
PY
    ) || fail "Could not determine one signing team. Select your team in Xcode or pass --team TEAM_ID."
    if [[ -n "$team" ]]; then echo "Using Apple Development team $team."; fi
fi
build+=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration)
if [[ -n "$team" ]]; then build+=("DEVELOPMENT_TEAM=$team"); fi
"${build[@]}" build ||
    fail "Build failed. For signing errors, sign in to Xcode, check --team and choose an available PRODUCT_BUNDLE_IDENTIFIER in Configuration/Local.xcconfig."

[[ -f "$app/embedded.mobileprovision" ]] && codesign --verify --deep --strict "$app" ||
    fail "The app is missing a valid development signature or profile. Check Signing & Capabilities in Xcode."
bundle=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")
[[ -n "$bundle" ]] || fail "Could not read the development app bundle identifier."
xcrun devicectl device install app --device "$udid" "$app" ||
    fail "Install failed. Unlock the iPhone and check pairing and provisioning in Xcode."
xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle" ||
    fail "Installed but could not launch. Unlock the iPhone, check Developer Mode and open Keyline on the phone."
echo "Launched Keyline ($bundle) on your iPhone."
