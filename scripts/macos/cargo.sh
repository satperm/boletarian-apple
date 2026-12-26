#!/bin/bash
# cargo for the macOS port (the macOS notes): rustup's toolchain (Homebrew's rust has no
# x86_64-apple-darwin std), the x86-64 target for the Rosetta build unless --target is given, and
# macOS 27 as the deployment target (Metal 4 as this port uses it).
set -e
export PATH="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=27.0
cd "$(dirname "$0")/../.."
scripts/macos/windows_sys_mac.sh
case " $* " in
  *" --target "*) exec cargo "$@" ;;
esac
sub="$1"; shift || true
case "$sub" in
  build|check|run|test|clippy|rustc) exec cargo "$sub" --target x86_64-apple-darwin "$@" ;;
  *) exec cargo "$sub" "$@" ;;
esac
