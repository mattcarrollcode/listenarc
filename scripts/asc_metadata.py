#!/usr/bin/env python3
"""Apply brand/app-store/metadata to App Store Connect.

    scripts/asc_metadata.py                     # show what would change
    scripts/asc_metadata.py --apply             # write it
    scripts/asc_metadata.py --apply --screenshots   # also replace screenshots
    scripts/asc_metadata.py --apply --open-public-link  # enable the beta link

Covers the app info (name, subtitle, privacy URL, categories, age rating),
the editable App Store version (description, keywords, promotional text,
URLs, copyright, review notes), TestFlight test information, and a "Public
beta" external group. App Privacy, accessibility labels, price and
availability are set by hand (docs/release.md). Reads the API key from the
repo-root .env, like release.sh.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import urllib.request

REPO = Path(__file__).resolve().parents[1]
METADATA = REPO / "brand/app-store/metadata"
SCREENSHOTS = REPO / "brand/app-store"
BUNDLE_ID = "app.listenarc"
LOCALE = "en-US"
PUBLIC_GROUP = "Public beta"
PUBLIC_LINK_LIMIT = 50
EDITABLE_STATES = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"}

sys.path.insert(0, str(Path(__file__).resolve().parent))
import testflight  # noqa: E402  (token signing and the request helper)


def load_env():
    env = REPO / ".env"
    if env.exists():
        for line in env.read_text().splitlines():
            line = line.strip().removeprefix("export ").strip()
            if line and not line.startswith("#") and "=" in line:
                key, value = line.split("=", 1)
                os.environ.setdefault(key, value.strip().strip('"').strip("'"))
    path = os.environ.get("ASC_KEY_PATH", "")
    if path and not path.startswith("/"):
        os.environ["ASC_KEY_PATH"] = str(REPO / path)
    for key in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_PATH"):
        if not os.environ.get(key):
            sys.exit(f"Set {key} in .env (see scripts/release.sh)")


def text(name):
    return (METADATA / name).read_text().strip()


class Session:
    def __init__(self, apply):
        self.apply = apply
        self.changes = 0

    def get(self, path):
        return testflight.resource_data(path)

    def patch(self, kind, identifier, current, desired, relationships=None):
        """PATCH only the attributes that differ, and say which."""
        changed = {key: value for key, value in desired.items() if current.get(key) != value}
        if not changed and not relationships:
            return
        for key, value in changed.items():
            shown = value if not isinstance(value, str) or len(value) < 70 else value[:67] + "..."
            print(f"  {kind}.{key}: {json.dumps(current.get(key))[:60]} -> {json.dumps(shown)}")
        for key in relationships or {}:
            print(f"  {kind}.{key} -> {relationships[key]['data']['id']}")
        self.changes += 1
        if self.apply:
            body = {"data": {"type": kind, "id": identifier, "attributes": changed}}
            if relationships:
                body["data"]["relationships"] = relationships
            testflight.request(f"{kind}/{identifier}", body, "PATCH")

    def create(self, kind, attributes, relationships):
        print(f"  create {kind}: {', '.join(attributes)}")
        self.changes += 1
        if not self.apply:
            return None
        body = {"data": {"type": kind, "attributes": attributes, "relationships": relationships}}
        return testflight.request(kind, body, "POST")["data"]


def app_info(session, app):
    print("App info")
    infos = session.get(f"apps/{app}/appInfos")
    info = next((i for i in infos if i["attributes"]["state"] in EDITABLE_STATES), None)
    if info is None:
        print("  no editable app info (a version is in review or live); skipped")
        return
    localizations = session.get(f"appInfos/{info['id']}/appInfoLocalizations")
    localization = next(l for l in localizations if l["attributes"]["locale"] == LOCALE)
    session.patch("appInfoLocalizations", localization["id"], localization["attributes"], {
        "name": text("en-US/name.txt"),
        "subtitle": text("en-US/subtitle.txt"),
        "privacyPolicyUrl": text("en-US/privacy_url.txt"),
    })
    primary, secondary = text("categories.txt").split()
    current = {}
    for key in ("primaryCategory", "secondaryCategory"):
        data = testflight.request(f"appInfos/{info['id']}/relationships/{key}").get("data")
        current[key] = data and data["id"]
    if current != {"primaryCategory": primary, "secondaryCategory": secondary}:
        session.patch("appInfos", info["id"], {}, {}, relationships={
            "primaryCategory": {"data": {"type": "appCategories", "id": primary}},
            "secondaryCategory": {"data": {"type": "appCategories", "id": secondary}},
        })
    rating = session.get(f"appInfos/{info['id']}/ageRatingDeclaration")
    answers = {k: v for k, v in json.loads(text("age_rating.json")).items() if not k.startswith("_")}
    session.patch("ageRatingDeclarations", rating["id"], rating["attributes"], answers)


def version(session, app):
    versions = session.get(f"apps/{app}/appStoreVersions?filter[platform]=IOS")
    editable = [v for v in versions if v["attributes"]["appStoreState"] in EDITABLE_STATES]
    if not editable:
        print("App Store version\n  no editable version; skipped")
        return
    current = editable[0]
    print(f"App Store version {current['attributes']['versionString']}")
    session.patch("appStoreVersions", current["id"], current["attributes"],
                  {"copyright": text("copyright.txt")})
    localizations = session.get(f"appStoreVersions/{current['id']}/appStoreVersionLocalizations")
    localization = next(l for l in localizations if l["attributes"]["locale"] == LOCALE)
    session.patch("appStoreVersionLocalizations", localization["id"], localization["attributes"], {
        "description": text("en-US/description.txt"),
        "keywords": text("en-US/keywords.txt"),
        "promotionalText": text("en-US/promotional_text.txt"),
        "supportUrl": text("en-US/support_url.txt"),
        "marketingUrl": text("en-US/marketing_url.txt"),
    })
    review = testflight.request(f"appStoreVersions/{current['id']}/appStoreReviewDetail").get("data")
    # The contact is the beta review contact, already filled in by hand.
    contact = session.get(f"apps/{app}/betaAppReviewDetail")["attributes"]
    desired = {key: contact.get(key) for key in
               ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")}
    desired.update({"notes": text("review/notes.txt"), "demoAccountRequired": False})
    if review:
        session.patch("appStoreReviewDetails", review["id"], review["attributes"], desired)
    else:
        session.create("appStoreReviewDetails", desired, {
            "appStoreVersion": {"data": {"type": "appStoreVersions", "id": current["id"]}}})
    return localization["id"]


def testflight_info(session, app):
    print("TestFlight")
    localizations = session.get(f"apps/{app}/betaAppLocalizations")
    localization = next(l for l in localizations if l["attributes"]["locale"] == LOCALE)
    session.patch("betaAppLocalizations", localization["id"], localization["attributes"], {
        "description": text("testflight/description.txt"),
        "feedbackEmail": text("testflight/feedback_email.txt"),
        "marketingUrl": text("en-US/marketing_url.txt"),
        "privacyPolicyUrl": text("en-US/privacy_url.txt"),
    })
    detail = session.get(f"apps/{app}/betaAppReviewDetail")
    session.patch("betaAppReviewDetails", detail["id"], detail["attributes"],
                  {"notes": text("review/notes.txt")})


def public_group(session, app, open_link):
    groups = session.get(f"apps/{app}/betaGroups")
    group = next((g for g in groups if g["attributes"]["name"] == PUBLIC_GROUP
                  and not g["attributes"]["isInternalGroup"]), None)
    print(f"Group \"{PUBLIC_GROUP}\"")
    if group is None:
        group = session.create("betaGroups", {"name": PUBLIC_GROUP, "feedbackEnabled": True}, {
            "app": {"data": {"type": "apps", "id": app}}})
        if group is None:
            return
    if open_link:
        session.patch("betaGroups", group["id"], group["attributes"], {
            "publicLinkEnabled": True,
            "publicLinkLimitEnabled": True,
            "publicLinkLimit": group["attributes"].get("publicLinkLimit") or PUBLIC_LINK_LIMIT,
        })
    if session.apply:
        link = session.get(f"betaGroups/{group['id']}")["attributes"].get("publicLink")
        print(f"  public link: {link or 'not enabled (--open-public-link)'}")


SCREENSHOT_SETS = {
    "APP_IPHONE_67": sorted(SCREENSHOTS.glob("[0-9]-*.png")),
    "APP_WATCH_ULTRA": sorted((SCREENSHOTS / "watch").glob("*.png")),
}


def screenshots(session, localization):
    """Replace each set with the files in brand/app-store, in name order."""
    print("Screenshots")
    # Validate every local set before deleting anything in App Store Connect.
    for display, files in SCREENSHOT_SETS.items():
        if not files or any(not path.is_file() or path.stat().st_size == 0 for path in files):
            raise ValueError(f"Missing or empty local screenshots for {display}")
    sets = {s["attributes"]["screenshotDisplayType"]: s for s in
            session.get(f"appStoreVersionLocalizations/{localization}/appScreenshotSets")}
    for display, files in SCREENSHOT_SETS.items():
        print(f"  {display}: {', '.join(f.name for f in files)}")
        session.changes += 1
        if not session.apply:
            continue
        if display in sets:
            for old in session.get(f"appScreenshotSets/{sets[display]['id']}/appScreenshots"):
                testflight.request(f"appScreenshots/{old['id']}", method="DELETE")
            set_id = sets[display]["id"]
        else:
            set_id = testflight.request("appScreenshotSets", {"data": {
                "type": "appScreenshotSets", "attributes": {"screenshotDisplayType": display},
                "relationships": {"appStoreVersionLocalization": {"data": {
                    "type": "appStoreVersionLocalizations", "id": localization}}}}}, "POST")["data"]["id"]
        for path in files:
            upload(set_id, path)


def upload(set_id, path):
    data = path.read_bytes()
    reservation = testflight.request("appScreenshots", {"data": {
        "type": "appScreenshots", "attributes": {"fileName": path.name, "fileSize": len(data)},
        "relationships": {"appScreenshotSet": {"data": {"type": "appScreenshotSets", "id": set_id}}}}},
        "POST")["data"]
    for operation in reservation["attributes"]["uploadOperations"]:
        chunk = data[operation["offset"]:operation["offset"] + operation["length"]]
        headers = {h["name"]: h["value"] for h in operation.get("requestHeaders", [])}
        request = urllib.request.Request(operation["url"], data=chunk, method=operation["method"], headers=headers)
        with urllib.request.urlopen(request, timeout=120):
            pass
    testflight.request(f"appScreenshots/{reservation['id']}", {"data": {
        "type": "appScreenshots", "id": reservation["id"],
        "attributes": {"uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()}}}, "PATCH")
    print(f"    uploaded {path.name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--apply", action="store_true", help="write the changes (default: show them)")
    parser.add_argument("--screenshots", action="store_true", help="replace the App Store screenshots")
    parser.add_argument("--open-public-link", action="store_true",
                        help=f"enable the public TestFlight link, limited to {PUBLIC_LINK_LIMIT}")
    args = parser.parse_args()
    load_env()
    session = Session(args.apply)
    apps = session.get(f"apps?filter[bundleId]={BUNDLE_ID}")
    if not apps:
        sys.exit(f"No app with bundle ID {BUNDLE_ID}")
    app = apps[0]["id"]
    app_info(session, app)
    localization = version(session, app)
    testflight_info(session, app)
    public_group(session, app, args.open_public_link)
    if args.screenshots and localization:
        screenshots(session, localization)
    verb = "Applied" if args.apply else "Would apply"
    print(f"{verb} {session.changes} change(s).{'' if args.apply else ' Run with --apply to write.'}")


if __name__ == "__main__":
    main()
