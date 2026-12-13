#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Builds the app for the iOS Simulator, launches it on an iPad and an iPhone
# simulator and saves a screenshot of each (plus the app's log), so UI work
# can be checked from CI without a device.
#
# Needs an xcframework with an ios-arm64-simulator slice in Prebuilt/
# (Bridge/build-xcframework.sh). Bash 3.2 compatible.
#
# Environment:
#   XCODEGEN   path to the xcodegen binary (default: from PATH)
#   OUT_DIR    where screenshots and logs are written (default: <repo>/build/screens)
#   SETTLE     seconds to wait after launch before the screenshot (default 20)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/orcapad-sim"
OUT_DIR="${OUT_DIR:-$ROOT/build/screens}"
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || true)}"
SETTLE="${SETTLE:-20}"
BUNDLE_ID="ie.duz.OrcaPad"

fail() { echo "::error::$*" >&2; exit 1; }
step() { echo "==> $*"; }

[ -n "$XCODEGEN" ] && [ -x "$XCODEGEN" ] || fail "xcodegen not found (set XCODEGEN)"
[ -d "$ROOT/Prebuilt/OrcaBridgeCore.xcframework/ios-arm64-simulator" ] ||
    fail "Prebuilt/OrcaBridgeCore.xcframework has no simulator slice"
rm -rf "$WORK"
mkdir -p "$WORK" "$OUT_DIR"

step "generating the Xcode project"
ORCAPAD_TEAM_ID="" ORCAPAD_PROFILE_UUID="" \
    "$XCODEGEN" generate --spec "$ROOT/Distribution/project.yml" --project "$ROOT/Distribution"

step "building for the simulator"
xcodebuild -project "$ROOT/Distribution/OrcaPad.xcodeproj" -scheme OrcaPadApp \
    -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$WORK/dd" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO \
    DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
    build
APP="$WORK/dd/Build/Products/Debug-iphonesimulator/OrcaPad.app"
[ -d "$APP" ] || fail "no simulator app at $APP"

step "choosing simulators"
xcrun simctl list -j runtimes > "$WORK/runtimes.json"
/usr/bin/python3 - "$WORK/runtimes.json" > "$WORK/devices.txt" <<'PY'
import json, re, sys
runtimes = [r for r in json.load(open(sys.argv[1]))["runtimes"]
            if r.get("isAvailable") and r.get("platform", "iOS") == "iOS"]
if not runtimes:
    sys.exit("no available iOS simulator runtime")
def version(r):
    return tuple(int(p) for p in re.findall(r"\d+", r["version"]))
runtime = max(runtimes, key=version)
types = runtime.get("supportedDeviceTypes", [])
def pick(preferences):
    for pattern in preferences:
        hits = [t for t in types if re.search(pattern, t["name"])]
        if hits:
            return sorted(hits, key=lambda t: t["name"])[-1]
    sys.exit(f"no device type matching {preferences}")
ipad = pick([r"^iPad Pro 11-inch", r"^iPad Pro", r"^iPad"])
iphone = pick([r"^iPhone 17$", r"^iPhone \d+$", r"^iPhone"])
for label, t in (("ipad", ipad), ("iphone", iphone)):
    print(f"{label}\t{t['identifier']}\t{runtime['identifier']}\t{t['name']}\t{runtime['name']}")
PY
cat "$WORK/devices.txt"

while IFS=$'\t' read -r label devtype runtime devname runtimename; do
    step "$label: $devname on $runtimename"
    UDID="$(xcrun simctl create "orcapad-$label" "$devtype" "$runtime")"
    xcrun simctl boot "$UDID"
    xcrun simctl bootstatus "$UDID" -b >/dev/null
    xcrun simctl install "$UDID" "$APP"
    # Launch arguments land in the app's UserDefaults argument domain:
    # no Tip of the Day sheet over the screen being captured.
    xcrun simctl launch "$UDID" "$BUNDLE_ID" -tips.enabled NO
    sleep "$SETTLE"
    xcrun simctl io "$UDID" screenshot "$OUT_DIR/$label-launch.png"
    if xcrun simctl spawn "$UDID" launchctl list | grep -q "$BUNDLE_ID"; then
        echo "$label: app still running after ${SETTLE}s"
    else
        echo "::warning::$label: the app is not running ${SETTLE}s after launch (crash?)"
    fi
    xcrun simctl spawn "$UDID" log show --last 2m --style compact \
        --predicate 'process == "OrcaPad"' > "$OUT_DIR/$label-app.log" 2>&1 || true
    xcrun simctl shutdown "$UDID" || true
    xcrun simctl delete "$UDID" || true
done < "$WORK/devices.txt"
ls -l "$OUT_DIR"
