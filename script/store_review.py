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
    for attempt in range(17):
        builds = api("/v1/builds", query={
            "filter[app]": APP.split("/")[-1], "include": "preReleaseVersion",
            "filter[buildAudienceType]": "APP_STORE_ELIGIBLE", "limit": "50"})
        releases = {r["id"]: r["attributes"] for r in builds.get("included", [])
                    if r["type"] == "preReleaseVersions"}
        matches = []
        for row in builds["data"]:
            attrs = row["attributes"]
            prerelease = row["relationships"]["preReleaseVersion"].get("data") or {}
            train = releases.get(prerelease.get("id"), {})
            if attempt == 0:
                print("Candidate", safe(train.get("platform")), safe(train.get("version")),
                      safe(attrs["version"]), safe(attrs.get("buildAudienceType")), safe(attrs["processingState"]))
            if train.get("platform") == "IOS" and train.get("version") == "1.0":
                matches.append(row)
        if len(matches) > 1 or builds.get("links", {}).get("next"):
            raise SystemExit("Ambiguous builds. No build selected.")
        if matches and matches[0]["attributes"]["processingState"] != "PROCESSING":
            break
        print("Waiting for iOS 1.0 processing.", flush=True)
        time.sleep(30)
    else:
        raise SystemExit("Store-eligible iOS 1.0 is not ready yet.")
    build = matches[0]
    attrs = build["attributes"]
    if (attrs["processingState"] != "VALID" or attrs["buildAudienceType"] != "APP_STORE_ELIGIBLE"
            or attrs["expired"] or attrs.get("usesNonExemptEncryption") is not False):
        raise SystemExit("Check build processing, export compliance and eligibility.")
    version = draft()
    path = path_for(version) + "/build"
    if not api(path, optional=True).get("data"):
        change(version, {"releaseType": "MANUAL"}, {"build": {"data": {"type": "builds", "id": build["id"]}}})
    if (api(path).get("data") or {}).get("id") != build["id"]:
        raise SystemExit("A different build is selected.")
    print("Verified store-eligible iOS 1.0 build", attrs["version"], "on manual release.")
    draft()


if __name__ == "__main__":
    import sys
    {"declarations": declarations, "notes": notes, "attach": attach}[sys.argv[1]]()
