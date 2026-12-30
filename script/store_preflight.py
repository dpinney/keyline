"""Check only Keyline's iOS first release. No publishing or submission endpoint."""
import base64
import http.client
import json
import os
import re
import sys
import time

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils

APP = "/v1/apps/6852861393"
BUNDLE = "org.pinney.keyline"


def token(scope):
    def b64(data):
        return base64.urlsafe_b64encode(data).rstrip(b"=")

    key = serialization.load_pem_private_key(os.environ["ASC_PRIVATE_KEY"].strip().encode(), None)
    now = int(time.time())
    header = {"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}
    claims = {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 120,
              "aud": "appstoreconnect-v1"}
    # App Store Connect supports scope only for GET. Keep write tokens short-lived.
    if scope.startswith("GET "):
        claims["scope"] = [scope]
    else:
        claims["exp"] = now + 45
    data = b".".join(b64(json.dumps(item).encode()) for item in (header, claims))
    sig = utils.decode_dss_signature(key.sign(data, ec.ECDSA(hashes.SHA256())))
    return (data + b"." + b64(b"".join(n.to_bytes(32, "big") for n in sig))).decode()


def safe(value):
    return value if isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", value) else "unset"


def request(path, label, optional=False):
    if not re.fullmatch(r"/v[12]/[A-Za-z0-9_/-]+", path):
        raise SystemExit("Invalid resource path.")
    connection = http.client.HTTPSConnection("api.appstoreconnect.apple.com", timeout=35)
    try:
        connection.request("GET", path, headers={"Authorization": "Bearer " + token("GET " + path)})
        response = connection.getresponse()
        payload = response.read()
        if response.status != 200:
            print(label, "HTTP", response.status)
            if optional and response.status in (403, 404, 409):
                return None
            raise SystemExit("App Store Connect read failed.")
        return json.loads(payload)
    finally:
        connection.close()


def first_draft(app, versions):
    if app["attributes"]["bundleId"] != BUNDLE or app["id"] != APP.split("/")[-1]:
        raise ValueError("Unexpected Keyline app")
    ios = [r for r in versions["data"] if r["attributes"]["platform"] == "IOS"]
    if versions.get("links", {}).get("next") or len(ios) != 1:
        raise ValueError("Expected a single iOS first release.")
    a = ios[0]["attributes"]
    if a.get("appStoreState", a.get("appVersionState")) != "PREPARE_FOR_SUBMISSION":
        raise ValueError("Version is not an editable first release.")
    return ios[0]


def manual(draft):
    a = draft["attributes"]
    return a.get("releaseType") == "MANUAL" and not a.get("earliestReleaseDate")


def lock_release(draft):
    """Only allow moving the initial 1.0 draft away from automatic release."""
    attrs = draft["attributes"]
    if (attrs["versionString"] != "1.0" or attrs.get("releaseType") != "AFTER_APPROVAL"
            or attrs.get("earliestReleaseDate") or not re.fullmatch(r"[a-zA-Z0-9-]+", draft["id"])):
        raise SystemExit("Unexpected version or release setting. No change made.")
    path = "/v1/appStoreVersions/" + draft["id"]
    payload = {"data": {"type": "appStoreVersions", "id": draft["id"],
                        "attributes": {"releaseType": "MANUAL"}}}
    connection = http.client.HTTPSConnection("api.appstoreconnect.apple.com", timeout=35)
    try:
        connection.request("PATCH", path, json.dumps(payload), {
            "Content-Type": "application/json", "Authorization": "Bearer " + token("PATCH " + path)})
        response = connection.getresponse()
        body = response.read()
        if response.status != 200 or not manual(json.loads(body)["data"]):
            errors = json.loads(body).get("errors", []) if body.startswith(b"{") else []
            for error in errors:
                print("Apple error:", safe(error.get("code")))
            raise SystemExit("Could not set Manual Release (HTTP %s)" % response.status)
    finally:
        connection.close()
    updated = request(path, "verify manual release")["data"]
    if updated["id"] != draft["id"] or not manual(updated):
        raise SystemExit("Manual Release was not confirmed.")
    return updated


def inspect():
    app = request(APP, "app")["data"]
    versions = request(APP + "/appStoreVersions", "versions")
    for item in versions["data"]:
        a = item["attributes"]
        print("Version", *(safe(a.get(k)) for k in (
            "platform", "versionString", "appStoreState", "appVersionState", "releaseType")),
              "scheduled" if a.get("earliestReleaseDate") else "no scheduled date")
    draft = first_draft(app, versions)
    if not manual(draft) and os.environ.get("LOCK_IOS_DRAFT") == "true":
        draft = lock_release(draft)
    version = "/v1/appStoreVersions/" + draft["id"]
    print("Manual release verified:", manual(draft))
    print("Copyright set:", bool(draft["attributes"].get("copyright")))
    for suffix, fields in (
            ("appStoreVersionLocalizations", ("description", "keywords", "supportUrl")),
            ("appStoreReviewDetail", ("contactEmail", "contactFirstName", "contactLastName", "contactPhone", "notes")),
            ("build", ("version",))):
        result = request(version + "/" + suffix, suffix, True)
        records = (result or {}).get("data") or []
        if not records:
            print(suffix, "missing or unavailable")
        for record in records if isinstance(records, list) else [records]:
            a = record["attributes"]
            print(suffix, safe(a.get("locale")), "missing:", [k for k in fields if not a.get(k)])
    infos = request(APP + "/appInfos", "app info")
    for info in infos["data"]:
        info_path = "/v1/appInfos/" + info["id"]
        for loc in request(info_path + "/appInfoLocalizations", "localizations")["data"]:
            a = loc["attributes"]
            print("Localization", safe(a.get("locale")), "privacy URL set:", bool(a.get("privacyPolicyUrl")))
        for field in ("primaryCategory", "ageRatingDeclaration"):
            print(field, "present:", bool((request(info_path + "/" + field, field, True) or {}).get("data")))
    availability = request(APP + "/appAvailabilityV2", "availability", True)
    print("Availability configured:", bool((availability or {}).get("data")))
    if not manual(draft):
        raise SystemExit("Keep this version unreleased. Set Manual Release before proceeding.")


def test():
    app = {"id": "6852861393", "attributes": {"bundleId": BUNDLE}}
    a = dict(platform="IOS", appStoreState="PREPARE_FOR_SUBMISSION", releaseType="AFTER_APPROVAL")
    versions = {"data": [{"attributes": a}]}
    assert not manual(first_draft(app, versions))
    a["releaseType"] = "MANUAL"
    assert manual(first_draft(app, versions))
    a["earliestReleaseDate"] = "tomorrow"
    assert not manual(first_draft(app, versions))
    for field, value in (("platform", "MAC_OS"), ("appStoreState", "READY_FOR_SALE")):
        saved, a[field] = a[field], value
        try:
            first_draft(app, versions)
        except ValueError:
            pass
        else:
            raise AssertionError("Expected an unsafe draft rejection")
        a[field] = saved
    print("First release checks passed.")


if __name__ == "__main__":
    if sys.argv[1:] == ["--test"]:
        test()
    elif (sys.argv[1:] == ["--inspect"] and os.environ.get("GITHUB_REF") == "refs/heads/main"
          and os.environ.get("GITHUB_REPOSITORY") == "dpinney/keyline"):
        inspect()
    else:
        raise SystemExit("Check the protected workflow on main.")
