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
#   LANDSCAPE_TABS  pages also captured in landscape on the iPad
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/orcapad-sim"
OUT_DIR="${OUT_DIR:-$ROOT/build/screens}"
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || true)}"
SETTLE="${SETTLE:-18}"
TABS="${TABS:-home prepare preview device}"
LANDSCAPE_TABS="${LANDSCAPE_TABS:-prepare home preview}"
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
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
    build
APP="$WORK/dd/Build/Products/Debug-iphonesimulator/OrcaPad.app"
[ -d "$APP" ] || fail "no simulator app at $APP"

# limited <seconds> <command...>: run a command, killed if it outlives the
# limit (simctl occasionally hangs on a hosted runner; macOS has no timeout).
limited() {
    perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$@"
}

# capture <udid> <label> <tab> <portrait|landscape>: one cold launch on the
# given page, then a screenshot. Launch arguments land in the app's
# UserDefaults argument domain: no Tip of the Day sheet over the screen, the
# page to open (RootView.initialTab) and, for landscape, the app's own
# landscape preview (OrcaPadApp.LandscapePreview: the layout turned a quarter
# on the portrait screen, so the image is turned back afterwards).
capture() {
    local udid="$1" label="$2" tab="$3" orientation="$4" shot
    local args=(-tips.enabled NO -orcapad.initialTab "$tab")
    shot="$OUT_DIR/$label-$tab.png"
    if [ "$orientation" = landscape ]; then
        args+=(-orcapad.previewLandscape YES)
        shot="$OUT_DIR/$label-$tab-landscape.png"
    fi
    limited 30 xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    if ! limited 60 xcrun simctl launch "$udid" "$BUNDLE_ID" "${args[@]}"; then
        echo "::warning::$label/$tab ($orientation): launch failed or timed out"
        return 0
    fi
    sleep "$SETTLE"
    if ! limited 60 xcrun simctl io "$udid" screenshot "$shot"; then
        echo "::warning::$label/$tab ($orientation): screenshot failed or timed out"
        return 0
    fi
    if [ "$orientation" = landscape ]; then
        sips -r 90 "$shot" >/dev/null
    fi
    # (Listed into a variable first: grep -q closing a pipe early would fail
    # the pipeline under pipefail and report a running app as crashed.)
    local services
    services="$(limited 30 xcrun simctl spawn "$udid" launchctl list 2>/dev/null || true)"
    if grep -q "$BUNDLE_ID" <<< "$services"; then
        echo "$label/$tab ($orientation): app still running after ${SETTLE}s"
    else
        echo "::warning::$label/$tab ($orientation): the app is not running ${SETTLE}s after launch (crash?)"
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
        capture "$UDID" "$label" "$tab" portrait
    done
    if [ "$label" = ipad ]; then
        # The desktop-style layout is a landscape layout first.
        for tab in $LANDSCAPE_TABS; do
            capture "$UDID" "$label" "$tab" landscape
        done
    fi
    limited 120 xcrun simctl spawn "$UDID" log show --last 5m --style compact \
        --predicate 'process == "OrcaPad"' > "$OUT_DIR/$label-app.log" 2>&1 || true
    xcrun simctl shutdown "$UDID" || true
    xcrun simctl delete "$UDID" || true
done 3< "$WORK/devices.txt"
ls -l "$OUT_DIR"
