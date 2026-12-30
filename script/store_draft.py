"""Fill empty fields on the unreleased iOS 1.0 draft. No release operations."""
import http.client
import json
import os
import re
import sys
from urllib.parse import urlencode
from store_preflight import APP, first_draft, manual, safe, token

ROOT = "https://github.com/dpinney/keyline/blob/main/"
TEXT = {
    "description": (
        "Find a file, message, contact, event or reminder from one search field. Type part of a title, "
        "subject or name. Tap a result to open it, preview it or choose an action.\n\n"
        "Search saved titles on your device or select a connected account to look online. "
        "Switch to Full Text to search content indexed by Google Drive or Fastmail. "
        "Pin favorites, assign abbreviations and create reminders or calendar events from search results.\n\n"
        "Choose the sources you use. Google Drive requires read-only metadata access. "
        "Fastmail requires a read-only API token. For Contacts, Calendars and Reminders, "
        "grant access to the synced records you want to search. No separate Keyline account is required."
    ),
    "keywords": "launcher,files,email,calendar,contacts,reminders,shortcuts,favorites,preview,productivity",
    "supportUrl": ROOT + "SUPPORT.md",
}


def api(path, *, query=None, method="GET", record=None, optional=False, missing=False, included=None):
    if not re.fullmatch(r"/v[12]/[A-Za-z0-9._~/-]+", path):
        raise SystemExit("Invalid path")
    if method != "GET" and (method, path.split("/")[2]) not in {
            ("POST", "appAvailabilities"), ("POST", "appPriceSchedules"), ("PATCH", "apps"), ("PATCH", "ageRatingDeclarations"),
            ("POST", "appStoreReviewDetails"), ("PATCH", "appStoreReviewDetails"),
            ("PATCH", "appStoreVersions"), ("PATCH", "appStoreVersionLocalizations"),
            ("PATCH", "appInfos"), ("PATCH", "appInfoLocalizations"),
            ("POST", "appAssetLibraryImages"), ("PATCH", "appAssetLibraryImages"),
            ("POST", "appAssetLibraryPlacements"), ("POST", "reviewSubmissions"),
            ("POST", "reviewSubmissionItems"), ("PATCH", "reviewSubmissions")}:
        raise SystemExit("Unsupported write endpoint.")
    scope = method + " " + path
    if query:
        scope += "?" + "&".join(k + "=" + v for k, v in query.items() if k != "limit")
        path += "?" + urlencode(query)
    connection = http.client.HTTPSConnection("api.appstoreconnect.apple.com", timeout=35)
    try:
        headers = {"Authorization": "Bearer " + token(scope.rstrip("?")), "Content-Type": "application/json"}
        payload = {"data": record}
        if included:
            payload["included"] = included
        connection.request(method, path, json.dumps(payload) if record else None, headers)
        response = connection.getresponse()
        raw = response.read()
        body = json.loads(raw) if raw.strip().startswith(b"{") else {}
        if response.status not in (200, 201):
            print(method, path.split("/")[2], "HTTP", response.status)
            for error in body.get("errors", [])[:3]:
                print(safe(error.get("code")), safe(error.get("source", {}).get("pointer", "").split("/")[-1]))
            if (missing and response.status == 404 and len(body.get("errors", [])) == 1
                    and body["errors"][0].get("code") == "NOT_FOUND"):
                return {}
            if optional and response.status in (403, 404, 409):
                return {}
            raise SystemExit("App Store Connect request did not succeed.")
        return body
    finally:
        connection.close()


def path_for(obj):
    return "/v1/" + obj["type"] + "/" + obj["id"]


def one(response, predicate=lambda item: True):
    matches = [item for item in response["data"] if predicate(item)]
    if len(matches) != 1 or response.get("links", {}).get("next"):
        raise SystemExit("Expected one matching resource.")
    return matches[0]


def draft():
    version = first_draft(api(APP)["data"], api(APP + "/appStoreVersions"))
    if not manual(version) or version["attributes"]["versionString"] != "1.0":
        raise SystemExit("Require the initial iOS 1.0 draft on manual release.")
    return version


def english(parent, field):
    return one(api(path_for(parent) + "/" + field), lambda r: r["attributes"]["locale"] == "en-US")


def change(item, attrs=None, links=None):
    body = {"id": item["id"], "type": item["type"]}
    if attrs:
        body["attributes"] = attrs
    if links:
        body["relationships"] = links
    updated = api(path_for(item), method="PATCH", record=body)["data"]
    if updated["id"] != item["id"]:
        raise SystemExit("Resource changed")
    return updated


def fill(item, wanted):
    fields = {k: v for k, v in wanted.items() if not item["attributes"].get(k)}
    if fields:
        change(item, fields)
    saved = api(path_for(item))["data"]["attributes"]
    for k, v in wanted.items():
        print(k, "verified" if saved.get(k) == v else "existing value retained")


def prepare():
    version = draft()
    fill(version, {"copyright": "2026 David Pinney"})
    fill(english(version, "appStoreVersionLocalizations"), TEXT)
    info = one(api(APP + "/appInfos"))
    fill(english(info, "appInfoLocalizations"),
         {"subtitle": "Search across your accounts", "privacyPolicyUrl": ROOT + "PRIVACY.md"})
    category = path_for(info) + "/primaryCategory"
    if not api(category, optional=True).get("data"):
        change(info, links={"primaryCategory": {"data": {"type": "appCategories", "id": "PRODUCTIVITY"}}})
    print("Category", safe(api(category)["data"]["id"]))
    ratings = api(path_for(info) + "/ageRatingDeclaration")["data"]["attributes"]
    print("Age rating fields awaiting answers:", [k for k, v in ratings.items() if v is None])
    print("Content rights", safe(api(APP)["data"]["attributes"].get("contentRightsDeclaration")))
    library = api(APP + "/assetLibrary", optional=True).get("data")
    print("Asset library available:", bool(library))
    if library:
        ref = api("/v1/appAssetLibraryRefData", optional=True).get("data")
        if ref:
            print("Placement groups", sorted(set(re.findall(r'(?:IPAD|IPHONE_DYNAMIC_ISLAND)[A-Z0-9_]+PROFILE', json.dumps(ref)))))
    print("Confirmed manual release after metadata update:", manual(draft()))


if __name__ == "__main__":
    if os.environ.get("GITHUB_REPOSITORY") != "dpinney/keyline" or os.environ.get("GITHUB_REF") != "refs/heads/main":
        sys.exit("Only run on Keyline main.")
    prepare()
