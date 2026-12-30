"""One-time App Review submission for Keyline. Never release a version."""
import time
from store_draft import APP, api, change, draft, one, path_for
from store_preflight import manual, safe
from store_verify import check


def link(obj):
    return {"data": {"type": obj["type"], "id": obj["id"]}}


def check_version(version, build_id):
    saved = api(path_for(version))["data"]
    attrs = saved["attributes"]
    if (saved["id"] != version["id"] or attrs["versionString"] != "1.0"
            or attrs["platform"] != "IOS" or not manual(saved)):
        raise SystemExit("iOS 1.0 manual release guard failed.")
    build = api(path_for(saved) + "/build")["data"]
    if build["id"] != build_id or build["attributes"]["version"] != "33":
        raise SystemExit("Build changed.")
    print("Verified iOS 1.0 (33) MANUAL, no schedule. State:",
          safe(attrs.get("appStoreState") or attrs.get("appVersionState")))


def submit():
    if not check():
        raise SystemExit("Incomplete draft.")
    version = draft()
    build_id = api(path_for(version) + "/build")["data"]["id"]
    existing = api(APP + "/reviewSubmissions")
    if existing["data"] or existing.get("links", {}).get("next"):
        raise SystemExit("Existing review submission. Inspect before continuing.")
    sub = api("/v1/reviewSubmissions", method="POST", record={
        "type": "reviewSubmissions", "attributes": {"platform": "IOS"},
        "relationships": {"app": {"data": {"type": "apps", "id": APP.split("/")[-1]}}}
    })["data"]
    print("Created review submission:", safe(sub["attributes"].get("state")))
    item = api("/v1/reviewSubmissionItems", method="POST", record={
        "type": "reviewSubmissionItems",
        "relationships": {"reviewSubmission": link(sub), "appStoreVersion": link(version)}
    })["data"]
    print("Added the previously verified version.")
    for _ in range(6):
        items = api(path_for(sub) + "/items", query={"include": "appStoreVersion"})
        if items["data"]:
            break
        time.sleep(2)
    saved = one(items)
    target = saved["relationships"]["appStoreVersion"]["data"]
    if (saved["id"] != item["id"] or target["id"] != version["id"]
            or target["type"] != "appStoreVersions"):
        raise SystemExit("Review item changed.")
    sub = api(path_for(sub))["data"]
    if sub["attributes"].get("state") != "READY_FOR_REVIEW" or sub["attributes"]["platform"] != "IOS":
        raise SystemExit("Check review status before continuing.")
    check_version(version, build_id)
    result = change(sub, {"submitted": True})
    print("App Review response:", safe(result["attributes"].get("state")))
    check_version(version, build_id)
    for _ in range(6):
        status = api(path_for(sub))["data"]["attributes"]["state"]
        print("App Review readback:", safe(status))
        if status in ("WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"):
            return
        time.sleep(3)
    raise SystemExit("Check App Review status in App Store Connect.")


if __name__ == "__main__":
    submit()
