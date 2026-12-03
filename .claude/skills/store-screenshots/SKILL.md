---
name: store-screenshots
description: Capture, caption and upload the App Store 6.9" screenshots for JyutKeep. Use when asked to re-shoot, caption, audit or upload store screenshots.
---

## App Store screenshots (capture + upload, all CLI)

```bash
scripts/store_screenshots.sh          # capture 6.9" PNGs into build/screenshots/
python3 scripts/caption_screenshots.py          # overlay story captions → build/screenshots-captioned/
python3 scripts/upload_screenshots.py --audit   # read-only: what ASC holds now
python3 scripts/upload_screenshots.py --dir build/screenshots-captioned   # replace the ASC 6.9" set
```

The capture script resets the app on the iPhone 17 Pro Max simulator (fresh
onboarding + starter pack), pins the status bar to 9:41, drives the
`CantoScreenshots` UI test (its own target/scheme — the normal test run never
touches it), extracts named PNGs from the xcresult, and hard-fails any PNG
that isn't an accepted 6.9" size (1320×2868 / 1290×2796 / 1260×2736). The
number prefix on each file (`01-lookup.png`…) is the store order. An EXIT
trap cleans up after itself on every path: status bar restored, the sim shut
down again (only if the script booted it), hardware-keyboard pref restored.

Two Debug-only launch args in `CantoApp.swift` feed the capture:
`--screenshot-seed` (CantoBux + knight gear so Shop isn't $0) and
`--screenshot-strike` (mounts the pinned flame-strike battle fixture for the
`02-battle` shot). The caption script draws each caption (its `CAPTIONS`
dict) in Silkscreen on a navy backdrop and keeps the exact 1320×2868 size —
a re-shoot never loses captions, and the live set is the captioned one.

**Review loop is mandatory before upload** (same rule as sprites, ADR 0026:
generated art ships only after eyes on it): run the script, Read every PNG
under `SCREENSHOT_DIR:`, judge against the standing screen rules (no emoji,
sprites over labels, nothing half-loaded, keyboard not covering results), fix
and re-run until they pass, and get Kevin's OK — the upload replaces the live
set. Upload goes under display type `APP_IPHONE_67` (that enum covers 6.7"
AND 6.9" — fastlane's mapping, not a typo), auths via `testflight.env`, and
polls until Apple accepts each asset. A Debug capture bundles secrets.json,
so the Lookup shot shows the gold Pick — decide whether that belongs in store
shots before uploading.
