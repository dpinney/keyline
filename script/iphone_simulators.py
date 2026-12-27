"""Select two genuinely different iPhone simulators from the installed Xcode runtimes."""

import json
import re
import subprocess
import sys


def model_rank(identifier):
    return tuple(map(int, re.findall(r"\d+", identifier)))


def profiles(runtimes):
    available = []
    for runtime in runtimes:
        if not runtime.get("isAvailable") or ".iOS-" not in runtime["identifier"]:
            continue
        version = tuple(map(int, runtime["version"].split(".")))
        if version < (17, 0):
            continue
        for device in runtime.get("supportedDeviceTypes", []):
            model = device["identifier"]
            if ".iPhone-" in model:
                available.append((version, runtime["identifier"], model))
    large = [row for row in available if row[2].endswith("-Pro-Max")]
    if not large:
        raise ValueError("Install an iOS 17+ runtime with an iPhone Pro Max in Xcode.")
    _, runtime, model = max(large, key=lambda row: (row[0], model_rank(row[2])))
    # Prefer a 375-point-wide phone, even on a different supported runtime.
    # Newer SDKs may remove those profiles. Keep a standard-width iPhone as fallback.
    compact = [row for row in available if ".iPhone-SE-" in row[2] or row[2].endswith("-mini")]
    if not compact:
        compact = [row for row in available if re.search(r"\.iPhone-\d+e?$", row[2])]
    if not compact:
        raise ValueError("Install a second, smaller iPhone simulator model in Xcode.")
    _, other_runtime, smaller = max(compact, key=lambda row: (row[0], ".iPhone-SE-" in row[2], model_rank(row[2])))
    return [("large", runtime, model), ("compact", other_runtime, smaller)]


if __name__ == "__main__":
    runtimes = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"]))
    try:
        for profile in profiles(runtimes["runtimes"]):
            print(*profile)
    except ValueError as error:
        sys.exit(str(error))
