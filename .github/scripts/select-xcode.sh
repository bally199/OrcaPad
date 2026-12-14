#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Selects the newest released Xcode on the build machine: a GitHub macOS
# image (several /Applications/Xcode_<version>.app) or a self-hosted Mac
# (one /Applications/Xcode.app). The choice is exported as DEVELOPER_DIR for
# the rest of the job, so nothing on the machine is changed and no password
# is asked for (a self-hosted runner has no passwordless sudo).
set -euo pipefail
newest="$(ls -d /Applications/Xcode_*.app 2>/dev/null | grep -Eiv 'beta|rc' | sort -V | tail -1 || true)"
[ -n "$newest" ] || newest="$(ls -d /Applications/Xcode*.app | sort -V | tail -1)"
[ -d "$newest" ] || { echo "::error::no Xcode in /Applications on this machine"; exit 1; }
echo "using $newest"
export DEVELOPER_DIR="$newest/Contents/Developer"
if [ -n "${GITHUB_ENV:-}" ]; then echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"; fi
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
