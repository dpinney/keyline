"""Set first-time US free pricing for the held iOS draft. Never replace a schedule."""
from decimal import Decimal

from store_draft import APP, api, draft, path_for


def guard():
    draft()
    versions = api(APP + "/appStoreVersions")
    if len(versions["data"]) != 1 or versions.get("links", {}).get("next"):
        raise SystemExit("Pricing is app-wide. Inspect the other versions first.")


def ref(kind, identifier):
    return {"type": kind, "id": identifier}


def current():
    schedule = api(APP + "/appPriceSchedule", missing=True).get("data")
    if not schedule:
        return None
    result = api(path_for(schedule) + "/manualPrices",
                 query={"include": "appPricePoint,territory", "limit": "200"}, missing=True)
    if not result:
        return None
    if result.get("links", {}).get("next") or len(result["data"]) != 1:
        raise SystemExit("Unexpected schedule. Preserving existing prices.")
    price = result["data"][0]
    refs = price["relationships"]
    point = refs["appPricePoint"]["data"]["id"]
    if (refs["territory"]["data"]["id"] != "USA" or price["attributes"].get("endDate")
            or price["attributes"].get("startDate") or not any(
            item["type"] == "appPricePoints" and item["id"] == point
            and Decimal(item["attributes"]["customerPrice"]) == 0 for item in result["included"])):
        raise SystemExit("Existing price is not a single free US base price. No change.")
    return True


def setup():
    guard()
    if current() is None:
        points = api(APP + "/appPricePoints", query={"filter[territory]": "USA", "limit": "200"})
        free = [p["id"] for p in points["data"] if Decimal(p["attributes"]["customerPrice"]) == 0]
        if len(free) != 1:
            raise SystemExit("Cannot identify one free US price point.")
        local = ref("appPrices", "${free}")
        record = {"type": "appPriceSchedules", "relationships": {
            "app": {"data": ref("apps", APP.split("/")[-1])},
            "baseTerritory": {"data": ref("territories", "USA")},
            "manualPrices": {"data": [local]}}}
        price = dict(local, attributes={"startDate": None, "endDate": None}, relationships={
            "appPricePoint": {"data": ref("appPricePoints", free[0])}})
        api("/v1/appPriceSchedules", method="POST", record=record, included=[price])
    if not current():
        raise SystemExit("Price is still processing.")
    print("Verified free US base price.")
    guard()


if __name__ == "__main__":
    setup()
