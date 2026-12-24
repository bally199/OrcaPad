#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Puts CPython into a built OrcaPad.app, for OrcaSlicer's Python plugins
# (Sources/OrcaPython loads it at run time; without it plugins are off).
#
#   install-python.sh <OrcaPad.app> device|simulator
#
# CPython's own iOS support (PEP 730) as packaged by BeeWare, pinned below.
# iOS loads native code only from frameworks, so each extension module
# becomes one, with a .fwork file in its old place that Python's importer
# follows. Nothing is signed here: whatever signs the app signs the
# frameworks with it. Bash 3.2 compatible.
set -euo pipefail

VERSION=3.13
BUILD=b13
SHA256=d1f95f95137a4b91dc0cbe9b99ddfc0a78918dde883c7fbe7147074a5e715274
URL="https://github.com/beeware/Python-Apple-support/releases/download/$VERSION-$BUILD/Python-$VERSION-iOS-support.$BUILD.tar.gz"

APP="$1"
case "$2" in
    device) SLICE=ios-arm64 ;;
    simulator) SLICE=ios-arm64_x86_64-simulator ;;
    *) echo "::error::usage: install-python.sh <app> device|simulator" >&2; exit 1 ;;
esac
[ -d "$APP" ] || { echo "::error::no app at $APP" >&2; exit 1; }

CACHE="${ORCAPAD_PYTHON_CACHE:-$HOME/Library/Caches/orcapad-python}"
SUPPORT="$CACHE/$VERSION-$BUILD"
if [ ! -f "$SUPPORT/.complete" ]; then
    rm -rf "$SUPPORT"
    mkdir -p "$SUPPORT"
    curl -fsSL --retry 3 -o "$SUPPORT/python.tar.gz" "$URL"
    echo "$SHA256  $SUPPORT/python.tar.gz" | shasum -a 256 -c -
    tar -xzf "$SUPPORT/python.tar.gz" -C "$SUPPORT"
    rm "$SUPPORT/python.tar.gz"
    touch "$SUPPORT/.complete"
fi
XCF="$SUPPORT/Python.xcframework"
LIB="$APP/python/lib/python$VERSION"

rm -rf "$APP/python" "$APP/Frameworks/Python.framework" "$APP"/Frameworks/python-*.framework
mkdir -p "$APP/Frameworks" "$LIB"
rsync -a "$XCF/$SLICE/Python.framework" "$APP/Frameworks/"
rm -rf "$APP/Frameworks/Python.framework/Headers"
# Without the parts no plugin can use here: tests, desktop tools, and ctypes
# (which would step around the permission checks).
rsync -a --exclude 'test' --exclude 'tests' --exclude 'idlelib' --exclude 'tkinter' \
    --exclude 'turtle*' --exclude 'ensurepip' --exclude 'venv' --exclude 'pydoc_data' \
    --exclude 'ctypes' --exclude '__pycache__' --exclude 'site-packages' \
    "$XCF/lib/python$VERSION/" "$LIB/"
rsync -a --exclude '_ctypes*' --exclude '_test*' --exclude 'xx*' --exclude '_xx*' \
    "$XCF/$SLICE/lib-arm64/python$VERSION/" "$LIB/"

COUNT=0
for MODULE in "$LIB"/lib-dynload/*.so; do
    NAME="$(basename "$MODULE" | cut -d. -f1)"
    FRAMEWORK="Frameworks/python-$NAME.framework"
    mkdir -p "$APP/$FRAMEWORK"
    mv "$MODULE" "$APP/$FRAMEWORK/python-$NAME"
    cp "$XCF/build/iOS-dylib-Info-template.plist" "$APP/$FRAMEWORK/Info.plist"
    plutil -replace CFBundleExecutable -string "python-$NAME" "$APP/$FRAMEWORK/Info.plist"
    plutil -replace CFBundleIdentifier -string "org.python.ext.$(echo "$NAME" | tr _ -)" "$APP/$FRAMEWORK/Info.plist"
    plutil -replace CFBundlePackageType -string FMWK "$APP/$FRAMEWORK/Info.plist"
    plutil -convert binary1 "$APP/$FRAMEWORK/Info.plist"
    STUB="${MODULE%.so}.fwork"
    echo "$FRAMEWORK/python-$NAME" > "$STUB"
    echo "${STUB#"$APP"/}" > "$APP/$FRAMEWORK/python-$NAME.origin"
    COUNT=$((COUNT + 1))
done
[ "$COUNT" -gt 30 ] || { echo "::error::only $COUNT extension modules installed" >&2; exit 1; }
echo "Python $VERSION ($BUILD): $COUNT modules, $(du -sh "$APP/python" | cut -f1) library"
