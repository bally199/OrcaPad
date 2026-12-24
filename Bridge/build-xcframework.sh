#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Builds OrcaBridgeCore.xcframework on macOS with the Xcode toolchain:
# an ios-arm64 (device) and an ios-arm64-simulator slice of the SAME engine
# closure, each compiled by Bridge/build-core.sh against the pinned host
# headers (Bridge/tools/fetch-host-headers.sh) and Homebrew's gmp.h/mpfr.h.
#
#   brew install bash gmp mpfr cmake ninja  # bash >= 4.3 (macOS ships 3.2)
#   ./Bridge/build-xcframework.sh [output-dir]   # default: Prebuilt/
#   ./Bridge/build-xcframework.sh --slices-only  # compile ORCAPAD_SLICES only
#   ./Bridge/build-xcframework.sh --assemble [output-dir]
#
# Environment: ORCAPAD_JOBS (parallel compiles), ORCAPAD_CC_LAUNCHER (ccache),
#              ORCAPAD_SLICES ("device simulator" by default).
set -euo pipefail

if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "FATAL: bash >= 4.3 required (brew install bash); running ${BASH_VERSION}" >&2; exit 1
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SLICES_DIR="${ORCAPAD_SLICES_DIR:-$ROOT/Bridge/build-slices}"
MODE="all"
case "${1:-}" in
    --slices-only) MODE="slices"; shift ;;   # compile ORCAPAD_SLICES, no xcframework
    --assemble)    MODE="assemble"; shift ;; # xcframework from existing slices
esac
OUT_DIR="${1:-$ROOT/Prebuilt}"
read -ra SLICES <<< "${ORCAPAD_SLICES:-device simulator}"

slice_name() {
    case "$1" in
        device)    echo ios-arm64 ;;
        simulator) echo ios-arm64-simulator ;;
        *) echo "FATAL: unknown slice '$1'" >&2; exit 1 ;;
    esac
}

if [ "$MODE" != assemble ]; then
    "$ROOT/Bridge/tools/fetch-host-headers.sh"
    export ORCAPAD_HOST_HEADERS="$ROOT/Bridge/cache/host-headers"
    export ORCAPAD_GMP_H="${ORCAPAD_GMP_H:-$(brew --prefix gmp)/include/gmp.h}"
    export ORCAPAD_MPFR_H="${ORCAPAD_MPFR_H:-$(brew --prefix mpfr)/include/mpfr.h}"
    export ORCAPAD_JOBS="${ORCAPAD_JOBS:-$(sysctl -n hw.ncpu)}"
    for slice in "${SLICES[@]}"; do
        name="$(slice_name "$slice")"
        case "$slice" in
            device)    sdk=iphoneos;        target=arm64-apple-ios17.0 ;;
            simulator) sdk=iphonesimulator; target=arm64-apple-ios17.0-simulator ;;
        esac
        echo "==> building the $name slice" >&2
        ORCAPAD_OCCT_ROOT="$("$ROOT/Bridge/tools/fetch-occt.sh" "$slice")"
        export ORCAPAD_OCCT_ROOT
        SDK="$(xcrun --sdk "$sdk" --show-sdk-path)" \
        CLANG="$(xcrun --sdk "$sdk" --find clang++)" \
        TARGET="$target" \
        ORCAPAD_BUILD_DIR="$ROOT/Bridge/build-$name" \
        ORCAPAD_OUT_DIR="$SLICES_DIR/$name" \
            "$BASH" "$ROOT/Bridge/build-core.sh"
        xcrun lipo -info "$SLICES_DIR/$name/libOrcaBridgeCore.a"
        # No link step runs here, so check the one thing a link would catch:
        # the archive must not need a library iOS does not have.
        if xcrun nm -u "$SLICES_DIR/$name/libOrcaBridgeCore.a" 2>/dev/null | grep -Eq '^_+__?gmp|^_mpfr_'; then
            echo "FATAL: the $name slice references GMP/MPFR symbols" >&2; exit 1
        fi
    done
fi

if [ "$MODE" != slices ]; then
    CREATE_ARGS=()
    for slice in "${SLICES[@]}"; do
        name="$(slice_name "$slice")"
        [ -f "$SLICES_DIR/$name/libOrcaBridgeCore.a" ] ||
            { echo "FATAL: no $name slice in $SLICES_DIR" >&2; exit 1; }
        CREATE_ARGS+=(-library "$SLICES_DIR/$name/libOrcaBridgeCore.a" -headers "$SLICES_DIR/$name/Headers")
    done
    mkdir -p "$OUT_DIR"
    rm -rf "$OUT_DIR/OrcaBridgeCore.xcframework"
    xcodebuild -create-xcframework "${CREATE_ARGS[@]}" -output "$OUT_DIR/OrcaBridgeCore.xcframework"
    find "$OUT_DIR/OrcaBridgeCore.xcframework" -maxdepth 2 | sort
fi
