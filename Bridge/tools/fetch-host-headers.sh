#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
#
# Fetches the header-only host libraries the engine compiles against, at the
# exact versions of the reference build (Prebuilt/HOST-HEADERS.txt), into
# Bridge/cache/host-headers/{boost,eigen3,CGAL}. Used where the system
# packages are a different version or absent (macOS runners in CI):
#
#   ORCAPAD_HOST_HEADERS="$PWD/Bridge/cache/host-headers" ./Bridge/build-core.sh
#
# Pins (release archives are checksum-verified; Eigen is pinned by commit):
#   boost 1.90.0   github.com/boostorg/boost release archive
#   CGAL  6.2.1    github.com/CGAL/cgal release archive — the same URL and
#                  checksum as upstream OrcaSlicer 2.5 (deps/CGAL/CGAL.cmake)
#   Eigen 3.4.0    gitlab.com/libeigen/eigen tag 3.4.0
# gmp.h / mpfr.h are not fetched: they come from the host (Homebrew or apt).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEST="${1:-$ROOT/Bridge/cache/host-headers}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

BOOST_URL="https://github.com/boostorg/boost/releases/download/boost-1.90.0/boost-1.90.0-b2-nodocs.tar.xz"
BOOST_SHA256="9e6bee9ab529fb2b0733049692d57d10a72202af085e553539a05b4204211a6f"
CGAL_URL="https://github.com/CGAL/cgal/releases/download/v6.2.1/CGAL-6.2.1.zip"
CGAL_SHA256="eebd737d9b7f0199647ba5c1f9f6c7a3d0651aacef9c2fd4dedc52da6c25edbe"
EIGEN_REPO="https://gitlab.com/libeigen/eigen.git"
EIGEN_TAG="3.4.0"
EIGEN_COMMIT="3147391d946bb4b6c68edd901f2add6ac1f31f8c"

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
fetch_verified() { # fetch_verified <url> <sha256> <out>
    curl -fsSL --retry 3 -o "$3" "$1"
    local got; got="$(sha256_of "$3")"
    [ "$got" = "$2" ] || { echo "FATAL: checksum mismatch for $1 (got $got)" >&2; exit 1; }
}

mkdir -p "$DEST"

if [ ! -f "$DEST/boost/version.hpp" ]; then
    echo "==> fetching boost 1.90.0 headers" >&2
    fetch_verified "$BOOST_URL" "$BOOST_SHA256" "$TMP/boost.tar.xz"
    mkdir "$TMP/boost"
    tar -xJf "$TMP/boost.tar.xz" -C "$TMP/boost" boost-1.90.0/boost
    rm -rf "$DEST/boost"
    mv "$TMP/boost/boost-1.90.0/boost" "$DEST/boost"
fi
grep -q 'define BOOST_LIB_VERSION "1_90"' "$DEST/boost/version.hpp" ||
    { echo "FATAL: $DEST/boost is not boost 1.90" >&2; exit 1; }

# Re-fetched when a cached copy is another version (the pin moved 6.1.1 -> 6.2.1).
if ! grep -q 'define CGAL_VERSION 6.2.1' "$DEST/CGAL/version.h" 2>/dev/null; then
    echo "==> fetching CGAL 6.2.1 headers" >&2
    fetch_verified "$CGAL_URL" "$CGAL_SHA256" "$TMP/cgal.zip"
    mkdir "$TMP/cgal"
    unzip -q "$TMP/cgal.zip" 'CGAL-6.2.1/include/CGAL/*' -d "$TMP/cgal"
    rm -rf "$DEST/CGAL"
    mv "$TMP/cgal/CGAL-6.2.1/include/CGAL" "$DEST/CGAL"
fi
grep -q 'define CGAL_VERSION 6.2.1' "$DEST/CGAL/version.h" ||
    { echo "FATAL: $DEST/CGAL is not CGAL 6.2.1" >&2; exit 1; }

if [ ! -f "$DEST/eigen3/Eigen/Core" ]; then
    echo "==> fetching Eigen 3.4.0 headers" >&2
    git clone -q --depth 1 -b "$EIGEN_TAG" "$EIGEN_REPO" "$TMP/eigen"
    got="$(git -C "$TMP/eigen" rev-parse HEAD)"
    [ "$got" = "$EIGEN_COMMIT" ] || { echo "FATAL: Eigen tag $EIGEN_TAG is $got, expected $EIGEN_COMMIT" >&2; exit 1; }
    rm -rf "$DEST/eigen3"
    mkdir "$DEST/eigen3"
    mv "$TMP/eigen/Eigen" "$TMP/eigen/unsupported" "$DEST/eigen3/"
fi

echo "host headers ready in $DEST" >&2
