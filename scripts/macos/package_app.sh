#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# package_app.sh [version]
# dist/Boletarian Apple.app and dist/Boletarian-Apple-<version>.zip. First: fetch_deps.sh, cargo.sh build (--release --target
# aarch64-apple-darwin -p dsport --bin dsport), build_launcher.sh, lifter/make_kit.sh dist/kit deps/llvm deps/zydis.
# Signed ad hoc, not notarised: a downloaded copy is quarantined, see the README. After iss_mac_port's package_app.sh.
#
# Contents/MacOS/boletarian-apple   the launcher
#               /dsport             the game's runtime (macOS's Game Mode sees it as this app)
#         /Resources/native/        what builds the game's code on the player's Mac: our lifter, tables, LLVM's clang and lld
#         /Resources/licenses/
# No icon of its own: the launcher and the game show the one of the player's copy (sce_sys/icon0.png).
set -euo pipefail
cd -- "$(dirname -- "$0")/../.."
version=${1:-$(git describe --tags --always --match 'v*' 2>/dev/null | sed 's/^v//')}; [ -n "$version" ] || version=dev
exe=${EXE:-target/aarch64-apple-darwin/release/dsport}; kit=${KIT:-dist/kit}; launcher=dist/launcher/boletarian-apple
for f in "$exe" "$launcher" "$kit/build_from_game.sh" "$kit/version.txt" "$kit/llvm/bin/clang" "$kit/llvm/bin/ld64.lld"; do
  [ -f "$f" ] || { echo "$f is missing: build it first (see the top of this script)" >&2; exit 1; }
done
app="dist/Boletarian Apple.app"; c="$app/Contents"
rm -rf "$app"; mkdir -p "$c/MacOS" "$c/Resources/licenses"
install -m 755 "$launcher" "$c/MacOS/boletarian-apple"; install -m 755 "$exe" "$c/MacOS/dsport"
strip -x "$c/MacOS/dsport" 2>/dev/null || true
# (The compiler leaves paths of the builder's home folder in panic messages: letters of the same number instead, before the
# signature. Nothing reads them.)
for f in "$c/MacOS/dsport" "$c/MacOS/boletarian-apple"; do
  H="$HOME" LC_ALL=C perl -0777 -pi -e '$h = $ENV{H}; $x = "/Users/" . ("x" x (length($h) - 7)); s/\Q$h\E(?=\/)/$x/g if length($h) > 8' "$f"
done
if LC_ALL=C grep -a -q "$HOME/" "$c/MacOS/dsport" "$c/MacOS/boletarian-apple"; then echo "the builder's home folder is named in the app"; exit 1; fi
cp -R "$kit" "$c/Resources/native"
cp LICENSE "$c/Resources/licenses/LICENSE.txt"; cp THIRD_PARTY.md THIRD_PARTY_NOTICES.txt "$c/Resources/licenses/"
cp launcher-mac/LICENSE-GPL-2.0.txt lifter/licenses/*.txt "$c/Resources/licenses/"
chmod -R u+w "$app"
cat > "$c/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Boletarian Apple</string>
    <key>CFBundleDisplayName</key><string>Boletarian Apple</string>
    <key>CFBundleIdentifier</key><string>io.github.satperm.boletarian-apple</string>
    <key>CFBundleExecutable</key><string>boletarian-apple</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>NSHumanReadableCopyright</key><string>Boletarian Apple contributors. GPL-3.0-or-later.</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
    <key>LSSupportsGameMode</key><true/>
    <key>GCSupportsGameMode</key><true/>
    <key>GCSupportsControllerUserInteraction</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
P
plutil -lint -s "$c/Info.plist"
# Nothing may link outside the bundle and the system.
for f in "$c"/MacOS/* "$c"/Resources/native/bin/* "$c"/Resources/native/llvm/bin/*; do
  if otool -L "$f" | awk 'NR > 1 { print $1 }' | grep -vE '^(/System/|/usr/lib/)'; then echo "$f links a library outside the bundle and the system" >&2; exit 1; fi
done
# Nothing of the game may ship.
if find "$app" \( -name 'eboot*' -o -name '*.prx' -o -name '*.sprx' -o -name 'icon0*' -o -name 'liblifted*' -o -name 'SAVEDATA*' -o -name '*.metallib' \
     -o -name '*.mtl4archive' -o -name 'image.bin' -o -name 'shard_*' \) | grep .; then echo "game data in the bundle" >&2; exit 1; fi
# Inner code first, then the app.
for f in "$c"/Resources/native/bin/* "$c"/Resources/native/llvm/bin/* "$c/MacOS/dsport"; do codesign --force --sign - "$f" 2>/dev/null; done
codesign --force --sign - "$app"; codesign --verify --deep --strict "$app"
zip="dist/Boletarian-Apple-$version.zip"; rm -f "$zip"
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "$zip"
du -sh "$app" "$zip"; shasum -a 256 "$zip"
