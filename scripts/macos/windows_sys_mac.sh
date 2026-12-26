#!/bin/bash
# windows-sys for the macOS port (the macOS notes, F4): on aarch64-apple-darwin the Win32 types
# keep their x86-64 shapes (CONTEXT, XSAVE_FORMAT, the unwind tables...), so the runtime and winshim,
# written against x86-64 Windows, build unchanged for the native arm64 process: winshim fills the
# x86-64 CONTEXT from arm64's registers. On x86-64 the copy is the original. Made once, from the
# registry's own copy, into target/ (not in Git); Cargo.toml's [patch.crates-io] points there. (With no copy in the registry
# yet it is downloaded here: cargo itself cannot fetch it, its patch would point at nothing.)
set -e
cd "$(dirname "$0")/../.."
out=target/windows-sys-mac
ver=0.61.2
[ -f "$out/.done-$ver" ] && exit 0
src=$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/windows-sys-$ver 2>/dev/null | head -1)
if [ -z "$src" ]; then
  t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
  curl -fsSL --retry 3 -o "$t/w.crate" "https://static.crates.io/crates/windows-sys/windows-sys-$ver.crate"
  echo "ae137229bcbd6cdf0f7b80a31df61766145077ddf49416a728b02cb3921ff3fc  $t/w.crate" | shasum -a 256 -c - > /dev/null || { echo "the checksum of windows-sys $ver is wrong" >&2; exit 1; }
  tar -xzf "$t/w.crate" -C "$t"; src=$t/windows-sys-$ver
fi
rm -rf "$out"; mkdir -p target; cp -R "$src" "$out"
MAC='all(target_arch = "aarch64", target_os = "macos")'
NOTMAC='all(target_arch = "aarch64", not(target_os = "macos"))'
find "$out/src" -name '*.rs' -print0 | xargs -0 perl -pi -e "
  s/#\[cfg\(any\(target_arch = \"arm64ec\", target_arch = \"x86_64\"\)\)\]/#[cfg(any(target_arch = \"arm64ec\", target_arch = \"x86_64\", $MAC))]/g;
  s/#\[cfg\(any\(target_arch = \"arm64ec\", target_arch = \"x86\", target_arch = \"x86_64\"\)\)\]/#[cfg(any(target_arch = \"arm64ec\", target_arch = \"x86\", target_arch = \"x86_64\", $MAC))]/g;
  s/#\[cfg\(target_arch = \"aarch64\"\)\]/#[cfg($NOTMAC)]/g;
  s/#\[cfg\(any\(target_arch = \"aarch64\", target_arch = \"x86\"\)\)\]/#[cfg(any($NOTMAC, target_arch = \"x86\"))]/g;
"
touch "$out/.done-$ver"
