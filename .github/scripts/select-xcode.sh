#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Selects the newest released Xcode on a GitHub macOS image.
set -euo pipefail
newest="$(ls -d /Applications/Xcode_*.app 2>/dev/null | grep -Eiv 'beta|rc' | sort -V | tail -1 || true)"
[ -n "$newest" ] || newest="$(ls -d /Applications/Xcode*.app | sort -V | tail -1)"
[ -d "$newest" ] || { echo "::error::no Xcode on this image"; exit 1; }
echo "using $newest"
sudo xcode-select -s "$newest/Contents/Developer"
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
