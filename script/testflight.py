"""Check a Keyline device archive. Only an explicit main dispatch may upload it."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

from verify_iphone import verify


def check_archive(archive):
    metadata = plistlib.loads((archive / "Info.plist").read_bytes())
    path = metadata.get("ApplicationProperties", {}).get("ApplicationPath")
    if path != "Applications/Keyline.app":
        raise SystemExit("Select a Keyline iPhone Xcode archive.")
    app = archive / "Products" / path
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != "org.pinney.keyline" or info["CFBundleSupportedPlatforms"] != ["iPhoneOS"]:
        raise SystemExit("Expected the org.pinney.keyline iPhoneOS app.")
    if "KEYLINE_GOOGLE_CLIENT_ID" in os.environ:
        expected = os.environ["KEYLINE_GOOGLE_CLIENT_ID"] or "unconfigured.apps.googleusercontent.com"
        if info.get("GIDClientID") != expected:
            raise SystemExit("The archive uses a different Google Drive client. Rebuild before uploading.")
    verify(app)
    print(f"Checked {info['CFBundleIdentifier']} {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}).")


def require_dispatch():
    if (os.environ.get("GITHUB_EVENT_NAME") != "workflow_dispatch"
            or os.environ.get("GITHUB_REPOSITORY") != "dpinney/keyline"
            or os.environ.get("GITHUB_REF") != "refs/heads/main"):
        raise SystemExit("TestFlight requires a manual run on main.")
    inputs = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text()).get("inputs", {})
    if inputs.get("testflight") not in ("true", True) or any(
            inputs.get(name) not in ("false", False, None) for name in ("iphone_only", "testflight_status")):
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
    Only the host can read both groups, with its original group still first.
    """
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SystemExit("Invalid team for Keychain groups.")
    host = f"{team}.org.pinney.keyline"
    share = host + ".Share"
    plugin = app / "PlugIns" / "KeylineShare.appex"
    for bundle, groups in [(plugin, [share]), (app, [host, share])]:
        entitlements = {
            "application-identifier": groups[0],
            "com.apple.developer.team-identifier": team,
            "keychain-access-groups": groups,
        }
        path = directory / (bundle.name + ".plist")
        path.write_bytes(plistlib.dumps(entitlements))
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                        "--entitlements", str(path), str(bundle)], check=True)
        output = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", ":-", str(bundle)],
                                check=True, stdout=subprocess.PIPE)
        if plistlib.loads(output.stdout) != entitlements:
            raise SystemExit("Unexpected Keychain permissions in the iPhone archive.")
    print("Checked separate Keychain groups for Keyline and Share.")


def upload(archive):
    require_dispatch()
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
        prepare_keychain_access(archive / "Products/Applications/Keyline.app", team, directory)
        key_path = directory / f"AuthKey_{key_id}.p8"
        with os.fdopen(os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as stream:
            stream.write(key + "\n")
        options = directory / "ExportOptions.plist"
        options.write_bytes(plistlib.dumps({
            "method": "app-store-connect",
            "destination": "upload",
            "signingStyle": "automatic",
            "teamID": team,
            "testFlightInternalTestingOnly": True,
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
    args = parser.parse_args()
    check_archive(args.archive)
    if args.upload:
        upload(args.archive)
        print("Upload finished. Check processing and export compliance in App Store Connect > TestFlight.")
    else:
        help_text = subprocess.check_output(["xcodebuild", "-help"], stderr=subprocess.STDOUT, text=True)
        if "testFlightInternalTestingOnly" not in help_text:
            raise SystemExit("Use an Xcode version with the TestFlight Internal Only export option.")
        print("Xcode supports internal-only distribution. No Apple credentials used or build uploaded.")
