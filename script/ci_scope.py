"""Reserve hosted Apple runners for releases and explicit workflow requests."""

import os
from pathlib import Path
import re

from release import command


def native_build(event, ref, sha, project, git=command):
    if event == "pull_request":
        return False
    if event != "push" or ref != "refs/heads/main":
        return True  # Manual requests, release events and tag pushes keep their own gates.

    entries = [line.strip() for line in project.read_text().splitlines()
               if re.match(r'^"?MARKETING_VERSION"?\s*=', line.strip())]
    versions = [re.fullmatch(r'"?MARKETING_VERSION"?\s*=\s*"?(\d+\.\d+\.\d+)"?\s*;', line)
                for line in entries]
    if len(versions) != 2 or not all(versions) or versions[0][1] != versions[1][1]:
        raise SystemExit("Check MARKETING_VERSION in both app configurations before building.")
    version = versions[0][1]
    tags = git("git", "tag", "--list", version, f"v{version}").splitlines()
    if not tags:
        return True
    # Match release.py. A tag on this commit may need a publication retry.
    tag = f"v{version}" if f"v{version}" in tags else version
    return git("git", "rev-list", "-n", "1", f"refs/tags/{tag}") == sha


if __name__ == "__main__":
    native = native_build(os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF"],
                          os.environ["GITHUB_SHA"], Path("Keyline.xcodeproj/project.pbxproj"))
    print("native=true" if native else "native=false")
