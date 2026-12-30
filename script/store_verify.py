"""Validate the exact items going to review. This module makes only GET requests."""
from store_draft import APP, api, draft, english, path_for, ROOT, TEXT
from store_country import verify
from store_price import current
from store_review import NOTES
from store_media import GROUPS, placed


def check():
    version = draft()
    verify()
    if not current():
        raise SystemExit("Missing US free price.")
    build = api(path_for(version) + "/build")["data"]
    attrs = build["attributes"]
    if (attrs.get("processingState") != "VALID" or attrs.get("buildAudienceType") != "APP_STORE_ELIGIBLE"
            or attrs.get("version") != "33" or attrs.get("expired") is not False
            or attrs.get("usesNonExemptEncryption") is not False):
        raise SystemExit("Unexpected build, export compliance or processing state.")
    locale = english(version, "appStoreVersionLocalizations")
    info, = api(APP + "/appInfos")["data"]
    privacy = english(info, "appInfoLocalizations")["attributes"].get("privacyPolicyUrl")
    if (privacy != ROOT + "PRIVACY.md" or not all(locale["attributes"].get(k) for k in TEXT)
            or api(APP)["data"]["attributes"].get("contentRightsDeclaration") != "USES_THIRD_PARTY_CONTENT"):
        raise SystemExit("Check text, privacy policy and content rights.")
    details = api(path_for(version) + "/appStoreReviewDetail")["data"]["attributes"]
    if details.get("notes") != NOTES:
        raise SystemExit("Missing unlisted distribution request in reviewer notes.")
    missing = [key for key in ("contactFirstName", "contactLastName", "contactEmail", "contactPhone")
               if not details.get(key)]
    media = placed(locale)
    required = {GROUPS["iPhone"], GROUPS["iPad"]}
    print("Manual release, country, no preorder, iOS 1.0 (33), metadata and unlisted notes verified.")
    print("Required screenshots missing:", sorted(required - media))
    print("Private review contact fields missing:", missing)
    if missing or not required <= media:
        return False
    print("Verify App Privacy in App Store Connect before submitting.")
    draft()
    return True


if __name__ == "__main__":
    check()
