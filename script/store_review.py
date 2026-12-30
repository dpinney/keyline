"""Complete Keyline 1.0 review declarations, without pricing or release operations."""
import time
from store_preflight import safe
from store_draft import APP, api, change, draft, one, path_for

NOTES = """This app is intended for Unlisted App distribution only. Please review it for that purpose. The developer uses it on personal, unmanaged devices. It is a finished search utility, not a beta or a request for public listing.

There is no Keyline account. To test without signing in to a third-party service, add a sample contact to a synced account such as iCloud in Contacts. Open Keyline Settings, choose Contacts and allow access to that record. Return to search, type part of the name, then use the preview and action buttons on the result. Device-only records are excluded. Synced calendars and reminders work independently.

Google Drive and Fastmail are optional sources. Drive uses read-only metadata access through the system browser. Fastmail uses a read-only JMAP token. The screenshots use sample records. Privacy and support links are in Settings under General."""


def declarations():
    draft()
    def read_rights():
        return api(APP, query={"fields[apps]": "bundleId,contentRightsDeclaration"})["data"]

    app = read_rights()
    rights = "USES_THIRD_PARTY_CONTENT"
    current = app["attributes"].get("contentRightsDeclaration")
    print("Content declaration", safe(current))
    if current is None:
        reply = change(app, {"contentRightsDeclaration": rights})
        print("Declaration response", safe(reply["attributes"].get("contentRightsDeclaration")))
    for attempt in range(4):
        if read_rights()["attributes"].get("contentRightsDeclaration") == rights:
            print("Verified the developer-confirmed third-party content declaration.")
            break
        time.sleep(3)
    else:
        print("::warning::Verify the declaration in App Store Connect before review.")
    info = one(api(APP + "/appInfos"))
    rating = api(path_for(info) + "/ageRatingDeclaration")["data"]
    # On-device search of individual account records. Keyline has no public
    # feed, built-in sending or web browser. Drafts open in the mail app.
    desired = dict.fromkeys("""
        advertising gambling datingAndRelationships lootBox healthOrWellnessTopics
        messagingAndChat parentalControls ageAssurance sharedLocation socialMedia
        unrestrictedWebAccess userGeneratedContent
    """.split(), False)
    desired.update(dict.fromkeys("""
        alcoholTobaccoOrDrugUseOrReferences contests gamblingSimulated gunsOrOtherWeapons
        medicalOrTreatmentInformation profanityOrCrudeHumor sexualContentGraphicAndNudity
        sexualContentOrNudity horrorOrFearThemes matureOrSuggestiveThemes
        violenceCartoonOrFantasy violenceRealisticProlongedGraphicOrSadistic violenceRealistic
    """.split(), "NONE"))
    missing = {k: v for k, v in desired.items() if rating["attributes"].get(k) is None}
    if missing:
        change(rating, missing)
    saved = api(path_for(info) + "/ageRatingDeclaration")["data"]["attributes"]
    print("Rating fields checked", sum(saved.get(k) == v for k, v in desired.items()), "of", len(desired))


def notes():
    version = draft()
    path = path_for(version) + "/appStoreReviewDetail"
    review = api(path, optional=True).get("data")
    values = {"notes": NOTES, "demoAccountRequired": False}
    if not review:
        api("/v1/appStoreReviewDetails", method="POST", record={
            "type": "appStoreReviewDetails", "attributes": values,
            "relationships": {"appStoreVersion": {"data": {
                "type": "appStoreVersions", "id": version["id"]}}}})
    elif not review["attributes"].get("notes"):
        change(review, values)
    saved = api(path)["data"]["attributes"]
    if saved.get("notes") != NOTES:
        raise SystemExit("Review notes already exist, verify the unlisted request manually.")
    print("Verified review notes requesting unlisted distribution.")
    print("Contact fields missing:", [k for k in ("contactFirstName", "contactLastName", "contactEmail", "contactPhone")
                                     if not saved.get(k)])


def attach():
    version = draft()
    builds = api("/v1/builds", query={
        "filter[app]": APP.split("/")[-1], "filter[preReleaseVersion.platform]": "IOS",
        "filter[buildAudienceType]": "APP_STORE_ELIGIBLE", "include": "preReleaseVersion",
        "limit": "50"})
    ids = {row["id"] for row in builds.get("included", []) if row["type"] == "preReleaseVersions"
           and row["attributes"]["platform"] == "IOS" and row["attributes"]["version"] == "1.0"}
    print("Store-eligible iOS 1.0 build states:", [safe(b["attributes"]["processingState"])
          for b in builds["data"] if b["relationships"]["preReleaseVersion"]["data"]["id"] in ids])
    build = one(builds, lambda row: row["relationships"]["preReleaseVersion"]["data"]["id"] in ids)
    attrs = build["attributes"]
    if (attrs["processingState"] != "VALID" or attrs["buildAudienceType"] != "APP_STORE_ELIGIBLE"
            or attrs["expired"] or attrs.get("usesNonExemptEncryption") is not False):
        raise SystemExit("Check build processing, export compliance and eligibility.")
    path = path_for(version) + "/build"
    if not api(path, optional=True).get("data"):
        change(version, {"releaseType": "MANUAL"}, {"build": {"data": {"type": "builds", "id": build["id"]}}})
    if api(path)["data"]["id"] != build["id"]:
        raise SystemExit("A different build is selected.")
    print("Verified store-eligible iOS 1.0 build", attrs["version"], "on manual release.")
    draft()


if __name__ == "__main__":
    import sys
    {"declarations": declarations, "notes": notes, "attach": attach}[sys.argv[1]]()
