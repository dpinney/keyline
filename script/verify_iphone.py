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


EXTENSIONS = {
    "KeylineKeyboard": ("Keyboard", "com.apple.keyboard-service"),
    "KeylineShare": ("Share", "com.apple.share-services"),
}


def verify_cloud_bundle(app, info):
    plugins = app / "PlugIns"
    if {p.stem for p in plugins.glob("*.appex")} != set(EXTENSIONS):
        sys.exit("Expected only the Keyline keyboard and share extensions.")
    for name, (suffix, point) in EXTENSIONS.items():
        bundle = plugins / (name + ".appex")
        extension = plistlib.loads((bundle / "Info.plist").read_bytes())
        settings = extension.get("NSExtension", {})
        if (extension.get("CFBundleIdentifier") != "org.pinney.keyline." + suffix or
                settings.get("NSExtensionPointIdentifier") != point or
                extension.get("CFBundleExecutable") != name or not (bundle / name).is_file() or
                not (bundle / "PrivacyInfo.xcprivacy").is_file() or
                any(extension.get(k) != info[k] for k in ("CFBundleShortVersionString", "CFBundleVersion"))):
            sys.exit(f"Unexpected {name} identity, version or resources.")
        if suffix == "Keyboard" and (settings.get("NSExtensionAttributes", {}).get("RequestsOpenAccess") is not False
                                     or not (bundle / "fixtures.json").is_file()):
            sys.exit("The keyboard must work without Full Access.")
    shortcuts = info.get("UIApplicationShortcutItems", [])
    if {s.get("UIApplicationShortcutItemType") for s in shortcuts} != {
            "org.pinney.keyline." + action for action in ("history", "search", "scan", "newText")}:
        sys.exit("Missing Home Screen quick actions.")
    if "NSAppDataUsageDescription" in info or "KeylineICloudLearningEnabled" in info:
        sys.exit("Unexpected local data or sync capability in the iPhone app.")
    for key in ("NSCalendarsFullAccessUsageDescription", "NSContactsUsageDescription",
                "NSRemindersFullAccessUsageDescription", "NSCameraUsageDescription"):
        if not info.get(key):
            sys.exit(f"Missing Apple account permission description for {key}.")


def verify(app):
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"]:
        verify_upload_sdk(info)
        verify_export_compliance(info)
    verify_cloud_bundle(app, info)
    if not any("keyline" in entry.get("CFBundleURLSchemes", []) for entry in info.get("CFBundleURLTypes", [])):
        sys.exit("The built app did not register keyline://search.")

    with (app / "PrivacyInfo.xcprivacy").open("rb") as stream:
        privacy = plistlib.load(stream)
    reasons = {entry["NSPrivacyAccessedAPIType"]: entry["NSPrivacyAccessedAPITypeReasons"]
               for entry in privacy["NSPrivacyAccessedAPITypes"]}
    # Only interrupted Quick Look previews in the app container need timestamps.
    if "C617.1" not in reasons.get("NSPrivacyAccessedAPICategoryFileTimestamp", []):
        sys.exit("Missing privacy reason for reading metadata of files in the app container.")
    if "CA92.1" not in reasons.get("NSPrivacyAccessedAPICategoryUserDefaults", []):
        sys.exit("Missing privacy reason for Keyline's own defaults.")

    metadata = json.loads((app / "Metadata.appintents/extract.actionsdata").read_bytes())
    for identifier in ("OpenKeylineHistory", "SaveKeylineText"):
        if not metadata["actions"].get(identifier, {}).get("isDiscoverable"):
            sys.exit("Missing clipboard shortcut " + identifier)
    action = metadata["actions"].get("SearchKeyline", {})
    if not action.get("isDiscoverable") or not action.get("openAppWhenRun"):
        sys.exit("The search intent must be discoverable and open Keyline.")
    if not any(item.get("actionIdentifier") == "SearchKeyline" for item in metadata.get("autoShortcuts", [])):
        sys.exit("Xcode did not register Open Keyline Search as an app shortcut.")

    binary = (app / info["CFBundleExecutable"]).read_bytes()
    if any(marker in binary for marker in (b"KEYLINE_UI_DRIVE", b"KEYLINE_UI_FASTMAIL", b"--keyline-smoke-test", b"--keyline-planning-test")):
        sys.exit("Simulator fixture present in Release app.")
    print(f"Verified the {info['CFBundleSupportedPlatforms'][0]} shortcut, URL scheme, privacy manifest and Release binary.")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
