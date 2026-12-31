"""One-time retirement of the standalone keyboard after the two internal betas are active."""
import http.client
import json
import os
import re
from urllib.parse import urlencode, unquote

from store_preflight import token

KEYLINE = "6852861393"
STANDALONE = "6854374416"


def api(path, payload=None):
    method = "GET" if payload is None else "PATCH"
    scope = unquote(path).split("&limit=")[0]
    connection = http.client.HTTPSConnection("api.appstoreconnect.apple.com", timeout=30)
    try:
        connection.request(method, path, None if payload is None else json.dumps(payload), {
            "Authorization": "Bearer " + token(method + " " + scope),
            "Content-Type": "application/json"})
        response = connection.getresponse()
        body = response.read()
        if response.status != 200:
            raise SystemExit(f"Apple {method} failed with HTTP {response.status}")
        return json.loads(body)
    finally:
        connection.close()


def builds(app, expected, call):
    record = call(f"/v1/apps/{app}")["data"]
    if record["id"] != app or record["attributes"]["bundleId"] != expected:
        raise SystemExit("Unexpected Apple app identity.")
    result = call("/v1/builds?" + urlencode({"filter[app]": app,
        "include": "preReleaseVersion,buildBetaDetail", "limit": "100"}))
    if result.get("links", {}).get("next") and app == STANDALONE:
        raise SystemExit("Unexpected additional standalone builds.")
    related = {(r["type"], r["id"]): r["attributes"] for r in result.get("included", [])}
    for build in result["data"]:
        def details(key):
            item = build["relationships"][key]["data"]
            return related[item["type"], item["id"]]
        attrs = build["attributes"]
        version = details("preReleaseVersion")
        state = details("buildBetaDetail")["internalBuildState"]
        if not re.fullmatch("[A-Fa-f0-9-]{36}", build["id"]) or build["type"] != "builds":
            raise SystemExit("Unexpected build ID.")
        yield (build["id"], version["platform"], version["version"], attrs["version"],
               attrs["processingState"], state, attrs["expired"])


def run(retire, call=api):
    active = set()
    for _, platform, version, build, processing, state, expired in builds(KEYLINE, "org.pinney.keyline", call):
        if version != "1.1.0":
            continue
        print("Keyline", platform, version, build, processing, state, "expired" if expired else "current")
        if not expired and processing == "VALID" and state == "IN_BETA_TESTING":
            active.add(platform)
    old = list(builds(STANDALONE, "org.pinney.KeylineKeyboard", call))
    if not old or any(row[1] != "IOS" for row in old):
        raise SystemExit("Unexpected standalone build inventory.")
    for row in old:
        print("Keyline Keyboard", *row[1:6], "expired" if row[-1] else "current")
    if not {"IOS", "MAC_OS"}.issubset(active):
        raise SystemExit("Wait for both replacement builds to be available.")
    if not retire:
        return
    for bid, *_, expired in old:
        if expired:
            continue
        result = call(f"/v1/builds/{bid}", {"data": {
            "type": "builds", "id": bid, "attributes": {"expired": True}}})["data"]
        if result["id"] != bid or result["attributes"]["expired"] is not True:
            raise SystemExit("Apple did not confirm expiry.")
    if not all(row[-1] for row in builds(STANDALONE, "org.pinney.KeylineKeyboard", call)):
        raise SystemExit("Check standalone build status.")
    print("All standalone keyboard builds verified expired.")


if __name__ == "__main__":
    if (os.getenv("GITHUB_EVENT_NAME") != "workflow_dispatch" or os.getenv("GITHUB_REF") != "refs/heads/main"
            or os.getenv("GITHUB_REPOSITORY") != "dpinney/keyline" or os.getenv("GITHUB_ACTOR_ID") != "2131438"):
        raise SystemExit("Use the owner-only migration workflow.")
    run(os.getenv("RETIRE_STANDALONE") == "true")
