"""Check the launch routes and privacy manifest in the built Release app."""

import json
from pathlib import Path
import plistlib
import sys


def verify(app):
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if not any("keyline" in entry.get("CFBundleURLSchemes", []) for entry in info.get("CFBundleURLTypes", [])):
        sys.exit("The built app did not register keyline://search.")

    with (app / "PrivacyInfo.xcprivacy").open("rb") as stream:
        privacy = plistlib.load(stream)
    reasons = {entry["NSPrivacyAccessedAPIType"]: entry["NSPrivacyAccessedAPITypeReasons"]
               for entry in privacy["NSPrivacyAccessedAPITypes"]}
    # Full Text checks modification dates on files the user chose in Files.
    if "3B52.1" not in reasons.get("NSPrivacyAccessedAPICategoryFileTimestamp", []):
        sys.exit("Missing privacy reason for reading metadata of user-selected files.")
    if "CA92.1" not in reasons.get("NSPrivacyAccessedAPICategoryUserDefaults", []):
        sys.exit("Missing privacy reason for Keyline's own defaults.")

    metadata = json.loads((app / "Metadata.appintents/extract.actionsdata").read_bytes())
    action = metadata["actions"].get("SearchKeyline", {})
    if not action.get("isDiscoverable") or not action.get("openAppWhenRun"):
        sys.exit("The search intent must be discoverable and open Keyline.")
    if not any(item.get("actionIdentifier") == "SearchKeyline" for item in metadata.get("autoShortcuts", [])):
        sys.exit("Xcode did not register Open Keyline Search as an app shortcut.")

    binary = (app / info["CFBundleExecutable"]).read_bytes()
    if any(marker in binary for marker in (b"KEYLINE_UI_DRIVE", b"--keyline-smoke-test")):
        sys.exit("Simulator fixture present in Release app.")
    print(f"Verified the {info['CFBundleSupportedPlatforms'][0]} shortcut, URL scheme, privacy manifest and Release binary.")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
