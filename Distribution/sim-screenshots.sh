#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Runs the UI tests (Distribution/UITests) on an iPad and an iPhone
# simulator: the core loop from choosing a printer to the preview, in the
# orientation the device is used in. The tests leave a screenshot at every
# stop, so UI work can be checked from CI without a device.
#
# Needs an xcframework with an ios-arm64-simulator slice in Prebuilt/
# (Bridge/build-xcframework.sh). Bash 3.2 compatible.
#
# Environment:
#   XCODEGEN   path to the xcodegen binary (default: from PATH)
#   OUT_DIR    where screenshots and logs are written (default: <repo>/build/screens)
#   DERIVED    derived data to reuse between runs (default: a fresh one)
#   ONLY       stop after "build", or test one device: "ipad" or "iphone"
#   TESTS      run these test methods only (space separated)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/orcapad-sim"
OUT_DIR="${OUT_DIR:-$ROOT/build/screens}"
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || true)}"

fail() { echo "::error::$*" >&2; exit 1; }
step() { echo "==> $*"; }

[ -n "$XCODEGEN" ] && [ -x "$XCODEGEN" ] || fail "xcodegen not found (set XCODEGEN)"
[ -d "$ROOT/Prebuilt/OrcaBridgeCore.xcframework/ios-arm64-simulator" ] ||
    fail "Prebuilt/OrcaBridgeCore.xcframework has no simulator slice"
rm -rf "$WORK"
mkdir -p "$WORK" "$OUT_DIR"
DERIVED="${DERIVED:-$WORK/dd}"
# Every dotted name in the sources that is not one of our own identifiers:
# testIconsExist looks each up as an SF Symbol.
grep -rhoE --include='*.swift' '"[a-z][a-z0-9]*([.][a-z0-9]+)+"' "$ROOT/Sources/OrcaPad" | tr -d '"' |
    grep -vE '^(action|api|app|bambu|calibration|cloud|config|debug|menu|page|permission|plugin|plugins|preferences|prepare[.]mode|preset|presets|process|recent|slice|step|tips|tool[.]orcaslicer|ui|units|upload|window|www)[.]|[.]com$' |
    sort -u > "$OUT_DIR/symbols.txt"
cp "$ROOT/Bridge/tools/fixtures/box-and-cylinder.step" "$OUT_DIR/"

step "generating the Xcode project"
ORCAPAD_TEAM_ID="" ORCAPAD_PROFILE_UUID="" \
    "$XCODEGEN" generate --spec "$ROOT/Distribution/project.yml" --project "$ROOT/Distribution"

step "building the app and its UI tests for the simulator"
# Unsigned: a simulator runs it, but its Keychain refuses the app (-34018),
# so nothing here can cover a signed-in Orca Cloud session.
xcodebuild -project "$ROOT/Distribution/OrcaPad.xcodeproj" -scheme OrcaPadApp \
    -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DERIVED" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
    build-for-testing
XCTESTRUN="$(ls -t "$DERIVED"/Build/Products/*.xctestrun 2>/dev/null | head -1)"
[ -n "$XCTESTRUN" ] || fail "no .xctestrun was built"
"$ROOT/Distribution/install-python.sh" "$DERIVED/Build/Products/Debug-iphonesimulator/OrcaPad.app" simulator
[ "${ONLY:-}" != build ] || { step "built; no tests asked for"; exit 0; }
SELECTED=()
for test in ${TESTS:-}; do SELECTED+=("-only-testing:OrcaPadUITests/WorkflowTests/$test"); done
# TIMES: repeat the tests until one fails, to catch what fails now and then.
[ -z "${TIMES:-}" ] || SELECTED+=(-test-iterations "$TIMES" -run-tests-until-failure)

# limited <seconds> <command...>: run a command, killed if it outlives the
# limit (simctl occasionally hangs; macOS has no timeout).
limited() {
    perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$@"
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

PRINTER=""
trap '[ -z "$PRINTER" ] || kill "$PRINTER" 2>/dev/null || true' EXIT

FAILED=""
# (fd 3: simctl must not swallow the device list from stdin)
while IFS=$'\t' read -r label devtype runtime devname runtimename <&3; do
    [ -z "${ONLY:-}" ] || [ "$ONLY" = "$label" ] || continue
    step "$label: $devname on $runtimename"
    UDID="$(xcrun simctl create "orcapad-$label" "$devtype" "$runtime")"
    xcrun simctl boot "$UDID"
    xcrun simctl bootstatus "$UDID" -b >/dev/null
    # The printer of testBambu, a new one: it is busy once it was sent a job.
    /usr/bin/python3 "$ROOT/Bridge/tools/plugin-host/test_bambu.py" serve < /dev/null > "$OUT_DIR/$label-bambu-printer.log" 2>&1 &
    PRINTER=$!
    TEST_RUNNER_SHOTS_DIR="$OUT_DIR" limited 1500 xcodebuild test-without-building \
        -xctestrun "$XCTESTRUN" -destination "id=$UDID" \
        -parallel-testing-enabled NO ${SELECTED[@]+"${SELECTED[@]}"} \
        -resultBundlePath "$WORK/$label.xcresult" < /dev/null \
        > "$OUT_DIR/$label-tests.log" 2>&1 || FAILED="$FAILED $label"
    kill "$PRINTER" 2>/dev/null || true
    wait "$PRINTER" 2>/dev/null || true
    PRINTER=""
    grep -E "^Test Case .*(passed|failed|skipped)|error: -|: error:" "$OUT_DIR/$label-tests.log" || true
    limited 120 xcrun simctl spawn "$UDID" log show --last 20m --style compact \
        --predicate 'process == "OrcaPad" AND subsystem BEGINSWITH "ie.duz"' \
        > "$OUT_DIR/$label-app.log" 2>&1 || true
    for report in "$HOME"/Library/Logs/DiagnosticReports/OrcaPad-*.ips; do
        [ "$report" -nt "$XCTESTRUN" ] && cp "$report" "$OUT_DIR/" || true
    done
    xcrun simctl shutdown "$UDID" || true
    xcrun simctl delete "$UDID" || true
done 3< "$WORK/devices.txt"
ls -l "$OUT_DIR"
[ -z "$FAILED" ] || fail "UI tests failed on:$FAILED"
