"""Check a Keyline device archive. Only an explicit main dispatch may upload it."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

from verify_iphone import verify, EXTENSIONS

CONFIG = Path(__file__).resolve().parents[1] / "Configuration"


def google_client():
    override = os.environ.get("KEYLINE_GOOGLE_CLIENT_ID", "")
    if override:
        return override
    text = (CONFIG / "Defaults.xcconfig").read_text()
    match = re.search(r"^KEYLINE_GOOGLE_CLIENT_ID = ([0-9]+-[A-Za-z0-9]+\.apps\.googleusercontent\.com)$", text, re.M)
    if not match:
        raise SystemExit("Missing the default public Google iOS client.")
    return match[1]


def verify_google(info):
    client = google_client()
    scheme = ".".join(reversed(client.split(".")))
    if info.get("GIDClientID") != client or not any(
        scheme in item.get("CFBundleURLSchemes", []) for item in info.get("CFBundleURLTypes", [])
    ):
        raise SystemExit("The archive uses a different Google Drive client or callback. Rebuild before uploading.")


def check_archive(archive):
    metadata = plistlib.loads((archive / "Info.plist").read_bytes())
    path = metadata.get("ApplicationProperties", {}).get("ApplicationPath")
    if path != "Applications/Keyline.app":
        raise SystemExit("Select a Keyline iPhone Xcode archive.")
    app = archive / "Products" / path
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != "org.pinney.keyline" or info["CFBundleSupportedPlatforms"] != ["iPhoneOS"]:
        raise SystemExit("Expected the org.pinney.keyline iPhoneOS app.")
    verify_google(info)
    verify(app)
    print(f"Checked {info['CFBundleIdentifier']} {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}).")


def check_mac_archive(archive):
    props = plistlib.loads((archive / "Info.plist").read_bytes()).get("ApplicationProperties", {})
    if props.get("ApplicationPath") != "Applications/Keyline.app":
        raise SystemExit("Select a Keyline Mac Xcode archive.")
    root = archive / "Products" / props["ApplicationPath"] / "Contents"
    info = plistlib.loads((root / "Info.plist").read_bytes())
    if (info.get("CFBundleIdentifier") != "org.pinney.keyline"
            or info.get("CFBundleSupportedPlatforms") != ["MacOSX"]
            or info.get("LSApplicationCategoryType") != "public.app-category.utilities"
            or info.get("ITSAppUsesNonExemptEncryption") is not False
            or info.get("KeylineTestFlight") is not True or "KeylineLocalUpdates" in info
            or (root / "Helpers").exists() or (root / "PlugIns").exists()):
        raise SystemExit("Expected the native Mac app for TestFlight without the GitHub updater.")
    verify_google(info)
    for file in (root / "MacOS/Keyline", root / "Resources/AppIcon.icns",
                 archive / "dSYMs/Keyline.app.dSYM/Contents/Resources/DWARF/Keyline"):
        if not file.is_file() or not file.stat().st_size:
            raise SystemExit("Missing executable, Mac icon or dSYM.")
    print(f"Checked native Mac {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}).")


def require_dispatch(mac=False):
    if (os.environ.get("GITHUB_EVENT_NAME") != "workflow_dispatch"
            or os.environ.get("GITHUB_REPOSITORY") != "dpinney/keyline"
            or os.environ.get("GITHUB_REF") != "refs/heads/main"):
        raise SystemExit("TestFlight requires a manual run on main.")
    inputs = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text()).get("inputs", {})
    requested = "mac_testflight" if mac else "testflight"
    if inputs.get(requested) not in ("true", True) or any(
            value not in ("false", False, None) for name, value in inputs.items() if name != requested):
        raise SystemExit("Select the TestFlight option only.")


def required(name, pattern):
    value = os.environ.get(name, "").strip()
    if not re.fullmatch(pattern, value):
        raise SystemExit(f"Check {name} in the testflight GitHub environment.")
    return value


def prepare_keychain_access(app, team, directory):
    """Carry entitlements through Xcode export of a CODE_SIGNING_ALLOWED=NO archive.

    Xcode reads requested entitlements from the archived signatures. These
    temporary signatures use no identity. Xcode replaces them during export.
    Keep the original app group for existing Drive and Fastmail credentials.
    """
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SystemExit("Invalid team for Keychain groups.")
    def sign(bundle, identifier, is_app=False):
        identity = f"{team}.{identifier}"
        entitlements = {
            "application-identifier": identity,
            "com.apple.developer.team-identifier": team,
            "com.apple.security.application-groups": ["group.org.pinney.KeylineKeyboard"],
        }
        if is_app:
            entitlements["keychain-access-groups"] = [identity]
        path = directory / (bundle.name + ".plist")
        path.write_bytes(plistlib.dumps(entitlements))
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                        "--entitlements", str(path), str(bundle)], check=True)
        saved = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(bundle)],
                               check=True, stdout=subprocess.PIPE)
        if plistlib.loads(saved.stdout) != entitlements:
            raise SystemExit("Unexpected permissions in " + bundle.name)

    # Sign from the inside out. Neither extension receives the host Keychain group.
    for name, (suffix, _) in EXTENSIONS.items():
        sign(app / "PlugIns" / (name + ".appex"), "org.pinney.keyline." + suffix)
    sign(app, "org.pinney.keyline", is_app=True)
    print("Verified the shared catalog group and isolated account Keychain.")


def prepare_mac_access(app, team, directory):
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SystemExit("Invalid team for Mac app identifier.")
    # The archive conveys the sandbox capabilities to Xcode. Cloud distribution
    # replaces this temporary ad hoc signature during export.
    path = directory / "mac.plist"
    identifier = team + ".org.pinney.keyline"
    entitlements = plistlib.loads((CONFIG / "Keyline.macOS.entitlements").read_bytes())
    entitlements["com.apple.application-identifier"] = identifier
    entitlements["com.apple.developer.team-identifier"] = team
    entitlements["keychain-access-groups"] = [identifier]
    path.write_bytes(plistlib.dumps(entitlements))
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                    "--options", "runtime", "--entitlements", str(path), str(app)], check=True)
    saved = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", ":-", str(app)],
                           check=True, stdout=subprocess.PIPE)
    if plistlib.loads(saved.stdout) != entitlements:
        raise SystemExit("Unexpected Mac sandbox or Keychain permissions.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)


def upload(archive, *, mac=False):
    require_dispatch(mac)
    _export(archive, mac=mac, internal=True)


def upload_ios_candidate(archive):
    """An upload is not a submission. This path cannot publish an app."""
    if (os.environ.get("GITHUB_REPOSITORY") != "dpinney/keyline"
            or os.environ.get("GITHUB_REF") != "refs/heads/main"
            or os.environ.get("GITHUB_WORKFLOW") != "Keyline iOS review candidate"
            or os.environ.get("VERIFIED_MANUAL_RELEASE") != "true"):
        raise SystemExit("Only the main review workflow can export an iOS candidate.")
    check_archive(archive)
    info = plistlib.loads((archive / "Products/Applications/Keyline.app/Info.plist").read_bytes())
    if info["CFBundleShortVersionString"] != "1.0":
        raise SystemExit("Expected the initial 1.0 release.")
    _export(archive, mac=False, internal=False)


def _export(archive, *, mac, internal):
    team = required("APPLE_TEAM_ID", r"[A-Z0-9]{10}")
    key_id = required("ASC_KEY_ID", r"[A-Z0-9]{10}")
    issuer = required("ASC_ISSUER_ID", r"(?i)[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
    # The .p8 is only available for this step. Keep it out of subprocess
    # environments, arguments, logs, the checkout and downloadable artifacts.
    key = os.environ.pop("ASC_PRIVATE_KEY", "").strip().replace("\r\n", "\n")
    if not re.fullmatch(r"-----BEGIN PRIVATE KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PRIVATE KEY-----", key):
        raise SystemExit("Set ASC_PRIVATE_KEY to the contents of Apple's .p8 file in the testflight environment.")

    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as work:
        directory = Path(work)
        prepare = prepare_mac_access if mac else prepare_keychain_access
        prepare(archive / "Products/Applications/Keyline.app", team, directory)
        key_path = directory / f"AuthKey_{key_id}.p8"
        with os.fdopen(os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
            stream.write(key + "\n")
        options = directory / "ExportOptions.plist"
        options.write_bytes(plistlib.dumps({
            "method": "app-store-connect",
            "destination": "upload",
            "signingStyle": "automatic",
            "teamID": team,
            "testFlightInternalTestingOnly": internal,
            "manageAppVersionAndBuildNumber": True,
            "uploadSymbols": True,
        }))
        subprocess.run([
            "xcodebuild", "-exportArchive", "-archivePath", str(archive),
            "-exportPath", str(directory / "Export"), "-exportOptionsPlist", str(options),
            "-allowProvisioningUpdates", "-authenticationKeyPath", str(key_path),
            "-authenticationKeyID", key_id, "-authenticationKeyIssuerID", issuer,
        ], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--upload", action="store_true", help="Sign and upload for internal testing on GitHub.")
    parser.add_argument("--mac", action="store_true")
    args = parser.parse_args()
    (check_mac_archive if args.mac else check_archive)(args.archive)
    if args.upload:
        upload(args.archive, mac=args.mac)
        print("Upload finished. Check processing and export compliance in App Store Connect > TestFlight.")
    else:
        help_text = subprocess.check_output(["xcodebuild", "-help"], stderr=subprocess.STDOUT, text=True)
        if "testFlightInternalTestingOnly" not in help_text:
            raise SystemExit("Use an Xcode version with the TestFlight Internal Only export option.")
        print("Xcode supports internal-only distribution. No Apple credentials used or build uploaded.")
