"""Check the launch routes Xcode actually shipped in a Release app."""

import json
from pathlib import Path
import plistlib
import sys


def verify(app):
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if not any("keyline" in entry.get("CFBundleURLSchemes", []) for entry in info.get("CFBundleURLTypes", [])):
        sys.exit("The built app did not register keyline://search.")

    metadata = json.loads((app / "Metadata.appintents/extract.actionsdata").read_bytes())
    action = metadata["actions"].get("SearchKeyline", {})
    if not action.get("isDiscoverable") or not action.get("openAppWhenRun"):
        sys.exit("The search intent must be discoverable and open Keyline.")
    if not any(item.get("actionIdentifier") == "SearchKeyline" for item in metadata.get("autoShortcuts", [])):
        sys.exit("Xcode did not register Open Keyline Search as an app shortcut.")

    binary = (app / info["CFBundleExecutable"]).read_bytes()
    if any(marker in binary for marker in (b"KEYLINE_UI_DRIVE", b"--keyline-smoke-test")):
        sys.exit("Simulator fixture present in Release app.")
    print(f"{info['CFBundleSupportedPlatforms'][0]} verified the search shortcut, URL scheme and Release binary.")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
