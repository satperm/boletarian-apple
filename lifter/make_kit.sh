#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# make_kit.sh <out folder> <LLVM folder> <Zydis folder (amalgamated: Zydis.h, Zydis.c)>
# The folder the app carries as Contents/Resources/native, for build_from_game.sh on the player's Mac. Nothing of the game
# is needed or used here.
set -euo pipefail
[ $# -eq 3 ] || { echo "usage: $0 <out folder> <LLVM folder> <Zydis folder>" >&2; exit 2; }
H=$(cd -- "$(dirname -- "$0")" && pwd); K=$1; L=$2; Z=$3
rm -rf "${K:?}"; mkdir -p "$K/bin" "$K/rt" "$K/llvm/bin"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
CF="-arch arm64 -mmacosx-version-min=15.0 -O2"
clang $CF -w -I"$Z" -c "$Z/Zydis.c" -o "$t/Zydis.o"
clang $CF -w -I"$Z" "$H/src/liftall.c" "$t/Zydis.o" -o "$K/bin/liftall"
clang $CF -w -I"$Z" "$H/src/switches.c" "$t/Zydis.o" -o "$K/bin/switches"
clang $CF -Wall "$H/src/kit.c" -o "$K/bin/kit"
# The runtime's side is compiled here, where the SDK is. It needs of lifted.h only what every lift has: that of two rets.
printf '\303%.0s' $(seq 64) > "$t/image.bin"; printf '0 1\n10 1\n' > "$t/funcs.txt"; echo '0 40 none' > "$t/code.txt"; mkdir "$t/lift"
LIFT_CODE="$t/code.txt" LIFT_HARD="$t/funcs.txt" "$K/bin/liftall" "$t/image.bin" "$t/funcs.txt" "$t/lift" > /dev/null 2>&1
clang $CF -fPIC -c -w -DRT_ALL_ON -I"$t/lift" "$H/rt/rt_arm64.c" -o "$K/rt/rt_arm64_glue.o"
clang $CF -fPIC -c -w -DRT_ALL_ON -I"$t/lift" "$H/rt/native_libc.c" -o "$K/rt/native_libc.o"
clang $CF -c "$H/rt/rt_arm64.S" -o "$K/rt/rt_arm64_asm.o"
cp -R "$H/tables" "$H/sysinc" "$K/"; install -m 755 "$H/build_from_game.sh" "$K/"
cp -L "$L/bin/clang" "$K/llvm/bin/clang"; cp -L "$L/bin/lld" "$K/llvm/bin/ld64.lld"
strip -x "$K/llvm/bin/clang" "$K/llvm/bin/ld64.lld" 2>/dev/null || true
v=$(ls "$L/lib/clang" | head -1); mkdir -p "$K/llvm/lib/clang/$v"; cp -R "$L/lib/clang/$v/include" "$K/llvm/lib/clang/$v/"
for f in "$K"/bin/* "$K"/llvm/bin/*; do codesign --force --sign - "$f" 2>/dev/null; done
# What the library is made from: when it changes the launcher makes the player's library anew. (titlefix.rs: the hooks built in;
# lifted.rs: the interface between the library and the runtime.)
( cd "$H/.."; "$K/llvm/bin/clang" --version | head -1
  cat lifter/build_from_game.sh lifter/src/* lifter/tables/* lifter/rt/* lifter/sysinc/* crates/runtime/src/titlefix.rs crates/runtime/src/lifted.rs ) |
  shasum -a 256 | cut -c1-16 > "$K/version.txt"
du -sh "$K" | awk '{ print "kit", $1 }'; cat "$K/version.txt"
