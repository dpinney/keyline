"""Place screenshots from a pinned GitHub Actions run on the held iOS draft."""
import hashlib
import http.client
import json
from pathlib import Path
import sys
import time
from urllib.parse import urlsplit

from store_draft import APP, api, change, draft, english, path_for
from store_preflight import safe

GROUPS = {
    "iPhone": "IPHONE_DYNAMIC_ISLAND_MEDIUM_PROFILE",
    "iPad": "IPAD_13_PROFILE",
    "iPhoneMax": "IPHONE_DYNAMIC_ISLAND_LARGE_PROFILE",
}


def put(op, data):
    url = urlsplit(op["url"])
    start = op["offset"]
    stop = start + op["length"]
    if (op["method"] != "PUT" or not 0 <= start < stop <= len(data) or url.scheme != "https"
            or not url.hostname or url.username or url.port not in (None, 443)):
        raise SystemExit("Invalid asset upload request.")
    headers = {h["name"]: h["value"] for h in op["requestHeaders"]}
    # Apple's one-time upload URL is independent of the API. Never pass our JWT.
    connection = http.client.HTTPSConnection(url.hostname, timeout=60)
    try:
        connection.request("PUT", url.path + ("?" + url.query if url.query else ""), data[start:stop], headers)
        response = connection.getresponse()
        response.read()
        if response.status not in (200, 201, 204):
            raise SystemExit("Image transfer failed. HTTP " + str(response.status))
    finally:
        connection.close()


def link(obj):
    return {"data": {"type": obj["type"], "id": obj["id"]}}


def upload(library, image, group, locale):
    data = image.read_bytes()
    if not data.startswith(b"\xff\xd8\xff") or not 10000 < len(data) < 10000000:
        raise SystemExit("Unexpected screenshot file.")
    name = image.stem + "-" + hashlib.sha256(data).hexdigest()[:12] + ".jpg"
    print("Preparing", name, group)
    existing = api(path_for(library) + "/images", query={"limit": "100"})
    matches = [r for r in existing["data"] if r["attributes"]["fileName"] == name]
    if matches:
        if len(matches) != 1:
            raise SystemExit("Duplicate library names, review manually.")
        asset = matches[0]
    else:
        asset = api("/v1/appAssetLibraryImages", method="POST", record={
            "type": "appAssetLibraryImages", "relationships": {"assetLibrary": link(library)},
            "attributes": {"category": "APP_SCREENSHOTS_AND_PREVIEWS", "fileName": name,
                           "fileSize": len(data)}})["data"]
    if asset["attributes"].get("uploadOperations") and asset["attributes"].get("state") != "PREPARE_FOR_SUBMISSION":
        for op in asset["attributes"]["uploadOperations"]:
            put(op, data)
        change(asset, {"uploaded": True})
    for _ in range(36):
        asset = api(path_for(asset))["data"]
        state = asset["attributes"]["state"]
        if state == "PREPARE_FOR_SUBMISSION":
            break
        if "FAIL" in state:
            raise SystemExit("Apple could not process " + name)
        time.sleep(5)
    else:
        raise SystemExit("Asset state " + safe(state))
    api("/v1/appAssetLibraryPlacements", method="POST", record={
        "type": "appAssetLibraryPlacements",
        "attributes": {"placementType": "APP_SCREENSHOT", "placementGroup": group},
        "relationships": {"image": link(asset), "appStoreVersionLocalization": link(locale)}})
    print("Placed", group)


def placed(locale):
    return {r["attributes"]["placementGroup"] for r in api(path_for(locale) + "/placements")["data"]
            if r["attributes"]["placementType"] == "APP_SCREENSHOT"}


def main():
    locale = english(draft(), "appStoreVersionLocalizations")
    library = api(APP + "/assetLibrary")["data"]
    reference = json.dumps(api("/v1/appAssetLibraryRefData")["data"])
    occupied = placed(locale)
    for family, group in GROUPS.items():
        if group in occupied:
            print("Keeping existing", group)
            continue
        if group not in reference:
            raise SystemExit("Check placement group " + group)
        file = Path("store-images") / (family + ".jpg")
        if file.exists():
            upload(library, file, group, locale)
    saved = placed(locale)
    for group in GROUPS.values():
        print("Confirmed", group, group in saved)
    if not {GROUPS["iPhone"], GROUPS["iPad"]}.issubset(saved):
        sys.exit("Required screenshots are missing.")
    draft()


if __name__ == "__main__":
    main()
