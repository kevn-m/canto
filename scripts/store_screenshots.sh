#!/usr/bin/env bash
# Capture the App Store screenshot set headlessly on the simulator.
#
# The loop (same shape as DesignSnapshotTests):
#   1. Run this script. It resets the app on a 6.9" simulator, drives it with
#      the CantoScreenshots UI test, and extracts PNGs to build/screenshots/.
#   2. Open/Read every PNG after "SCREENSHOT_DIR:" and judge it — Kevin's
#      standing rules apply (no emoji, sprites over labels, nothing half-loaded).
#   3. Fix, re-run, re-judge. Only then upload: scripts/upload_screenshots.py
#
# ASC accepts exactly three 6.9" portrait sizes (1320x2868, 1290x2796,
# 1260x2736); anything else fails here rather than at upload.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DEVICE="${DEVICE:-iPhone 17 Pro Max}"
BUNDLE_ID="com.kevinmok.jyutkeep"
RESULT="build/screenshots.xcresult"
OUT="build/screenshots"

UDID="$(xcrun simctl list devices available | grep -F "$DEVICE (" | head -1 | grep -oE '[0-9A-F-]{36}')"
[[ -n "$UDID" ]] || { echo "error: no available simulator named '$DEVICE'" >&2; exit 1; }

# Leave the machine as we found it: shut the sim down only if this script
# booted it, drop the status-bar override, and put the hardware-keyboard
# preference back.
WAS_BOOTED=0
xcrun simctl list devices | grep -F "$UDID" | grep -q "(Booted)" && WAS_BOOTED=1
HW_KB="$(defaults read com.apple.iphonesimulator ConnectHardwareKeyboard 2>/dev/null || echo unset)"
cleanup() {
  xcrun simctl status_bar "$UDID" clear 2>/dev/null || true
  if [[ "$WAS_BOOTED" -eq 0 ]]; then
    xcrun simctl shutdown "$UDID" 2>/dev/null || true
  fi
  if [[ "$HW_KB" == "unset" ]]; then
    defaults delete com.apple.iphonesimulator ConnectHardwareKeyboard 2>/dev/null || true
  else
    defaults write com.apple.iphonesimulator ConnectHardwareKeyboard "$HW_KB" || true
  fi
}
trap cleanup EXIT

echo "==> Booting $DEVICE ($UDID)"
# Soft keyboard must be up or typeText fails ("keyboard not visible").
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false || true
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b

# Fresh app state: onboarding runs and the starter pack fills the Deck.
xcrun simctl uninstall "$UDID" "$BUNDLE_ID" 2>/dev/null || true

xcrun simctl status_bar "$UDID" override \
  --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100

echo "==> Running CantoScreenshots UI test"
rm -rf "$RESULT" "$OUT"
mkdir -p "$OUT"
xcodebuild test -scheme CantoScreenshots \
  -destination "platform=iOS Simulator,id=$UDID" \
  -resultBundlePath "$RESULT" 2>&1 | tail -20
STATUS=${PIPESTATUS[0]}
[[ $STATUS -eq 0 ]] || { echo "error: UI test failed (open $RESULT for the failure screenshot)" >&2; exit $STATUS; }

echo "==> Extracting screenshots"
xcrun xcresulttool export attachments --path "$RESULT" --output-path "$OUT" > /dev/null

# Exported files are named by attachment UUID; manifest.json maps them back
# to the names the test chose, which carry their own _N_UUID suffix — strip
# it so the NN- prefix alone orders the store set.
python3 - "$OUT" <<'PY'
import json, pathlib, re, sys
out = pathlib.Path(sys.argv[1])
manifest = json.loads((out / "manifest.json").read_text())

def walk(node):
    if isinstance(node, dict):
        exported, name = node.get("exportedFileName"), node.get("suggestedHumanReadableName")
        if exported and name:
            yield exported, name
        for v in node.values():
            yield from walk(v)
    elif isinstance(node, list):
        for v in node:
            yield from walk(v)

renamed = 0
for exported, name in walk(manifest):
    src = out / exported
    if not src.exists():
        continue
    stem = re.sub(r"_\d+_[0-9A-Fa-f-]{36}$", "", name.rsplit(".", 1)[0])
    dest, n = out / f"{stem}.png", 2
    while dest.exists():
        dest, n = out / f"{stem}-{n}.png", n + 1
    src.rename(dest)
    renamed += 1
(out / "manifest.json").unlink()
if renamed == 0:
    sys.exit("error: manifest matched no attachments")
print(f"    {renamed} screenshots")
PY

# Dimension gate: ASC rejects anything but these portrait sizes for 6.9".
FAIL=0
for png in "$OUT"/*.png; do
  DIMS="$(sips -g pixelWidth -g pixelHeight "$png" | awk '/pixelWidth/{w=$2} /pixelHeight/{h=$2} END{print w"x"h}')"
  case "$DIMS" in
    1320x2868|1290x2796|1260x2736) ;;
    *) echo "error: $(basename "$png") is $DIMS — not an accepted 6.9\" size" >&2; FAIL=1 ;;
  esac
done
[[ $FAIL -eq 0 ]] || exit 1

echo "SCREENSHOT_DIR: $ROOT/$OUT"
