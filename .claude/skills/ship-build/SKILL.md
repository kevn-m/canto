---
name: ship-build
description: Put a Canto build on a physical iPhone, by USB/Wi-Fi with deploy_device.sh or off-network via TestFlight. Use when asked to deploy, install on the phone, or upload to TestFlight.
---

## Build to a physical iPhone (CLI, no Xcode GUI)

```bash
scripts/deploy_device.sh          # auto-picks the one connected iPhone
scripts/deploy_device.sh <udid>   # or target a specific device
```

Builds, signs (team baked into `project.yml`), installs, and launches. **Not
remote-over-internet** — the script fails loud unless the phone is reachable (USB,
or wireless debugging on the *same Wi-Fi*), UNLOCKED and awake, and the developer
profile trusted once (Settings → General → VPN & Device Management). iOS rejects
installs to a locked phone; no flag bypasses that.

Free/personal signing expires after 7 days — re-run to reinstall. Mic, TTS, and
the launch intent are device-only, unverifiable on the simulator. Kevin's iPhone
14 Pro Max has no Action Button (15 Pro+ only) — trigger `StartListeningIntent`
via Back Tap, Siri, or the Shortcuts app.

## Send a build to a phone that's off the network (TestFlight)

`deploy_device.sh` only works when the phone is on the Mac's Wi-Fi. To get a
build to a phone that's out with you, upload to TestFlight instead:

```bash
scripts/upload_testflight.sh
```

Archives, exports, and uploads (auto-bumps the build number). Send-and-wait, not
instant: Apple processes it (minutes), then it shows in the TestFlight app to
install. Needs one-time setup — an App Store Connect API key, an app record, and
`scripts/testflight.env` (gitignored) — all documented in the script's header.
