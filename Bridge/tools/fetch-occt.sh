#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
#
# OpenCASCADE for STEP import: OrcaSlicer's pinned release and patch
# (upstream deps/OCCT), only the toolkits libslic3r links, static.
# Built once per platform and kept outside the checkout; a changed pin,
# patch or script gets a new directory beside the old one.
#
#   fetch-occt.sh device|simulator|host    prints the install prefix
#
# Needs cmake and ninja (macOS: brew install cmake ninja).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PLATFORM="${1:?device, simulator or host}"
TAG=V8_0_1
COMMIT=b8f597c677811d1f9f4d8a97f5ae2825c0353a42
CACHE="${ORCAPAD_OCCT_CACHE:-$HOME/.cache/orcapad-occt}"
PATCH="$ROOT/upstream/orcaslicer/deps/OCCT/0001-BRepMesh-seam-pcurve-selection.patch"
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -c1-12; }
KEY="$(cat "$PATCH" "$0" | sha)"
PREFIX="$CACHE/$PLATFORM-$TAG-$KEY"
if [ -f "$PREFIX/complete" ]; then echo "$PREFIX"; exit 0; fi

{
    grep -q "$TAG" "$ROOT/upstream/orcaslicer/deps/OCCT/OCCT.cmake" ||
        { echo "FATAL: OrcaSlicer no longer pins OCCT $TAG"; exit 1; }
    mkdir -p "$CACHE"
    SOURCE="$CACHE/source-$TAG-$KEY"
    if [ ! -d "$SOURCE" ]; then
        git -c advice.detachedHead=false clone -q --depth 1 -b "$TAG" \
            https://github.com/Open-Cascade-SAS/OCCT "$SOURCE"
        [ "$(git -C "$SOURCE" rev-parse HEAD)" = "$COMMIT" ] ||
            { echo "FATAL: OCCT $TAG is not $COMMIT"; exit 1; }
        git -C "$SOURCE" apply --ignore-space-change --whitespace=fix "$PATCH"
        touch "$SOURCE/patched"
    fi
    [ -f "$SOURCE/patched" ] ||
        { echo "FATAL: $SOURCE is an unfinished download; delete it and run this again"; exit 1; }
    ARGS=()
    case "$PLATFORM" in
        device)    ARGS=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos) ;;
        simulator) ARGS=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphonesimulator) ;;
        host) ;;
        *) echo "FATAL: unknown platform $PLATFORM"; exit 1 ;;
    esac
    if [ "$PLATFORM" != host ]; then
        ARGS+=(-DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0)
    fi
    BUILD="$CACHE/build-$PLATFORM-$KEY"
    cmake -S "$SOURCE" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release -Wno-dev \
        -DCMAKE_CXX_STANDARD=17 -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DBUILD_LIBRARY_TYPE=Static -DINSTALL_DIR_LAYOUT=Unix \
        -DINSTALL_DIR_LIB=lib -DINSTALL_DIR_INCLUDE=include \
        -DUSE_TK=OFF -DUSE_TCL=OFF -DUSE_TBB=OFF -DUSE_FREETYPE=OFF -DUSE_FFMPEG=OFF -DUSE_VTK=OFF \
        -DUSE_OPENGL=OFF -DUSE_GLES2=OFF -DUSE_XLIB=OFF -DUSE_RAPIDJSON=OFF -DUSE_DRACO=OFF \
        -DBUILD_DOC_Overview=OFF -DBUILD_GTEST=OFF \
        -DBUILD_MODULE_ApplicationFramework=OFF -DBUILD_MODULE_DataExchange=OFF \
        -DBUILD_MODULE_Draw=OFF -DBUILD_MODULE_FoundationClasses=OFF \
        -DBUILD_MODULE_ModelingAlgorithms=OFF -DBUILD_MODULE_ModelingData=OFF \
        -DBUILD_MODULE_Visualization=OFF -DBUILD_ADDITIONAL_TOOLKITS="TKDESTEP" \
        ${ARGS[@]+"${ARGS[@]}"}
    nice cmake --build "$BUILD" ${ORCAPAD_JOBS:+--parallel "$ORCAPAD_JOBS"}
    cmake --install "$BUILD" >/dev/null
    [ -f "$PREFIX/include/STEPCAFControl_Reader.hxx" ] && [ -f "$PREFIX/lib/libTKDESTEP.a" ] ||
        { echo "FATAL: the OCCT install is incomplete"; exit 1; }
    cp "$SOURCE/LICENSE_LGPL_21.txt" "$SOURCE/OCCT_LGPL_EXCEPTION.txt" "$PREFIX/"
    touch "$PREFIX/complete"
} >&2
echo "$PREFIX"
