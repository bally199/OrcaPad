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
#   SETTLE     seconds to wait after launch before the screenshot (default 18)
#   TABS       pages to capture (default "home prepare preview device")
#   IPAD_ROTATION   degrees clockwise to turn iPad captures upright (default 90)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/orcapad-sim"
OUT_DIR="${OUT_DIR:-$ROOT/build/screens}"
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || true)}"
SETTLE="${SETTLE:-18}"
TABS="${TABS:-home prepare preview device}"
IPAD_ROTATION="${IPAD_ROTATION:-90}"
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

# The simulator cannot be rotated from the command line, and an iPad app
# that supports every orientation ignores orientation requests. The
# desktop-style layout is a landscape layout first, so THIS build (never the
# shipped one) is landscape-only on iPad.
step "building for the simulator"
xcodebuild -project "$ROOT/Distribution/OrcaPad.xcodeproj" -scheme OrcaPadApp \
    -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$WORK/dd" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad=UIInterfaceOrientationLandscapeRight \
    INFOPLIST_KEY_UIRequiresFullScreen=YES \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
    build
APP="$WORK/dd/Build/Products/Debug-iphonesimulator/OrcaPad.app"
[ -d "$APP" ] || fail "no simulator app at $APP"

# capture <udid> <label> <tab>: one cold launch on the given page, then a
# screenshot. Launch arguments land in the app's UserDefaults argument
# domain: no Tip of the Day sheet over the screen, and the page to open
# (RootView.initialTab). The iPad build is landscape-only (see the build
# step) while the simulator's framebuffer stays portrait, so iPad images are
# turned upright afterwards.
capture() {
    local udid="$1" label="$2" tab="$3"
    local shot="$OUT_DIR/$label-$tab.png"
    xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    xcrun simctl launch "$udid" "$BUNDLE_ID" -tips.enabled NO -orcapad.initialTab "$tab"
    sleep "$SETTLE"
    xcrun simctl io "$udid" screenshot "$shot"
    if [ "$label" = ipad ]; then
        sips -r "$IPAD_ROTATION" "$shot" >/dev/null
    fi
    if xcrun simctl spawn "$udid" launchctl list | grep -q "$BUNDLE_ID"; then
        echo "$label/$tab: app still running after ${SETTLE}s"
    else
        echo "::warning::$label/$tab: the app is not running ${SETTLE}s after launch (crash?)"
    fi
}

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

# (fd 3: simctl must not swallow the device list from stdin)
while IFS=$'\t' read -r label devtype runtime devname runtimename <&3; do
    step "$label: $devname on $runtimename"
    UDID="$(xcrun simctl create "orcapad-$label" "$devtype" "$runtime")"
    xcrun simctl boot "$UDID"
    xcrun simctl bootstatus "$UDID" -b >/dev/null
    xcrun simctl install "$UDID" "$APP"
    for tab in $TABS; do
        capture "$UDID" "$label" "$tab"
    done
    xcrun simctl spawn "$UDID" log show --last 5m --style compact \
        --predicate 'process == "OrcaPad"' > "$OUT_DIR/$label-app.log" 2>&1 || true
    xcrun simctl shutdown "$UDID" || true
    xcrun simctl delete "$UDID" || true
done 3< "$WORK/devices.txt"
ls -l "$OUT_DIR"
