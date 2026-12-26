#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# fetch_deps.sh: what the app's kit for the native code is made with, into deps/: Zydis (one source file and its header) and
# clang and ld64.lld of the official LLVM release. Both by a fixed version and checksum; what is there already stays.
set -euo pipefail
cd -- "$(dirname -- "$0")/../.."
mkdir -p deps; t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
get() { curl -fsSL --retry 3 -o "$2" "$1"; echo "$3  $2" | shasum -a 256 -c - > /dev/null || { echo "the checksum of $1 is wrong" >&2; exit 1; }; }
if [ ! -f deps/zydis/Zydis.c ]; then
  get https://github.com/zyantific/zydis/releases/download/v4.1.0/zydis-amalgamated.tar.gz "$t/zydis.tar.gz" \
      aa9b82be3a37a2998bd8e16cf583bbf2b6c3d80e97dc20504169dc32ca1ced59
  mkdir "$t/z"; tar -xzf "$t/zydis.tar.gz" -C "$t/z"
  mkdir -p deps/zydis; cp "$(find "$t/z" -name Zydis.c)" "$(find "$t/z" -name Zydis.h)" deps/zydis/
fi
if [ ! -x deps/llvm/bin/lld ]; then
  n=LLVM-23.1.5-macOS-ARM64
  get "https://github.com/llvm/llvm-project/releases/download/llvmorg-23.1.5/$n.tar.xz" "$t/llvm.tar.xz" \
      aba592b4a15e8f90c634c5367b51ec8418b8bcd2829865db331a17dc9418dcff
  mkdir -p deps/llvm
  tar -xJf "$t/llvm.tar.xz" -C deps/llvm --strip-components 1 "$n/bin/clang" "$n/bin/clang-23" "$n/bin/lld" "$n/lib/clang"
fi
deps/llvm/bin/clang --version | head -1
