#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
# Builds and runs the plugin host tests on Linux with the system's shared
# libpython (3.12 or later). Optional argument: flashforge_device_tab.py from
# https://github.com/UshMask/flashforge-device-tab (not part of this repo).
set -euo pipefail
cd "$(dirname "$0")"
PYTHON="${PYTHON:-python3}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
read -r LIBRARY HOME_DIR < <("$PYTHON" -c 'import sys, sysconfig, glob
c = sysconfig.get_config_var
print(glob.glob(c("LIBDIR") + "/**/" + c("INSTSONAME"), recursive=True)[0], sys.base_prefix)')
gcc -std=c11 -D_GNU_SOURCE -O1 -g -Wall -Wextra -I../../../Sources/OrcaPython/include \
    -c ../../../Sources/OrcaPython/orca_python.c -o "$OUT/python.o"
g++ -std=c++17 -O1 -g -I../../../Sources/OrcaPython/include -I../../../upstream/orcaslicer/deps_src \
    harness.cpp "$OUT/python.o" -ldl -lpthread -o "$OUT/harness"
"$PYTHON" run.py "$OUT/harness" "$LIBRARY" "$HOME_DIR" "$@"
