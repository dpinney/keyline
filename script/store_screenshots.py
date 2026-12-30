"""Capture the real search UI using Keyline's disposable offline test accounts."""
import json
import os
from pathlib import Path
import re
import subprocess

root = Path(os.environ["RUNNER_TEMP"])
out = root / "store-images"


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def simulator(pattern):
    choices = []
    for runtime in json.loads(run("xcrun", "simctl", "list", "runtimes", "-j"))["runtimes"]:
        if not runtime.get("isAvailable") or ".iOS-" not in runtime["identifier"]:
            continue
        for device in runtime.get("supportedDeviceTypes", []):
            if re.search(pattern, device["name"], re.I):
                choices.append((tuple(map(int, runtime["version"].split("."))),
                                runtime["identifier"], device["identifier"]))
    if not choices:
        raise SystemExit("No matching simulator for " + pattern)
    return max(choices)[1:]


def capture(family, pattern, sizes):
    runtime, model = simulator(pattern)
    print(f"Capturing {family} on {model}, {runtime}", flush=True)
    device = run("xcrun", "simctl", "create", "Keyline-review-" + family, model, runtime)
    result = root / (family + ".xcresult")
    folder = root / (family + "-shots")
    try:
        run("xcrun", "simctl", "boot", device)
        run("xcrun", "simctl", "bootstatus", device, "-b")
        run("xcrun", "simctl", "status_bar", device, "override", "--time", "9:41",
            "--batteryState", "charged", "--batteryLevel", "100")
        subprocess.run(["xcodebuild", "-quiet", "-project", "Keyline.xcodeproj", "-scheme",
                        "KeylinePhoneTests", "-configuration", "Debug",
                        "-destination", "platform=iOS Simulator,id=" + device,
                        "-derivedDataPath", root / "SimulatorBuild", "-parallel-testing-enabled", "NO",
                        "-resultBundlePath", result,
                        "-only-testing:KeylineUITests/KeylineUITests/testCloudLauncherAndColdSearchLink",
                        "CODE_SIGN_IDENTITY=-", "COMPILER_INDEX_STORE_ENABLE=NO", "ONLY_ACTIVE_ARCH=YES",
                        "test"], check=True)
        run("xcrun", "xcresulttool", "export", "attachments", "--path", result, "--output-path", folder)
        matches = [folder / item["exportedFileName"]
                   for test in json.loads((folder / "manifest.json").read_text())
                   for item in test.get("attachments", [])
                   if item.get("suggestedHumanReadableName", "").startswith("Keyline-iPhone-Mixed")]
        if len(matches) != 1:
            raise SystemExit("Missing or ambiguous search screenshot.")
        image = out / (family + ".jpg")
        run("sips", "-s", "format", "jpeg", "-s", "formatOptions", "best", matches[0], "--out", image)
        metrics = run("sips", "-g", "pixelWidth", "-g", "pixelHeight", "-g", "hasAlpha", image)
        print(metrics)
        dimensions = tuple(map(int, re.findall(r"pixel(?:Width|Height): (\d+)", metrics)))
        if dimensions not in sizes or "hasAlpha: no" not in metrics:
            raise SystemExit("Unexpected screenshot dimensions or alpha channel.")
    finally:
        for action in ("shutdown", "delete"):
            subprocess.run(["xcrun", "simctl", action, device], check=False)


if __name__ == "__main__":
    out.mkdir(exist_ok=True)
    capture("iPhone", r"^iPhone (16|17) Pro$", {(1206, 2622)})
    capture("iPad", r"iPad Pro 13.inch", {(2064, 2752), (2048, 2732)})
    capture("iPhoneMax", r"^iPhone (16|17) Pro Max$", {(1320, 2868)})
