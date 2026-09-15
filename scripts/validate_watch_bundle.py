#!/usr/bin/env python3
"""Validate the embedded companion; device installs also require Watch eligibility."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import fnmatch
from pathlib import Path
import plistlib
import subprocess
import sys


def validate_metadata(phone: dict, watch: dict) -> None:
    if watch.get("WKApplication") is not True:
        raise ValueError("Watch bundle is missing WKApplication=true")
    if watch.get("WKCompanionAppBundleIdentifier") != phone.get("CFBundleIdentifier"):
        raise ValueError("Watch companion identifier does not match the iPhone app")
    if not watch.get("CFBundleIdentifier", "").startswith(phone["CFBundleIdentifier"] + "."):
        raise ValueError("Watch bundle identifier must extend the iPhone identifier")
    for key in ("CFBundleVersion", "CFBundleShortVersionString"):
        if not watch.get(key) or watch.get(key) != phone.get(key):
            raise ValueError(f"Phone and Watch {key} differ")
    if watch.get("UIDeviceFamily") != [4]:
        raise ValueError("Embedded app is not built for Apple Watch")
    if not set(watch.get("CFBundleSupportedPlatforms", [])) & {"WatchOS", "WatchSimulator"}:
        raise ValueError("Embedded app has no watchOS platform")


def validate_profile(profile: dict, bundle_id: str, watch_udid: str,
                     team: str, now: datetime | None = None) -> None:
    now = now or datetime.now(timezone.utc)
    expiration = profile.get("ExpirationDate")
    if not expiration or expiration.replace(tzinfo=timezone.utc) <= now:
        raise ValueError("Watch provisioning profile has expired")
    if team not in profile.get("TeamIdentifier", []):
        raise ValueError("Phone and Watch provisioning teams differ")
    app_id = profile.get("Entitlements", {}).get("application-identifier", "")
    prefixes = profile.get("ApplicationIdentifierPrefix", [])
    if not any(fnmatch.fnmatchcase(f"{prefix}.{bundle_id}", app_id) for prefix in prefixes):
        raise ValueError("Watch provisioning profile does not authorize its bundle identifier")
    if not profile.get("ProvisionsAllDevices") and watch_udid not in profile.get("ProvisionedDevices", []):
        raise ValueError(
            "The embedded Watch provisioning profile does not include the selected Apple Watch. "
            "Register that Watch in Xcode, enable Developer Mode, and rebuild for its destination. "
            "Installing this iPhone build would leave the Watch Install button retrying."
        )


def profile_at(bundle: Path) -> dict:
    data = subprocess.check_output(
        ["security", "cms", "-D", "-i", str(bundle / "embedded.mobileprovision")],
        stderr=subprocess.PIPE,
    )
    return plistlib.loads(data)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--watch-udid", help="Actual Apple Watch UDID, not the paired iPhone UDID")
    parser.add_argument("--device", action="store_true", help="Require verified device signing and Watch eligibility")
    args = parser.parse_args()
    try:
        phone = plistlib.loads((args.app / "Info.plist").read_bytes())
        companions = list((args.app / "Watch").glob("*.app"))
        if len(companions) != 1:
            raise ValueError("Expected exactly one embedded Watch app")
        watch_path = companions[0]
        watch = plistlib.loads((watch_path / "Info.plist").read_bytes())
        validate_metadata(phone, watch)
        if args.device:
            if not args.watch_udid:
                raise ValueError("Device installation requires --watch-udid to verify Watch provisioning")
            if watch["CFBundleSupportedPlatforms"] != ["WatchOS"]:
                raise ValueError("Cannot install a simulator Watch app on a device")
            phone_profile = profile_at(args.app)
            team = phone_profile["TeamIdentifier"][0]
            validate_profile(profile_at(watch_path), watch["CFBundleIdentifier"], args.watch_udid, team)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(args.app)], check=True)
        print("Embedded Watch bundle validated" + (" including device provisioning" if args.device else " (metadata only)"))
        return 0
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Watch validation failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
