#!/usr/bin/env python3
"""Upload build/screenshots/*.png to App Store Connect as the iPhone 6.9" set.

Replace-all: deletes the existing APP_IPHONE_67 screenshots, uploads in
filename order (NN-screen.png from store_screenshots.sh), commits each with an
MD5 checksum, and polls until Apple accepts them. Only upload screenshots a
human has approved — run scripts/store_screenshots.sh and review first.

  python3 scripts/upload_screenshots.py            # upload
  python3 scripts/upload_screenshots.py --audit    # read-only: show what ASC holds

Auth rides scripts/testflight.env (KEY_ID/ISSUER_ID — the Admin key works for
this). First run creates build/ascvenv for pyjwt+cryptography and re-execs.
"""
import argparse
import hashlib
import json
import os
import pathlib
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
VENV = ROOT / "build" / "ascvenv"
API = "https://api.appstoreconnect.apple.com/v1"
BUNDLE_ID = "com.kevinmok.jyutkeep"
DISPLAY_TYPE = "APP_IPHONE_67"  # the 6.9" slot; accepts 1320x2868/1290x2796/1260x2736
ACCEPTED_SIZES = {(1320, 2868), (1290, 2796), (1260, 2736)}


def ensure_venv():
    if os.environ.get("ASC_VENV") == "1":
        return
    py = VENV / "bin" / "python3"
    if not py.exists():
        print(f"==> Creating venv {VENV}")
        subprocess.run([sys.executable, "-m", "venv", str(VENV)], check=True)
        subprocess.run([str(VENV / "bin" / "pip"), "install", "-q", "pyjwt", "cryptography"], check=True)
    os.execve(str(py), [str(py)] + sys.argv, {**os.environ, "ASC_VENV": "1"})


def token():
    env = {}
    for line in (ROOT / "scripts" / "testflight.env").read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    import jwt
    key = (pathlib.Path.home() / ".appstoreconnect" / "private_keys" / f"AuthKey_{env['KEY_ID']}.p8").read_text()
    now = int(time.time())
    return jwt.encode(
        {"iss": env["ISSUER_ID"], "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
        key, algorithm="ES256", headers={"kid": env["KEY_ID"]},
    )


def call(method, url, body=None, headers=None, raw=False):
    req = urllib.request.Request(url, method=method)
    # Upload operations are presigned (auth in the query string); S3 400s a
    # request that also carries an Authorization header.
    if not raw:
        req.add_header("Authorization", f"Bearer {TOKEN}")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    data = None
    if body is not None:
        data = body if raw else json.dumps(body).encode()
        if not raw:
            req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, data=data) as resp:
            text = resp.read()
            return json.loads(text) if text else None
    except urllib.error.HTTPError as e:
        sys.exit(f"error: {method} {url} -> {e.code}\n{e.read().decode()[:2000]}")


def png_size(path):
    head = path.read_bytes()[:24]
    if head[:8] != b"\x89PNG\r\n\x1a\n":
        sys.exit(f"error: {path.name} is not a PNG")
    w, h = struct.unpack(">II", head[16:24])
    return w, h


def find_set(loc_id):
    sets = call("GET", f"{API}/appStoreVersionLocalizations/{loc_id}/appScreenshotSets")["data"]
    return next((s for s in sets if s["attributes"]["screenshotDisplayType"] == DISPLAY_TYPE), None)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=str(ROOT / "build" / "screenshots"))
    ap.add_argument("--version", default="1.0")
    ap.add_argument("--locale", default="en-AU")
    ap.add_argument("--audit", action="store_true", help="read-only: list what ASC currently holds")
    args = ap.parse_args()

    apps = call("GET", f"{API}/apps?filter[bundleId]={BUNDLE_ID}")["data"]
    if not apps:
        sys.exit(f"error: no ASC app for {BUNDLE_ID}")
    app_id = apps[0]["id"]
    versions = call("GET", f"{API}/apps/{app_id}/appStoreVersions?filter[versionString]={args.version}")["data"]
    if not versions:
        sys.exit(f"error: no App Store version {args.version}")
    locs = call("GET", f"{API}/appStoreVersions/{versions[0]['id']}/appStoreVersionLocalizations")["data"]
    loc = next((l for l in locs if l["attributes"]["locale"] == args.locale), None)
    if loc is None:
        sys.exit(f"error: no {args.locale} localization (have: {[l['attributes']['locale'] for l in locs]})")

    shot_set = find_set(loc["id"])

    if args.audit:
        if shot_set is None:
            print(f"{DISPLAY_TYPE}: no set exists for {args.locale} {args.version}")
            return
        shots = call("GET", f"{API}/appScreenshotSets/{shot_set['id']}/appScreenshots")["data"]
        print(f"{DISPLAY_TYPE} set {shot_set['id']}: {len(shots)} screenshots")
        for s in shots:
            a = s["attributes"]
            state = (a.get("assetDeliveryState") or {}).get("state")
            print(f"  {a['fileName']}  {state}")
        return

    pngs = sorted(pathlib.Path(args.dir).glob("*.png"))
    if not pngs:
        sys.exit(f"error: no PNGs in {args.dir} — run scripts/store_screenshots.sh first")
    if len(pngs) > 10:
        sys.exit(f"error: {len(pngs)} screenshots; ASC allows 10 per set")
    for p in pngs:
        if png_size(p) not in ACCEPTED_SIZES:
            sys.exit(f"error: {p.name} is {png_size(p)} — not an accepted 6.9\" size")

    if shot_set is None:
        shot_set = call("POST", f"{API}/appScreenshotSets", {"data": {
            "type": "appScreenshotSets",
            "attributes": {"screenshotDisplayType": DISPLAY_TYPE},
            "relationships": {"appStoreVersionLocalization": {
                "data": {"type": "appStoreVersionLocalizations", "id": loc["id"]}}},
        }})["data"]
        print(f"==> Created {DISPLAY_TYPE} set")

    existing = call("GET", f"{API}/appScreenshotSets/{shot_set['id']}/appScreenshots")["data"]
    for s in existing:
        call("DELETE", f"{API}/appScreenshots/{s['id']}")
    if existing:
        print(f"==> Deleted {len(existing)} existing screenshots")

    uploaded = []
    for p in pngs:
        blob = p.read_bytes()
        shot = call("POST", f"{API}/appScreenshots", {"data": {
            "type": "appScreenshots",
            "attributes": {"fileName": p.name, "fileSize": len(blob)},
            "relationships": {"appScreenshotSet": {
                "data": {"type": "appScreenshotSets", "id": shot_set["id"]}}},
        }})["data"]
        for op in shot["attributes"]["uploadOperations"]:
            chunk = blob[op["offset"]: op["offset"] + op["length"]]
            call(op["method"], op["url"], body=chunk, raw=True,
                 headers={h["name"]: h["value"] for h in op["requestHeaders"]})
        call("PATCH", f"{API}/appScreenshots/{shot['id']}", {"data": {
            "type": "appScreenshots", "id": shot["id"],
            "attributes": {"uploaded": True, "sourceFileChecksum": hashlib.md5(blob).hexdigest()},
        }})
        uploaded.append((p.name, shot["id"]))
        print(f"==> Uploaded {p.name}")

    print("==> Waiting for Apple to accept them")
    deadline = time.time() + 300
    pending = dict(uploaded)
    while pending and time.time() < deadline:
        time.sleep(5)
        for name, sid in list(pending.items()):
            state = call("GET", f"{API}/appScreenshots/{sid}")["data"]["attributes"]["assetDeliveryState"]["state"]
            if state == "COMPLETE":
                del pending[name]
            elif state == "FAILED":
                sys.exit(f"error: {name} FAILED asset processing")
    if pending:
        sys.exit(f"error: timed out waiting on {sorted(pending)}")
    print(f"==> Done: {len(uploaded)} screenshots live in the {args.locale} {DISPLAY_TYPE} set")


if __name__ == "__main__":
    ensure_venv()
    TOKEN = token()
    main()
