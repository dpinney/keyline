#!/usr/bin/env bash
# Build, sign, install and open the development build on a paired iPhone.
set -euo pipefail

usage() {
    echo 'Usage: bash script/install_iphone.sh [--team ABCDE12345] [--device IPHONE_UDID]'
    echo 'Defaults to DEVELOPMENT_TEAM, then the configured Xcode team, then a local Apple Development team.'
}
fail() { echo "Keyline: $*" >&2; exit 1; }
step() { echo "Keyline step: $*"; }

team=${DEVELOPMENT_TEAM:-}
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
[[ -z "$team" || "$team" =~ ^[A-Z0-9]{10}$ ]] || fail "DEVELOPMENT_TEAM must be a 10-character Apple team ID."

[[ $(uname -s) == Darwin ]] || fail "Install Keyline from a Mac with Xcode."
if ! xcrun --find devicectl >/dev/null 2>&1; then
    # A Mac can have full Xcode installed while xcode-select points to the
    # standalone tools. Try the standard location for this process only.
    if [[ -z ${DEVELOPER_DIR:-} ]]; then export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; fi
    xcrun --find devicectl >/dev/null 2>&1 ||
        fail "Install and open Xcode 16+ and select it in Xcode Settings → Locations → Command Line Tools."
fi
command -v python3 >/dev/null || fail "Install the Python 3 command-line tools to read Xcode's device list."

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
derived="${KEYLINE_DERIVED_DATA:-$root/DerivedData/iPhone}"
app="$derived/Build/Products/Debug-iphoneos/Keyline.app"
build=(xcodebuild -quiet -project "$root/Keyline.xcodeproj" -scheme Keyline
       -configuration Debug -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$derived")

step "Finding your iPhone"
selection=$(python3 - "$requested" "$team" "${build[@]}" <<'PY'
import hashlib, json, os, re, ssl, subprocess, sys

gui = os.environ.get("KEYLINE_INSTALLER_GUI") == "1"
requested, team = sys.argv[1].upper(), sys.argv[2]

def fail(message):
    sys.exit("Keyline: " + message)

def output(*cmd, **kwargs):
    try:
        return subprocess.check_output(cmd, text=True, **kwargs)
    except (OSError, subprocess.CalledProcessError):
        fail(f"Could not read signing information from {cmd[0]}.")

def choose(prompt, options):
    # Device names are data. Never insert them into AppleScript source.
    script = """on run argv
    set picked to choose from list (items 2 thru -1 of argv) with title "Install Keyline" with prompt (item 1 of argv) OK button name "Continue"
    if picked is false then return ""
    return item 1 of picked
end run"""
    try:
        answer = subprocess.check_output(["osascript", "-", prompt, *options], input=script, text=True).rstrip("\n")
    except (OSError, subprocess.CalledProcessError):
        fail("Could not display the selection window. Try again from your Mac.")
    if not answer:
        fail("Installation cancelled.")
    if answer not in options:
        fail("Selection is no longer available. Try again.")
    return options[answer]

# Match the hardware UDID used by both xcodebuild and devicectl. A paired
# simulator, unavailable device or iPad must never become the fallback.
try:
    devices = json.loads(subprocess.check_output(["xcrun", "xcdevice", "list", "--timeout", "5"]))
except (OSError, subprocess.CalledProcessError, ValueError):
    fail("Could not read the device list. Open Xcode and check that your iPhone is paired.")
phones = {}
for d in devices:
    if (d.get("platform") == "com.apple.platform.iphoneos"
            and d.get("simulator") is False and d.get("available") is True
            and (d.get("modelCode") or d.get("modelName") or "").startswith("iPhone")
            and re.fullmatch(r"[A-Fa-f0-9-]+", d.get("identifier") or "")):
        phones[d["identifier"].upper()] = d
if not phones:
    fail("Connect and unlock your iPhone, trust this Mac, pair in Xcode, and enable Developer Mode in Settings → Privacy & Security.")

def phone_name(d):
    # A user-defined device name must not create extra log or status lines.
    return "".join(c for c in (d.get("name") or "") if c.isprintable()).strip() or "iPhone"

if not requested and len(phones) > 1 and gui:
    requested = choose("Choose your iPhone.", {f"{phone_name(d)} ({k})": k for k, d in phones.items()})
if (requested and requested not in phones) or (not requested and len(phones) > 1):
    for key, d in phones.items():
        print(phone_name(d), "--device", key, file=sys.stderr)
    fail("Select an available iPhone with --device UDID.")
phone = phones[requested] if requested else next(iter(phones.values()))
udid = phone["identifier"]
print("Building for", phone_name(phone), file=sys.stderr)
print("Keyline step: Checking signing", file=sys.stderr, flush=True)

# Respect the actual target settings, including conditional xcconfig overrides.
# The parenthesized ID in an identity's display name can belong to the person.
# Match valid signing identities to public certificates and read the team from OU.
def signing_team():
    settings = json.loads(output(*sys.argv[3:], "-destination", "platform=iOS,id=" + udid, "-showBuildSettings", "-json"))
    targets = [t["buildSettings"] for t in settings if t.get("target") == "Keyline"]
    if len(targets) != 1:
        fail("Could not identify the Keyline target settings.")
    if targets[0].get("DEVELOPMENT_TEAM", "").strip():
        return ""  # Let Xcode apply the project's own team.

    identities = output("security", "find-identity", "-v", "-p", "codesigning")
    valid = set(re.findall(r'^\s*\d+\)\s+([0-9A-F]{40})\s+"APPLE DEVELOPMENT:', identities.upper(), re.M))
    if not valid:
        if gui:
            fail("Open Keyline.xcodeproj in Xcode. Sign in under Settings → Apple Accounts. Select the Keyline target → Signing & Capabilities, choose a team, then retry.")
        return ""  # Leave first-time CLI provisioning to Xcode.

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
        fail("Could not verify every Apple Development team. Select a team in Xcode or pass --team TEAM_ID.")
    if len(teams) > 1:
        if gui:
            return choose("Choose your Apple Development team.", {key: key for key in sorted(teams)})
        fail("Select a team with --team TEAM_ID. Available teams include " + ", ".join(sorted(teams)) + ".")
    return teams.pop()

print(udid, team or signing_team())
PY
)
read -r udid team <<< "$selection"
build+=(-destination "platform=iOS,id=$udid" -allowProvisioningUpdates -allowProvisioningDeviceRegistration)
if [[ -n "$team" ]]; then
    echo "Using Apple Development team $team."
    build+=("DEVELOPMENT_TEAM=$team")
fi
step "Building Keyline"
"${build[@]}" build ||
    fail "Build failed. For signing errors, open Keyline.xcodeproj in Xcode and check the team and bundle ID under Signing & Capabilities."

[[ -f "$app/embedded.mobileprovision" ]] && codesign --verify --deep --strict "$app" ||
    fail "The app is missing a valid development signature or profile. Check Signing & Capabilities in Xcode."
bundle=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")
[[ -n "$bundle" ]] || fail "Could not read the development app bundle identifier."
step "Installing on iPhone"
xcrun devicectl device install app --device "$udid" "$app" ||
    fail "Install failed. Unlock the iPhone and check pairing and provisioning in Xcode."

# Xcode may reuse a profile. Report the actual expiry and team when present,
# without making successful installation depend on these hints.
python3 - "$app/embedded.mobileprovision" "$bundle" <<'PY' || true
import datetime, os, plistlib, re, subprocess, sys

try:
    raw = subprocess.check_output(["security", "cms", "-D", "-i", sys.argv[1]], stderr=subprocess.DEVNULL)
    profile = plistlib.loads(raw)
except (OSError, subprocess.CalledProcessError, ValueError, plistlib.InvalidFileException):
    sys.exit(0)
if not isinstance(profile, dict):
    sys.exit(0)
teams = profile.get("TeamIdentifier")
if (os.environ.get("KEYLINE_INSTALLER_GUI") == "1" and isinstance(teams, list) and teams
        and isinstance(teams[0], str) and re.fullmatch(r"[A-Z0-9]{10}", teams[0])
        and re.fullmatch(r"[A-Za-z0-9.-]+", sys.argv[2])):
    print("Keyline signing:", teams[0], sys.argv[2])
expiry = profile.get("ExpirationDate")
if isinstance(expiry, datetime.datetime):
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=datetime.timezone.utc)
    print("Keyline profile expires:", expiry.astimezone().strftime("%b %d, %Y at %I:%M %p %Z"))
PY
step "Opening Keyline"
if ! xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle"; then
    if [[ ${KEYLINE_INSTALLER_GUI:-} == 1 ]]; then
        echo "Keyline installed: Open Keyline on your iPhone."
        exit 0
    fi
    fail "Installed but could not launch. Unlock the iPhone, check Developer Mode and open Keyline on the phone."
fi
echo "Launched Keyline ($bundle) on your iPhone."
