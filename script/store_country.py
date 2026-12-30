"""Constrain the unreleased iOS 1.0 draft to the US, without any preorder or release date."""
from store_draft import APP, api
from store_price import guard, current, ref


def verify():
    guard()
    av = api(APP + "/appAvailabilityV2")["data"]
    if av["attributes"]["availableInNewTerritories"] is not False:
        raise SystemExit("Automatic expansion is not allowed.")
    entries = api("/v2/appAvailabilities/" + av["id"] + "/territoryAvailabilities",
                  query={"include": "territory", "limit": "200"})
    if entries.get("links", {}).get("next"):
        raise SystemExit("Incomplete availability read.")
    enabled = []
    for row in entries["data"]:
        attrs = row["attributes"]
        if attrs.get("preOrderEnabled") or attrs.get("preOrderPublishDate") or attrs.get("releaseDate"):
            raise SystemExit("Recheck preorder and release settings before proceeding.")
        if attrs.get("available"):
            enabled.append(row["relationships"]["territory"]["data"]["id"])
    if enabled != ["USA"]:
        raise SystemExit("Expected US only. Existing choices preserved.")
    guard()
    print("Verified US-only draft with no release date, preorders or automatic expansion.")


def setup():
    guard()
    if not current():
        raise SystemExit("Verify the free price first.")
    if not api(APP + "/appAvailabilityV2", missing=True).get("data"):
        local = ref("territoryAvailabilities", "${USA}")
        app = ref("apps", APP.split("/")[-1])
        record = {"type": "appAvailabilities", "attributes": {"availableInNewTerritories": False},
                  "relationships": {"app": {"data": app}, "territoryAvailabilities": {"data": [local]}}}
        territory = dict(local, attributes={"available": True},
                         relationships={"territory": {"data": ref("territories", "USA")}})
        api("/v2/appAvailabilities", method="POST", record=record, included=[territory])
    verify()


if __name__ == "__main__":
    setup()
