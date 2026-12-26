#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# build_launcher.sh [--test]
# The launcher (launcher-mac), "Boletarian Apple.app"'s main program: dist/launcher/boletarian-apple. --test builds and runs
# the tests of its model instead.
# After iss_mac_port's build_launcher.sh.
set -euo pipefail
cd -- "$(dirname -- "$0")/../.."
o=dist/launcher; mkdir -p "$o"
S="-swift-version 5 -target arm64-apple-macos27.0"
if [ "${1:-}" = --test ]; then
  swiftc $S launcher-mac/Model/*.swift launcher-mac/Tests/main.swift -o "$o/tests"; exec "$o/tests"
fi
swiftc $S -O launcher-mac/Model/*.swift launcher-mac/App/*.swift -o "$o/boletarian-apple"
