from datetime import datetime, timedelta, timezone
import importlib.util
from pathlib import Path
import pytest

spec = importlib.util.spec_from_file_location("validate_watch_bundle", Path(__file__).parents[1] / "validate_watch_bundle.py")
validator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(validator)


def profile(devices):
    return {"ExpirationDate": datetime.now(timezone.utc) + timedelta(days=10),
            "TeamIdentifier": ["TEAM"], "ApplicationIdentifierPrefix": ["TEAM"],
            "Entitlements": {"application-identifier": "TEAM.app.listenarc.*"},
            "ProvisionedDevices": devices}


def test_phone_and_mac_profile_cannot_install_on_watch():
    with pytest.raises(ValueError, match="does not include the selected Apple Watch"):
        validator.validate_profile(profile(["phone", "mac"]), "app.listenarc.watchkitapp", "watch", "TEAM")


def test_registered_watch_profile_is_accepted():
    validator.validate_profile(profile(["phone", "watch"]), "app.listenarc.watchkitapp", "watch", "TEAM")


@pytest.mark.parametrize("change", ["expired", "bundle", "team"])
def test_invalid_watch_signing_is_rejected(change):
    value = profile(["watch"])
    if change == "expired":
        value["ExpirationDate"] = datetime(2000, 1, 1)
    elif change == "bundle":
        value["Entitlements"]["application-identifier"] = "TEAM.unrelated.*"
    else:
        value["TeamIdentifier"] = ["OTHER"]
    with pytest.raises(ValueError):
        validator.validate_profile(value, "app.listenarc.watchkitapp", "watch", "TEAM")


def test_embedded_watch_metadata():
    phone = {"CFBundleIdentifier": "app.listenarc", "CFBundleVersion": "80.123", "CFBundleShortVersionString": "1.0"}
    watch = {**phone, "CFBundleIdentifier": "app.listenarc.watchkitapp", "WKApplication": True,
             "WKCompanionAppBundleIdentifier": "app.listenarc", "UIDeviceFamily": [4],
             "CFBundleSupportedPlatforms": ["WatchOS"]}
    validator.validate_metadata(phone, watch)
    for key, value in [("CFBundleVersion", "1"), ("WKApplication", False),
                       ("WKCompanionAppBundleIdentifier", "wrong"), ("UIDeviceFamily", [1]),
                       ("CFBundleSupportedPlatforms", ["iPhoneOS"])]:
        with pytest.raises(ValueError):
            validator.validate_metadata(phone, {**watch, key: value})
