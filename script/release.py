"""Turn the four archives from one green build into a versioned GitHub release."""
import copy
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import zipfile

MAC = "Keyline-macOS-arm64.zip"
MAC_INSTALLER = "Keyline-Mac-Installer.zip"
INSTALLER = "Keyline-iPhone-Installer.zip"
DEVICE = "Keyline-iphoneos-arm64-UNSIGNED-not-installable.zip"
IPA = "Keyline-iPhone-unsigned.ipa"
SUMS = "SHA256SUMS.txt"


def inspect(archive, root):
    with zipfile.ZipFile(archive) as z:
        if z.testzip() is not None:
            raise ValueError(f"Corrupt archive {archive}")
        info = plistlib.loads(z.read(f"{root}/Info.plist"))
        executable = ("MacOS/" if root.endswith("/Contents") else "") + info["CFBundleExecutable"]
        if not (z.getinfo(f"{root}/{executable}").external_attr >> 16 & 0o111):
            raise ValueError(f"Missing executable permission in {archive}")
        return info


def prepare(incoming, output, sha):
    # download-artifact creates one directory per artifact. Don't rely on
    # the transport's filename for a raw, already-compressed upload.
    def archive(name):
        path, = (p for p in (incoming / name).iterdir() if p.is_file())
        return path

    mac, installer, device = map(archive, [MAC, INSTALLER, DEVICE])
    desktop = inspect(mac, "Keyline.app/Contents")
    local = archive(MAC_INSTALLER)
    bootstrap = inspect(local, "Install Keyline.app/Contents")
    with zipfile.ZipFile(local) as z:
        embedded = z.read("Install Keyline.app/Contents/Resources/Keyline.zip")
        if embedded != mac.read_bytes() or hashlib.sha256(embedded).hexdigest() != bootstrap["KeylineSHA256"]:
            raise ValueError("The Mac installer must embed this exact release")
    helper = inspect(installer, "Keyline iPhone Installer.app/Contents")
    phone = inspect(device, "Keyline.app")
    versions = {(p["CFBundleShortVersionString"], p["CFBundleVersion"]) for p in (desktop, bootstrap, helper, phone)}
    if len(versions) != 1:
        raise ValueError(f"Mixed app versions {versions}")
    version, build = versions.pop()
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not build.isdigit():
        raise ValueError("Invalid release version")
    if helper["KeylineRevision"] != sha[:12] or phone["CFBundleSupportedPlatforms"] != ["iPhoneOS"]:
        raise ValueError("Wrong installer revision or iPhone platform")

    output.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(mac, output / MAC)
    shutil.copyfile(local, output / MAC_INSTALLER)
    shutil.copyfile(installer, output / INSTALLER)
    # Keep the actual iPhone executable and bundle unchanged. Repackage
    # into the Payload directory expected by signing tools.
    with zipfile.ZipFile(device) as z, zipfile.ZipFile(output / IPA, "w") as ipa:
        for entry in z.infolist():
            if entry.filename.startswith("__MACOSX/"):
                continue
            if not entry.filename.startswith("Keyline.app/") or ".." in Path(entry.filename).parts:
                raise ValueError(f"Unexpected iPhone file {entry.filename}")
            payload = copy.copy(entry)
            payload.filename = "Payload/" + entry.filename
            payload.extra = b""
            ipa.writestr(payload, z.read(entry))
    if inspect(output / IPA, "Payload/Keyline.app") != phone:
        raise ValueError("iPhone bundle changed while packaging")
    return version, build


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def publish(output, version, build, sha):
    repo = os.environ["GITHUB_REPOSITORY"]
    ref = os.environ["GITHUB_REF"]
    # A TestFlight-only version must not trigger the direct Mac auto-updater.
    if ref == "refs/heads/main" and Path(f"release-notes/{version}.internal").exists():
        print(f"{version} is an internal build. Skipping public binaries and tags.")
        return
    tag = f"v{version}"
    if ref.startswith("refs/tags/"):
        tag = ref.removeprefix("refs/tags/")
        if tag not in (version, f"v{version}"):
            raise ValueError(f"Tag {tag} does not match app version {version}")
    elif ref != "refs/heads/main":
        raise ValueError("Only publish from main or a matching release tag")

    tags = command("git", "tag", "--list", version, f"v{version}").splitlines()
    if ref == "refs/heads/main" and tag not in tags and version in tags:
        tag = version
    if tag in tags and command("git", "rev-list", "-n", "1", f"refs/tags/{tag}") != sha:
        if ref == "refs/heads/main":
            print(f"{tag} already marks another commit. Bump the app version for a new release.")
            return
        raise ValueError("Tag changed after this build started")

    # Never move a release tag, publish someone's draft or overwrite their files.
    releases = json.loads(command("gh", "api", "--paginate", "--slurp",
                                  f"repos/{repo}/releases?per_page=100"))
    current = next((r for page in releases for r in page if r["tag_name"] == tag), None)
    if current and current["draft"]:
        print(f"Leaving draft {tag} for its author.")
        return
    if current and tag not in tags:
        raise ValueError("Release appeared during this build. Retry with fresh tags.")
    existing = {a["name"]: a for a in current["assets"]} if current else {}
    names = [MAC_INSTALLER, MAC, INSTALLER, IPA]
    missing = [name for name in names if name not in existing]
    if SUMS in existing:
        if missing:
            raise ValueError("Existing release has checksums but is missing binaries. Inspect it before changing it.")
        print(f"All downloads already exist on {tag}.")
        return

    checksums = []
    for name in names:
        if name in existing:
            digest = existing[name].get("digest") or ""
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
                raise ValueError(f"Could not verify existing asset {name}")
            checksum = digest.split(":")[1]
        else:
            checksum = hashlib.sha256((output / name).read_bytes()).hexdigest()
        checksums.append(f"{checksum}  {name}\n")
    (output / SUMS).write_text("".join(checksums))
    files = [str(output / name) for name in missing + [SUMS]]
    if current:
        subprocess.run(["gh", "release", "upload", tag, *files, "--repo", repo], check=True)
    else:
        changes = Path("release-notes") / f"{version}.md"
        summary = changes.read_text().strip() + "\n\n" if changes.is_file() else ""
        notes = f"""Keyline {version} · Build {build}

{summary}Download one of these ZIP files on an Apple silicon Mac running macOS 14 or later.

- **{MAC_INSTALLER}** is the recommended Mac download. Open **Install Keyline** once. Keyline signs updates on your Mac and restarts when hidden. The updater verifies public GitHub releases without a login.
- **{MAC}** is the standalone Mac build. Use the installer above to enable updates and keep your signing identity.
- **{INSTALLER}** installs Keyline on a paired iPhone. Sign in to Xcode, unlock the phone, then click **Install on iPhone**.

These downloads are not notarized by Apple. The separate **{IPA}** requires an iOS signing tool. It cannot install by tapping it in Files.

[Installation and setup](https://github.com/{repo}/blob/{tag}/README.md#install-on-mac) · [Verified build](https://github.com/{repo}/actions/runs/{os.environ["GITHUB_RUN_ID"]})
"""
        subprocess.run(["gh", "release", "create", tag, *files, "--repo", repo,
                        "--target", sha, "--title", f"Keyline {version}", "--notes", notes], check=True)
    uploaded = json.loads(command("gh", "api", f"repos/{repo}/releases/tags/{tag}"))
    if not set(names + [SUMS]) <= {a["name"] for a in uploaded["assets"] if a["state"].lower() == "uploaded"}:
        raise ValueError(f"Incomplete release {tag}")
    print(uploaded["html_url"])
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as report:
        print(f"[Download Keyline {version}]({uploaded['html_url']})", file=report)


if __name__ == "__main__":
    commit = os.environ["GITHUB_SHA"]
    destination = Path("release-assets")
    publish(destination, *prepare(Path("incoming"), destination, commit), commit)
