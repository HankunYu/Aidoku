#!/usr/bin/env python3
"""Promote an uploaded build to an external TestFlight group.

Waits for App Store Connect to finish processing the build, sets its
"What to Test" notes, submits it for Beta App Review and adds it to the
external group. Testers in the group receive it once the review passes.

Credentials come from the environment: ASC_KEY_ID, ASC_ISSUER_ID and
ASC_KEY_P8 (contents of the .p8 App Store Connect API key).
"""

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

API = "https://api.appstoreconnect.apple.com/v1"
POLL_INTERVAL = 60
WHATS_NEW_LIMIT = 4000


class ApiError(Exception):
    def __init__(self, status, body):
        self.status = status
        self.body = body
        try:
            errors = json.loads(body).get("errors", [])
            detail = "; ".join(e.get("detail") or e.get("title", "") for e in errors)
        except ValueError:
            detail = body
        super().__init__(f"HTTP {status}: {detail}")


def token():
    # tokens may live at most 20 minutes, so a fresh one is signed per request
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"},
        os.environ["ASC_KEY_P8"],
        algorithm="ES256",
        headers={"kid": os.environ["ASC_KEY_ID"]},
    )


def request(method, path, params=None, body=None):
    url = API + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {token()}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as e:
        raise ApiError(e.code, e.read().decode(errors="replace")) from None
    return json.loads(raw) if raw else None


def find_app(bundle_id):
    apps = request("GET", "/apps", {"filter[bundleId]": bundle_id})["data"]
    if not apps:
        sys.exit(f"No App Store Connect app with bundle id {bundle_id}")
    return apps[0]


def wait_for_build(app_id, version, build_number, timeout):
    deadline = time.time() + timeout
    params = {
        "filter[app]": app_id,
        "filter[version]": build_number,
        "filter[preReleaseVersion.version]": version,
    }
    while True:
        builds = request("GET", "/builds", params)["data"]
        state = builds[0]["attributes"]["processingState"] if builds else "NOT_FOUND"
        print(f"Build {version} ({build_number}): {state}", flush=True)
        if state == "VALID":
            return builds[0]
        if state in ("FAILED", "INVALID"):
            sys.exit(f"Build processing ended with state {state}")
        if time.time() > deadline:
            sys.exit(f"Timed out waiting for build processing (last state {state})")
        time.sleep(POLL_INTERVAL)


def set_whats_new(app, build_id, text):
    text = text[:WHATS_NEW_LIMIT]
    existing = request("GET", f"/builds/{build_id}/betaBuildLocalizations")["data"]
    if existing:
        for loc in existing:
            request("PATCH", f"/betaBuildLocalizations/{loc['id']}", body={
                "data": {"type": "betaBuildLocalizations", "id": loc["id"], "attributes": {"whatsNew": text}},
            })
        return
    request("POST", "/betaBuildLocalizations", body={
        "data": {
            "type": "betaBuildLocalizations",
            "attributes": {"locale": app["attributes"]["primaryLocale"], "whatsNew": text},
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}},
        },
    })


def find_external_group(app_id, name):
    groups = request("GET", "/betaGroups", {"filter[app]": app_id, "filter[name]": name})["data"]
    groups = [g for g in groups if g["attributes"]["name"] == name]
    if not groups:
        sys.exit(f"No beta group named {name!r}")
    group = groups[0]
    if group["attributes"]["isInternalGroup"]:
        sys.exit(f"Beta group {name!r} is an internal group")
    return group


def submit_for_review(build_id):
    result = request("POST", "/betaAppReviewSubmissions", body={
        "data": {
            "type": "betaAppReviewSubmissions",
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}},
        },
    })
    return result["data"]["attributes"]["betaReviewState"]


def add_to_group(group_id, build_id):
    request("POST", f"/betaGroups/{group_id}/relationships/builds", body={
        "data": [{"type": "builds", "id": build_id}],
    })


def write_output(name, value):
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a") as f:
            f.write(f"{name}={value}\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--version", required=True, help="CFBundleShortVersionString")
    parser.add_argument("--build", required=True, help="CFBundleVersion")
    parser.add_argument("--group", required=True, help="external beta group name")
    parser.add_argument("--whats-new-file", help="file holding the What to Test notes")
    parser.add_argument("--timeout", type=int, default=75 * 60, help="seconds to wait for processing")
    args = parser.parse_args()

    app = find_app(args.bundle_id)
    group = find_external_group(app["id"], args.group)
    build = wait_for_build(app["id"], args.version, args.build, args.timeout)

    if args.whats_new_file:
        with open(args.whats_new_file) as f:
            text = f.read().strip()
        if text:
            set_whats_new(app, build["id"], text)
            print("Set What to Test notes")

    try:
        review_state = submit_for_review(build["id"])
    except ApiError as e:
        # surfaces cases such as another build of this version still waiting for review
        sys.exit(f"Beta App Review submission failed: {e}")
    print(f"Submitted for Beta App Review: {review_state}")
    write_output("review_state", review_state)

    add_to_group(group["id"], build["id"])
    print(f"Added to group {args.group!r}")


if __name__ == "__main__":
    main()
