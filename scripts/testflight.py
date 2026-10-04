#!/usr/bin/env python3
"""Assign an uploaded ListenArc build to an existing external TestFlight group."""
import argparse
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = "https://api.appstoreconnect.apple.com/v1/"


def token():
    def encode(value):
        return base64.urlsafe_b64encode(value).rstrip(b"=")
    now = int(time.time())
    message = b".".join(encode(json.dumps(value).encode()) for value in (
        {"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"},
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now - 30,
         "exp": now + 300, "aud": "appstoreconnect-v1"},
    ))
    signed = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
        input=message, capture_output=True,
    )
    if signed.returncode:
        raise RuntimeError("Cannot sign API token; check ASC_KEY_PATH contains an EC private key")
    # OpenSSL returns DER-encoded ECDSA integers; JWT requires two 32-byte integers.
    der = signed.stdout
    if len(der) < 8 or der[0] != 0x30 or der[2] != 0x02:
        raise RuntimeError("Unexpected API-key signature format")
    r_end = 4 + der[3]
    if der[r_end] != 0x02:
        raise RuntimeError("Unexpected API-key signature format")
    r = int.from_bytes(der[4:r_end], "big")
    s = int.from_bytes(der[r_end + 2:], "big")
    return (message + b"." + encode(r.to_bytes(32, "big") + s.to_bytes(32, "big"))).decode()


def request(path, data=None, method=None):
    url = BASE + path
    for attempt in range(5):
        req = urllib.request.Request(
            url, data=None if data is None else json.dumps(data).encode(), method=method,
            headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                body = response.read()
                return json.loads(body) if body else {}
        except urllib.error.HTTPError as error:
            if error.code in (429, 500, 502, 503, 504) and attempt < 4:
                time.sleep(min(30, 2 ** (attempt + 1)))
                continue
            try:
                details = json.loads(error.read()).get("errors", [])
                message = "; ".join(e.get("detail") or e.get("title", "") for e in details)
            except (ValueError, TypeError):
                message = "Request rejected"
            raise RuntimeError(f"App Store Connect HTTP {error.code}: {message}") from None
        except urllib.error.URLError as error:
            if attempt < 4:
                time.sleep(2 ** (attempt + 1))
                continue
            raise RuntimeError(f"Cannot reach App Store Connect: {error.reason}") from None


def resource_data(path):
    """Read a resource or all pages of a collection using the same API origin."""
    page = request(path)
    result = page["data"]
    if not isinstance(result, list):
        return result
    while page.get("links", {}).get("next"):
        next_url = page["links"]["next"]
        if not next_url.startswith(BASE):
            raise RuntimeError("Unexpected pagination URL")
        page = request(next_url[len(BASE):])
        result.extend(page["data"])
    return result


def listing(path, **filters):
    query = {f"filter[{key}]": value for key, value in filters.items()}
    query["limit"] = "200"
    return resource_data(path + "?" + urllib.parse.urlencode(query))


def app_id():
    apps = listing("apps", bundleId="app.listenarc")
    if len(apps) != 1:
        raise RuntimeError("API key must have access to the app.listenarc app")
    return apps[0]["id"]


def resolve_group(app):
    group_id = os.environ.get("ASC_BETA_GROUP_ID")
    name = os.environ.get("ASC_BETA_GROUP_NAME")
    groups = listing(f"apps/{app}/betaGroups")
    matches = [g for g in groups if (g["id"] == group_id if group_id else g["attributes"]["name"] == name)]
    if len(matches) != 1 or matches[0]["attributes"]["isInternalGroup"]:
        raise RuntimeError("Configure ASC_BETA_GROUP_ID or ASC_BETA_GROUP_NAME to identify one existing external ListenArc group")
    return matches[0]["id"]


def distribute(app, group, version, build, timeout):
    deadline = time.monotonic() + timeout
    while True:
        builds = listing("builds", app=app, version=build, **{"preReleaseVersion.version": version, "preReleaseVersion.platform": "IOS"})
        if len(builds) > 1:
            raise RuntimeError("Multiple builds match the requested version and build number")
        if builds:
            state = builds[0]["attributes"]["processingState"]
            if state in ("FAILED", "INVALID"):
                raise RuntimeError(f"Apple marked build {build} {state}; inspect TestFlight processing errors")
            if state == "VALID":
                build_id = builds[0]["id"]
                encryption = builds[0]["attributes"].get("usesNonExemptEncryption")
                if encryption is True:
                    raise RuntimeError("Build declares non-exempt encryption; resolve its compliance documentation in App Store Connect")
                if encryption is None:
                    # ListenArc uses only OS networking and SHA-256 hashing.
                    request(f"builds/{build_id}", {"data": {"type": "builds", "id": build_id,
                        "attributes": {"usesNonExemptEncryption": False}}}, method="PATCH")
                assigned = listing(f"betaGroups/{group}/builds")
                if not any(b["id"] == build_id for b in assigned):
                    request(f"betaGroups/{group}/relationships/builds", {"data": [{"type": "builds", "id": build_id}]})
                print(f"Build {version} ({build}) assigned to external group {group}.")
                print("External availability remains subject to TestFlight beta review approval.")
                return
        if time.monotonic() >= deadline:
            raise RuntimeError("Timed out waiting for Apple to process the uploaded build. Retry with release.sh --distribute-only " + build + " --version " + version)
        print("Waiting for TestFlight build processing…", flush=True)
        time.sleep(min(15, max(0, deadline - time.monotonic())))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("preflight", "distribute"))
    parser.add_argument("--version")
    parser.add_argument("--build")
    args = parser.parse_args()
    try:
        timeout = int(os.environ.get("ASC_PROCESSING_TIMEOUT", "1800"))
        if timeout <= 0:
            raise ValueError("ASC_PROCESSING_TIMEOUT must be positive")
        app = app_id()
        group = resolve_group(app)
        if args.action == "preflight":
            print(f"External TestFlight group verified: {group}")
        else:
            if not args.version or not args.build:
                parser.error("distribute requires --version and --build")
            distribute(app, group, args.version, args.build, timeout)
    except (RuntimeError, ValueError, KeyError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
