#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Unsigned IPA for sideloading (AltStore / SideStore / Sideloadly / TrollStore
# or your own signing), built with Xcode only:
#   XcodeGen project (Distribution/project.yml) -> xcodebuild archive with
#   code signing switched off -> checks -> Payload/OrcaPad.app zipped as .ipa
#
# No certificates, profiles or App Store Connect keys are involved: the tool
# that installs the IPA signs it for the device. The app declares no
# entitlements, so a free personal team is enough.
#
# Runs on a macOS runner (.github/workflows/sideload.yml) or any Mac with
# Xcode. Bash 3.2 compatible (macOS /bin/bash).
#
# Environment:
#   XCODEGEN            path to the xcodegen binary (default: from PATH)
#   BUILD_NUMBER        CFBundleVersion (default 1)
#   MARKETING_VERSION   CFBundleShortVersionString (default: project.yml)
#   ORCAPAD_SOURCE_REF  exact-source identity shown on the About screen
#                       (COMPLIANCE.md W2), e.g. "<branch>+<commit-sha>"
#   BUNDLE_ID           optional bundle identifier override
#   OUT_DIR             where the IPA is written (default: <repo>/build)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/orcapad-sideload"
OUT_DIR="${OUT_DIR:-$ROOT/build}"
PLISTBUDDY=/usr/libexec/PlistBuddy
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || true)}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"

fail() { echo "::error::$*" >&2; exit 1; }
step() { echo "==> $*"; }

[ -n "$XCODEGEN" ] && [ -x "$XCODEGEN" ] || fail "xcodegen not found (set XCODEGEN)"
[[ "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] ||
    fail "BUILD_NUMBER '$BUILD_NUMBER' is not 1-3 period-separated integers"
if [ -n "${MARKETING_VERSION:-}" ]; then
    [[ "$MARKETING_VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] ||
        fail "MARKETING_VERSION '$MARKETING_VERSION' is not X.Y or X.Y.Z"
fi

rm -rf "$WORK"
mkdir -p "$WORK" "$OUT_DIR"

# --- 1. exact-source identity (AGPL traceability, same as the release path) ---
SRC_REF="${ORCAPAD_SOURCE_REF:-}"
if [ -n "$SRC_REF" ]; then
    if ! printf '%s' "$SRC_REF" | grep -Eq '^[A-Za-z0-9._+/: -]+$'; then
        fail "ORCAPAD_SOURCE_REF has unexpected characters: $SRC_REF"
    fi
    step "baking the exact-source identity into App-Info.plist"
    $PLISTBUDDY -c "Set :ORCAPAD_SOURCE_REF $SRC_REF" "$ROOT/App-Info.plist"
fi

# --- 2. Xcode project + unsigned archive ---
step "generating the Xcode project (XcodeGen $("$XCODEGEN" --version))"
# project.yml carries the App Store signing settings; they are emptied here
# and switched off again on the xcodebuild command line.
ORCAPAD_TEAM_ID="" ORCAPAD_PROFILE_UUID="" \
    "$XCODEGEN" generate --spec "$ROOT/Distribution/project.yml" --project "$ROOT/Distribution"

ARCHIVE="$WORK/OrcaPad.xcarchive"
OVERRIDES=("CURRENT_PROJECT_VERSION=$BUILD_NUMBER")
[ -z "${MARKETING_VERSION:-}" ] || OVERRIDES+=("MARKETING_VERSION=$MARKETING_VERSION")
[ -z "${BUNDLE_ID:-}" ] || OVERRIDES+=("PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_ID")
step "archiving build $BUILD_NUMBER ${MARKETING_VERSION:+(version $MARKETING_VERSION) }without code signing"
xcodebuild -project "$ROOT/Distribution/OrcaPad.xcodeproj" -scheme OrcaPadApp \
    -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE" \
    "${OVERRIDES[@]}" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
    archive

# --- 3. checks on the built app ---
APP="$ARCHIVE/Products/Applications/OrcaPad.app"
PLIST="$APP/Info.plist"
[ -d "$APP" ] || fail "archive has no Products/Applications/OrcaPad.app"
step "adding Python for plugins"
"$ROOT/Distribution/install-python.sh" "$APP" device
step "checking the built app"
EXE="$APP/$($PLISTBUDDY -c 'Print :CFBundleExecutable' "$PLIST")"
[ -f "$EXE" ] || fail "no executable in the app bundle"
ARCHS="$(xcrun lipo -archs "$EXE")"
[ "$ARCHS" = arm64 ] || fail "executable architectures are '$ARCHS', expected arm64"
[ "$($PLISTBUDDY -c 'Print :CFBundleVersion' "$PLIST")" = "$BUILD_NUMBER" ] || fail "wrong build number"
FAMILIES="$($PLISTBUDDY -c 'Print :UIDeviceFamily' "$PLIST" | tr -d ' \n')"
case "$FAMILIES" in
    *1*2*) ;;
    *) fail "UIDeviceFamily is '$FAMILIES', expected iPhone (1) and iPad (2)" ;;
esac
[ -f "$APP/Assets.car" ] || fail "no Assets.car in the app"
[ -d "$APP/OrcaPad_OrcaPad.bundle" ] || fail "no SwiftPM resource bundle (system profiles) in the app"
VERSION="$($PLISTBUDDY -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUNDLE="$($PLISTBUDDY -c 'Print :CFBundleIdentifier' "$PLIST")"
MIN_OS="$($PLISTBUDDY -c 'Print :MinimumOSVersion' "$PLIST")"
echo "bundle id:   $BUNDLE"
echo "version:     $VERSION ($BUILD_NUMBER)"
echo "minimum iOS: $MIN_OS"
echo "source ref:  $($PLISTBUDDY -c 'Print :ORCAPAD_SOURCE_REF' "$PLIST" 2>/dev/null || echo '(none)')"
echo "app size:    $(du -sh "$APP" | cut -f1)"

# --- 4. package ---
step "packaging the IPA"
IPA="$OUT_DIR/OrcaPad-$VERSION-$BUILD_NUMBER-unsigned.ipa"
rm -rf "$WORK/Payload" "$IPA"
mkdir "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
( cd "$WORK" && zip -qry "$IPA" Payload )
ls -l "$IPA"
{
    echo "ipa=$IPA"
    echo "version=$VERSION"
    echo "build=$BUILD_NUMBER"
} >> "${GITHUB_OUTPUT:-/dev/null}"
