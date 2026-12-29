"""Select an exact, tested Apple archive for an internal TestFlight upload."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from testflight import google_client, require_dispatch


REPOSITORY = "dpinney/keyline"
REPO_ID = 1491847781
REQUIRED = {
    "iPhone installer for Mac": {"Build, verify and launch the Mac installer for iPhone"},
    "iPhone UI tests (compact-debug)": {"Test on an iPhone simulator"},
    "iPhone UI tests (compact-release)": {"Test on an iPhone simulator"},
    "iPhone UI tests (large)": {"Test on an iPhone simulator", "Verify the iPhone archive",
                                "Prepare the Xcode archive for internal testing",
                                "Retain the unsigned Xcode archive with symbols"},
}


MAC_REQUIRED = {
    "macos": {"Test search and source parsers", "Archive native Mac app for both channels",
              "Exercise local Drive and Spotlight in the packaged Mac app",
              "Retain the Mac Xcode archive with symbols"},
    "Test local signing and automatic restart": {"Rehearse signed Mac update"},
}


def archive_name(client_id, *, mac=False):
    # A repository variable can override the built-in Google client. A change must
    # invalidate an archive even when the commit itself is unchanged.
    config = hashlib.sha256(client_id.encode()).hexdigest()
    prefix = "TestFlight-Keyline-Mac" if mac else "TestFlight-Keyline"
    return f"{prefix}-{config}.xcarchive.zip"


def github(path):
    # Read only this repository. No user-provided run, artifact or URL.
    data = subprocess.check_output(["gh", "api", "--method", "GET", f"repos/{REPOSITORY}/actions/{path}"],
                                   timeout=45)
    return json.loads(data)


def select(sha, read=github, *, client_id="", mac=False):
    if not re.fullmatch("[0-9a-f]{40}", sha):
        raise SystemExit("Expected the full main commit.")
    runs = read(f"workflows/build.yml/runs?branch=main&event=push&head_sha={sha}&per_page=1")["workflow_runs"]
    if not runs:
        return None
    run = runs[0]
    run_id = run["id"]
    if (type(run_id) is not int or run_id <= 0 or run["head_sha"] != sha or run["head_branch"] != "main"
            or run["repository"]["id"] != REPO_ID or run["head_repository"]["id"] != REPO_ID
            or run["event"] != "push" or run["path"] != ".github/workflows/build.yml"):
        raise SystemExit("Unexpected source for the TestFlight archive.")
    if run["status"] != "completed":
        raise SystemExit(f"Main build {run_id} is still running. Wait for it to finish before uploading.")
    if run["conclusion"] != "success":
        raise SystemExit(f"Main build {run_id} did not pass. Fix the build before uploading.")
    # Artifacts from different attempts can coexist. Prefer a fresh build
    # whenever the run may contain results from multiple attempts.
    if run["run_attempt"] != 1:
        return None
    jobs = read(f"runs/{run_id}/attempts/1/jobs?per_page=100")["jobs"]
    # A same-version push may have deliberately run only on Linux. An explicit
    # upload still needs a fresh installer, both simulators and a new archive.
    if any(step["name"] == "Run portable checks only" and step["conclusion"] == "success"
           for job in jobs for step in job.get("steps", [])):
        return None
    for name, steps in (MAC_REQUIRED if mac else REQUIRED).items():
        matches = [job for job in jobs if job["name"] == name]
        if len(matches) != 1:
            raise SystemExit(f"Expected one completed job for {name}.")
        job = matches[0]
        if (job["run_id"] != run_id or job["head_sha"] != sha or job["run_attempt"] != 1
                or job["status"] != "completed" or job["conclusion"] != "success"
                or not steps.issubset(step["name"] for step in job["steps"] if step["conclusion"] == "success")):
            raise SystemExit(f"Could not verify {name}.")
        if (name.startswith("iPhone UI") or name == "macos") and "xcode-27" not in job["labels"]:
            return None

    artifacts = read(f"runs/{run_id}/artifacts?per_page=100")["artifacts"]
    expected_name = archive_name(client_id, mac=mac)
    matches = [item for item in artifacts if item["name"] == expected_name]
    if not matches:
        return None
    if len(matches) != 1:
        raise SystemExit("Multiple TestFlight archives in the same build.")
    item = matches[0]
    if item["expired"] is True:
        return None
    origin = item["workflow_run"]
    if (item["expired"] is not False or item["size_in_bytes"] <= 0
            or origin["id"] != run_id or origin["head_sha"] != sha or origin["head_branch"] != "main"
            or origin["repository_id"] != REPO_ID or origin["head_repository_id"] != REPO_ID
            or not re.fullmatch("sha256:[0-9a-f]{64}", item.get("digest") or "")):
        raise SystemExit("Could not verify the archive origin or checksum.")
    return run_id, item["digest"][7:]


def verify_download(directory, run_id, expected):
    files = [p for p in Path(directory).rglob("*") if p.is_file()]
    if len(files) != 1 or files[0].is_symlink():
        raise SystemExit("Expected exactly one downloaded archive.")
    archive = files[0]
    if run_id or expected:
        if not re.fullmatch("[1-9][0-9]*", run_id) or not re.fullmatch("[0-9a-f]{64}", expected):
            raise SystemExit("Missing the verified build or archive checksum.")
        digest = hashlib.sha256()
        with archive.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != expected:
            raise SystemExit("The download does not match the tested archive.")
    return archive


if __name__ == "__main__":
    mac = sys.argv[1:2] == ["--mac"]
    args = sys.argv[2:] if mac else sys.argv[1:]
    client_id = google_client()
    if args == ["--name"]:
        print(f"filename={archive_name(client_id, mac=mac)}")
        sys.exit(0)
    require_dispatch(mac)
    if args == ["--select"]:
        result = select(os.environ["GITHUB_SHA"], client_id=client_id, mac=mac)
        if result:
            run_id, digest = result
            with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                print(f"run_id={run_id}\ndigest={digest}", file=output)
            print(f"Using the verified {'Mac' if mac else 'iPhone'} archive from main run {run_id}.")
        elif mac:
            raise SystemExit("No tested Mac archive for this main commit and Google client.")
        else:
            print("No current archive available. Building and testing both iPhone profiles.")
    elif args == ["--verify"]:
        if mac and not os.environ.get("SOURCE_RUN"):
            raise SystemExit("Missing Mac source run.")
        print(verify_download("incoming", os.environ["SOURCE_RUN"], os.environ["EXPECTED_SHA256"]))
    else:
        raise SystemExit("Choose --name, --select or --verify.")
