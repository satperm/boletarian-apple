#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# build_from_game.sh <game folder (app0)> <work folder> [jobs]
#
# Builds liblifted.dylib, the game's x86-64 code as arm64 code, on the player's Mac and from the player's own game files.
# The app carries our code alone: the lifter, tables of addresses (tables/), the runtime's side (rt/), a minimal set of C
# headers (sysinc/) and LLVM's clang and ld64.lld. No Xcode, no macOS SDK, no network. After build_from_game.sh of
# iss_mac_port (GPL-2.0-or-later).
#
# Environment: HOST  the game's executable (../../MacOS/dsport), which loads the title and writes its image down
#              KIT   the kit's folder (this script's)       LLVM  the folder with bin/clang and bin/ld64.lld (KIT/llvm)
#              KEEP=1  the lifted C and the objects are kept
# Prints "step <name>" when a step begins, "progress <done>/<all>" (KiB of C) while compiling, and the seconds of each step.
# Result: <work folder>/liblifted.dylib. About 5 GB of the disk are used on the way.
set -euo pipefail
[ $# -ge 2 ] || { echo "usage: $0 <game folder> <work folder> [jobs]" >&2; exit 2; }
KIT=${KIT:-$(cd -- "$(dirname -- "$0")" && pwd)}
LLVM=${LLVM:-$KIT/llvm}
HOST=${HOST:-$KIT/../../MacOS/dsport}
game=$1; mkdir -p "$2"; W=$(cd -- "$2" && pwd)
T=$KIT/tables; CC=$LLVM/bin/clang
# A clang takes up to 2.2 GB for the largest files (about 0.5 for most): one for every 2 GB of memory at most.
if [ $# -ge 3 ]; then J=$3; else
  J=$(sysctl -n hw.ncpu); m=$(( $(sysctl -n hw.memsize) / 2147483648 )); [ "$J" -le "$m" ] || J=$m
fi
# Stopped (the launcher's Stop, Ctrl-C): everything this script has started ends with it, and what is half made goes.
kids() { local p; for p in $(pgrep -P "$1" 2>/dev/null); do kids "$p"; echo "$p"; done; }
stopped() { trap - INT TERM; k=$(kids $$); [ -z "$k" ] || kill $k 2>/dev/null || true; wait 2>/dev/null || true; clean; echo "stopped"; exit 143; }
trap stopped INT TERM
t0=0; what=
step() { [ -z "$what" ] || echo "done $what: $((SECONDS - t0)) s"; what=$1; t0=$SECONDS; [ -z "$what" ] || echo "step $what"; }
fail() { echo "FAILED: $*"; exit 1; }
clean() { rm -rf "$W/image" "$W/plain" "$W/order" "$W/obj" "$W/dump-home"; }
clean; mkdir "$W/image" "$W/plain" "$W/order" "$W/obj" "$W/dump-home"

step "image"
free=$(df -k "$W" | awk 'NR==2{print int($4 / 1048576)}')
[ "$free" -ge 6 ] || fail "only $free GB free on the disk, 6 GB are needed"
DS_GAME="$game" DSPORT_HOME="$W/dump-home" DS_DUMP_IMAGE="$W/image" "$HOST" > "$W/image.log" 2>&1 & wait $! || true
for f in image.bin funcs.txt code.txt hooks.txt; do [ -s "$W/image/$f" ] || { tail -5 "$W/image.log"; fail "the game's image was not written ($f)"; }; done
I=$W/image

step "lift"
"$KIT/bin/kit" merge "$T/functions_extra.txt" "$I/funcs.txt" "$I/funcs_all.txt"
"$KIT/bin/switches" "$I/image.bin" "$I/funcs_all.txt" "$I/code.txt" > "$I/switches.txt"
grep '^ds_hk_' "$T/hooks_leave_out.txt" > "$I/leave.txt"
grep -v -w -f "$I/leave.txt" "$I/hooks.txt" > "$I/hooks_in.txt"
export LIFT_CODE="$I/code.txt" LIFT_HARD="$I/funcs.txt" LIFT_HOOKS="$I/hooks_in.txt" LIFT_SWITCHES="$I/switches.txt" \
       LIFT_NOJT=1 LIFT_SWDEF=1 LIFT_STRONG=1 LIFT_LIST=1
"$KIT/bin/liftall" "$I/image.bin" "$I/funcs_all.txt" "$W/plain" > "$W/lift-plain.log" 2>&1 & a=$!
LIFT_TSO=1 "$KIT/bin/liftall" "$I/image.bin" "$I/funcs_all.txt" "$W/order" > "$W/lift-order.log" 2>&1 & b=$!
wait $a || fail "the lift (plain)"; wait $b || fail "the lift (order)"
grep '^functions' "$W/lift-order.log"
# the hooks of titlefix.rs, and the fixes in both lifts
{ echo '#include "lifted.h"'; echo 'void rt_hook(Ctx *c, unsigned idx);'
  awk '{ n = $2; sub("ds_hk_", "", n); print "void " $2 "(Ctx *c) { rt_hook(c, " n "); }" }' "$I/hooks_in.txt"; } > "$W/order/hooks.c"
for d in plain order; do ( cd "$W/$d"; "$KIT/bin/kit" fix "$T/fixups.txt" shard_*.c ) || fail "the fixes ($d)"; done
# what is compiled: a line each, "<KiB> <lift> <file> <flags>", the largest first
( cd "$W/order"; ls *.c ) | awk -v rules="$T/compile_rules.txt" '
  BEGIN { while ((getline l < rules) > 0) { if (l ~ /^#/ || l == "") continue; split(l, p, " "); r[p[1]] = l } }
  { b = $1; sub(/\.c$/, "", b); if (b in r) { split(r[b], p, " "); print p[2], b, p[3], p[4]; seen[b] = 1 } else print "order", b, "-O2", "-ffp-contract=off" }
  END { for (b in r) if (!(b in seen)) { print "missing", b } }' > "$W/files.txt"
! grep '^missing' "$W/files.txt" || fail "the lifted files are not the ones the rules name"
while read -r d b o c; do echo "$(( $(stat -f %z "$W/$d/$b.c") / 1024 + 1 )) $d $b $o $c"; done < "$W/files.txt" | sort -rn > "$W/list.txt"
rm -rf "$I"

step "compile"
RES=$("$CC" -print-resource-dir)
export SHC_CC="$CC" SHC_SYS="$KIT/sysinc" SHC_RES="$RES/include" SHC_W="$W"
cat > "$W/one.sh" <<'S'
# <KiB> <lift> <file> <O> <contract>
cd "$SHC_W/$2" || exit 1
"$SHC_CC" -arch arm64 -mmacosx-version-min=15.0 -mcpu=apple-m1 -fPIC -c -w -fno-strict-aliasing -fno-stack-protector -nostdinc \
  -DRT_ALL_ON -DRT_FAST_DISPATCH -DLIFT_FASTNAN -DLIFT_FIXED_IB=0x800000000ull $4 $5 \
  -isystem "$SHC_SYS" -isystem "$SHC_RES" -I. "$3.c" -o "$SHC_W/obj/$3.o.tmp" 2> "$SHC_W/obj/$3.err" &&
  mv "$SHC_W/obj/$3.o.tmp" "$SHC_W/obj/$3.o" && echo "$1" >> "$SHC_W/obj/done" || { echo "not compiled: $3"; exit 255; } # (255: xargs stops)
S
: > "$W/obj/done"
all=$(awk '{ s += $1 } END { print s }' "$W/list.txt")
xargs -P "$J" -L 1 /bin/bash "$W/one.sh" < "$W/list.txt" & x=$!
while kill -0 $x 2>/dev/null; do echo "progress $(awk '{ s += $1 } END { print s + 0 }' "$W/obj/done")/$all"; sleep 2; done
wait $x || true
while read -r k d b r; do [ -f "$W/obj/$b.o" ] || { head -3 "$W/obj/$b.err"; fail "$b was not compiled"; }; done < "$W/list.txt"
echo "progress $all/$all"

step "link"
"$LLVM/bin/ld64.lld" -dylib -arch arm64 -platform_version macos 15.0 15.0 -undefined dynamic_lookup \
  -exported_symbol _ds_lifted_init -install_name @rpath/liblifted.dylib -o "$W/liblifted.dylib.tmp" "$W"/obj/*.o "$KIT"/rt/*.o
mv "$W/liblifted.dylib.tmp" "$W/liblifted.dylib"
[ -n "${KEEP:-}" ] || { clean; rm -f "$W/one.sh" "$W/list.txt" "$W/files.txt"; }
step ""
echo "built $(stat -f %z "$W/liblifted.dylib") bytes in $SECONDS s"
