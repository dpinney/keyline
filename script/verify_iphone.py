"""Check the launch routes and privacy manifest in the built Release app."""

import json
from pathlib import Path
import plistlib
import re
import sys


def verify_upload_sdk(info):
    # Apple's ITMS-90725 concerns the SDK used to build the submitted app.
    # MinimumOSVersion is independent and remains iOS 17.
    sdk = info.get("DTSDKName", "")
    version = re.fullmatch(r"iphoneos(\d+)(?:\.\d+)*", sdk) if isinstance(sdk, str) else None
    if not version or int(version[1]) < 27:
        sys.exit("App Store Connect requires the iOS 27 SDK or later from April 2027. Check the Xcode runner.")
    print(f"Verified device SDK {sdk}.")


def verify_export_compliance(info):
    # The developer confirmed the current use of Apple's system encryption is exempt.
    # Review this declaration if the app or its dependencies change how they encrypt data.
    if info.get("ITSAppUsesNonExemptEncryption") is not False:
        sys.exit("Review the export compliance declaration before uploading Keyline.")


def verify_share(app, info):
    extension = app / "PlugIns" / "KeylineShare.appex"
    if not (extension / "Info.plist").is_file():
        sys.exit("Missing Keyline Share extension.")
    plugin = plistlib.loads((extension / "Info.plist").read_bytes())
    if (plugin.get("CFBundleIdentifier") != info["CFBundleIdentifier"] + ".Share"
            or any(plugin.get(key) != info[key] for key in ("CFBundleVersion", "CFBundleShortVersionString"))
            or plugin.get("NSExtension", {}).get("NSExtensionPointIdentifier") != "com.apple.share-services"
            or not (extension / "KeylineShare").is_file()):
        sys.exit("Check the Share extension bundle ID, versions, executable and activation.")
    print("Verified embedded Keyline Share extension.")


def verify(app):
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"]:
        verify_upload_sdk(info)
        verify_export_compliance(info)
    verify_share(app, info)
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
