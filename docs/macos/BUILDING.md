# Building the Mac app from source

[Back to the main page](../../README.md)

You need a Mac with Apple silicon and macOS 27 or later, Xcode 27 or later (its command line tools are enough), and Rust with rustup. The game is not part of the build.

```bash
rustup toolchain install stable-aarch64-apple-darwin --profile minimal
scripts/macos/fetch_deps.sh          # Zydis, and clang and lld of the official LLVM release (into deps/, checksums checked)
scripts/macos/cargo.sh build --release --target aarch64-apple-darwin -p dsport --bin dsport
scripts/macos/build_launcher.sh
lifter/make_kit.sh dist/kit deps/llvm deps/zydis
scripts/macos/package_app.sh 0.1.0   # dist/Boletarian Apple.app and its zip
```

The release workflow (`.github/workflows/macos-release.yml`) does the same for every `v*` tag.

## Tests

```bash
scripts/macos/build_launcher.sh --test
scripts/macos/cargo.sh test --target aarch64-apple-darwin -p dsconfig -p dsport
```

## The parts

| Folder | What it is |
| --- | --- |
| `crates/runtime` | `dsport`, the game's runtime: system libraries, sound, input, files, and the renderer over Vulkan's interface |
| `crates/rdna` | the translator of the game's shaders. A change of it makes every player prepare the shaders again |
| `crates/vkmtl` | the Metal 4 back end under that interface ([how it works](METAL.md)) |
| `crates/macwin` | the window, controllers and vibration |
| `lifter` | what makes arm64 code of the game's x86-64 code. The app carries it as `Contents/Resources/native` |
| `launcher-mac` | the launcher, in Swift |

## From the game's code to the native library

`lifter/build_from_game.sh <game folder> <work folder>` runs on the player's Mac at the first start:

1. `dsport` loads the game's executable and libraries as it does for play and writes the image down, with the list of functions and hooks.
2. `kit` and `switches` complete the list of functions and find the jump tables.
3. `liftall` writes the whole program as C, twice: once with x86's memory order kept on every access, once without. `tables/compile_rules.txt` says which file is taken from which.
4. clang compiles the files, `ld64.lld` links `liblifted.dylib`.

It takes about 5 minutes on an M3 Max and 5 GB of the disk on the way. `KEEP=1` leaves the C and the objects in the work folder.

`dsport` can be started without the launcher:

```bash
DS_GAME=/path/to/app0 DS_LIFTED=/path/to/liblifted.dylib DSPORT_HOME=/path/to/a/folder dsport
```
