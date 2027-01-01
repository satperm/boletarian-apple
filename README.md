<h1 align="center">Boletarian Apple</h1>

<p align="center"><b>Demon's Souls (PS5), running natively on Apple Silicon.</b><br>
The game's own code, recompiled to arm64 on your Mac and drawn with Metal 4.</p>

<p align="center">
<a href="https://github.com/satperm/boletarian-apple/actions/workflows/macos-release.yml"><img alt="Mac app build" src="https://github.com/satperm/boletarian-apple/actions/workflows/macos-release.yml/badge.svg"></a>
<a href="https://github.com/satperm/boletarian-apple/actions/workflows/check.yml"><img alt="Tests" src="https://github.com/satperm/boletarian-apple/actions/workflows/check.yml/badge.svg?branch=main"></a>
<a href="https://github.com/satperm/boletarian-apple/releases"><img alt="Release" src="https://img.shields.io/github/v/release/satperm/boletarian-apple?include_prereleases&color=2ea44f"></a>
<a href="https://github.com/satperm/boletarian-apple/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/satperm/boletarian-apple/total?color=2ea44f"></a>
<a href="https://github.com/satperm/boletarian-apple/stargazers"><img alt="Stars" src="https://img.shields.io/github/stars/satperm/boletarian-apple?style=flat&color=2ea44f"></a>
<br>
<a href="#performance"><img alt="57.8 FPS on an M3 Max at native 1080p" src="https://img.shields.io/badge/M3%20Max%20native%201080p-57.8%20FPS-2ea44f"></a>
<a href="#performance"><img alt="59.1 FPS on an M5 Pro at native 1080p" src="https://img.shields.io/badge/M5%20Pro%20native%201080p-59.1%20FPS-2ea44f"></a>
<img alt="macOS 27 or later" src="https://img.shields.io/badge/macOS-27%2B-000000?logo=apple">
<img alt="Apple Silicon, arm64" src="https://img.shields.io/badge/Apple%20Silicon-native%20arm64-000000?logo=apple">
<img alt="Metal 4" src="https://img.shields.io/badge/Metal-4-8a8a8a">
<img alt="Rust" src="https://img.shields.io/badge/Rust-runtime-b7410e?logo=rust">
<img alt="Swift" src="https://img.shields.io/badge/SwiftUI-launcher-f05138?logo=swift&logoColor=white">
<a href="LICENSE"><img alt="GPL-3.0-or-later" src="https://img.shields.io/badge/licence-GPL--3.0--or--later-blue"></a>
</p>

<p align="center"><a href="https://github.com/satperm/boletarian-apple/releases"><b>Download</b></a> · <a href="#install-and-play">Install</a> · <a href="#performance">Performance</a> · <a href="#roadmap">Roadmap</a> · <a href="#thanks">Thanks</a></p>

<p align="center"><img src="docs/images/gates-of-boletaria.jpg" alt="The gates of Boletaria, native 1080p on an M3 Max" width="840"></p>

> **You need your own copy of the game.** This project contains no game files, no game code and no keys, and it
> decrypts nothing. Everything made from the game is made on your Mac, from your files, and stays there.

Boletarian Apple is an unofficial macOS port of the PS5 version of Demon's Souls. It is a fork of
[Regaliant](https://github.com/SulphurS16/Regaliant), the native Windows port, with two new halves:

- **The processor's half.** The PS5's x86-64 code is translated to C and compiled for arm64 on your Mac, once, from your
  own game files. The game then runs as a native Apple Silicon process: no Rosetta, no CPU emulation.
- **The graphics half.** The renderer's Vulkan calls go straight to Metal 4 through a layer written for this game. There
  is no MoltenVK, and the game's shaders are compiled ahead from its files.

**Status: 0.1.14, an early release.** Every level loads and runs without errors in automated tours, and the game is being
played from the start on two Macs (M3 Max with 36 GB, M5 Pro with 24 GB). The story has been played through to its end on the M5 Pro.

<table>
<tr><td width="50%"><img src="docs/images/ritual-path.jpg" alt="The Ritual Path"><br><sub>The Ritual Path</sub></td><td width="50%"><img src="docs/images/dragon-god.jpg" alt="The Dragon God"><br><sub>The Dragon God</sub></td></tr>
<tr><td width="50%"><img src="docs/images/outskirts-of-boletaria.jpg" alt="The outskirts of Boletaria"><br><sub>The outskirts of Boletaria</sub></td><td width="50%"><img src="docs/images/castle-courtyard.jpg" alt="Boletaria 1-1, below the walls"><br><sub>Boletaria 1-1, below the walls</sub></td></tr>
<tr><td width="50%"><img src="docs/images/stonefang-tunnel.jpg" alt="Stonefang Tunnel 2-1"><br><sub>Stonefang Tunnel 2-1</sub></td><td width="50%"><img src="docs/images/latria-prison.jpg" alt="The Tower of Latria 3-1"><br><sub>The Tower of Latria 3-1</sub></td></tr>
</table>

<details><summary><b>More screenshots</b></summary>

<table>
<tr><td width="50%"><img src="docs/images/ivory-tower.jpg" alt="The Ivory Tower 3-3"><br><sub>The Ivory Tower 3-3</sub></td><td width="50%"><img src="docs/images/storms-stairway.jpg" alt="Shrine of Storms 4-2"><br><sub>Shrine of Storms 4-2</sub></td></tr>
<tr><td width="50%"><img src="docs/images/islands-edge.jpg" alt="Shrine of Storms 4-1"><br><sub>Shrine of Storms 4-1</sub></td><td width="50%"><img src="docs/images/fallen-chapel.jpg" alt="A ruined chapel before the palace"><br><sub>A ruined chapel before the palace</sub></td></tr>
<tr><td width="50%"><img src="docs/images/shrine-of-storms.jpg" alt="Shrine of Storms"><br><sub>Shrine of Storms</sub></td><td width="50%"><img src="docs/images/tower-of-latria.jpg" alt="Tower of Latria"><br><sub>Tower of Latria</sub></td></tr>
</table>

</details>

<p align="center"><sub>Straight from the game: native 1080p on an M3 Max, no upscaler.</sub></p>

## What works

- Native 1920x1080 at 57.8 FPS on average over all levels on an M3 Max, without an upscaler ([numbers](#performance)).
- MetalFX upscaling, and frame interpolation with MetalFX (about 47 frames drawn, 94 shown).
- DualSense, DualShock 4 and Xbox controllers with their own button prompts. On a DualSense also vibration, the light bar
  and the adaptive triggers (the game itself uses them for bows).
- Full screen with macOS Game Mode, the Metal performance HUD, saves with automatic backups.
- A benchmark with a report of what limits your Mac.
- Updates from the launcher: a new release is offered in its window, checked and installed with one click.
- Shaders prepared ahead, so new places don't stop the game to compile.

## Requirements

| | |
|---|---|
| Mac | Apple Silicon with **24 GB of memory or more**. The game uses 15-20 GB: with 24 GB close other big programs first. Tested on an M3 Max (36 GB) and an M5 Pro (24 GB) |
| macOS | **27 or later.** The port is made for Metal 4 on macOS 27 alone: macOS 26 and older are not supported and the app does not open there |
| Disk | The game folder (about 83 GB) and about 6 GB for prepared shaders and native code |
| Game | Your own copy of Demon's Souls for PS5 (PPSA01341, or the US release PPSA01342) at version **01.007.000**, as a folder with `eboot.bin`, `sce_sys` and the data folders. `eboot.bin` and the two libraries `libc.prx` and `libSceNpCppWebApi.prx` in `sce_module` have to be decrypted already (in place, or in the folder's `decrypted` folder) |

## Install and play

1. Download `Boletarian-Apple-<version>.zip` from [Releases](https://github.com/satperm/boletarian-apple/releases), unzip it
   and move the app to Applications.
2. The app is not notarised, so macOS blocks it after the download. Clear the download flag once, in Terminal:

   ```sh
   xattr -dr com.apple.quarantine "/Applications/Boletarian Apple.app"
   ```
3. Open it. Under **Game folder** click **Choose…** and select your game folder.
4. Click **Play**.

The first start takes a while, once, with its progress shown: the game's code is translated and compiled (about 5 minutes
on an M3 Max), then the shaders are prepared (20-25 minutes). Later starts go straight to the game.

Settings, saves and prepared files are in `~/Library/Application Support/Boletarian Apple`. The launcher's **Saves…** window
backs saves up and restores them. A backup is also made before every start.

**Updates.** Once a day the launcher asks GitHub for a newer release and offers it; **Check for Updates…** in the app menu asks at once.
Nothing is installed without your click, nothing about you or your Mac is sent, and the daily look can be turned off. Saves,
settings and the game folder stay as they are; the native code and the shaders are made again only when a version changes them.

**After a restart of the Mac** wait until macOS has finished indexing (10-20 minutes) before a long session: until then
the sound may stutter.

## Performance

**Benchmark** in the launcher measures your own Mac with your settings: it stands at the start of every level (about 7 minutes, your
saves are not touched) and tells whether the graphics chip, the processor or the frame rate cap is the limit. It becomes
available once the native game has been built. **Share on GitHub…** opens an issue with the report filled in: reports from other
Macs are welcome.

**57.8 FPS on average over every level: native 1080p, no upscaler, no generated frames.** M3 Max (30 GPU cores, 36 GB), High Power
mode, macOS 27.3.1, the launcher's own benchmark of 28 December 2026 with 0.1.9. **An M5 Pro** (20 GPU cores, 24 GB) comes to **59.1**,
the cap being 60, with the last test build before 0.1.9. The averages are lower than those of 0.1.8 (58.5 and 59.8) because the benchmark now
stands in a heavier place in 1-3: before, the hero fell to their death there.

| Level | M3 Max | FPS | 1% low | M5 Pro, FPS | 1% low |
|---|---|---:|---:|---:|---:|
| The Nexus | `████████████████████` | **59.5** | 55 | **58.7** | 52 |
| Boletaria 1-1 | `██████████████████░░` | **54.8** | 52 | **60.0** | 52 |
| Boletaria 1-2 | `████████████████████` | **59.9** | 52 | **59.9** | 51 |
| Boletaria 1-3 | `███████████████░░░░░` | **43.8** | 40 | **49.1** | 45 |
| Boletaria 1-4 | `██████████████████░░` | **54.5** | 52 | **59.9** | 58 |
| Stonefang 2-1 | `████████████████████` | **60.0** | 54 | **60.0** | 54 |
| Stonefang 2-2 | `████████████████████` | **59.9** | 53 | **60.0** | 51 |
| Stonefang 2-3 | `████████████████████` | **59.9** | 53 | **59.9** | 52 |
| Latria 3-1 | `██████████████████░░` | **53.7** | 42 | **58.0** | 44 |
| Latria 3-2 | `████████████████████` | **59.9** | 51 | **59.9** | 51 |
| Latria 3-3 | `████████████████████` | **59.9** | 51 | **59.9** | 52 |
| Shrine of Storms 4-1 | `████████████████████` | **58.7** | 52 | **59.9** | 54 |
| Shrine of Storms 4-2 | `███████████████████░` | **58.2** | 53 | **59.9** | 52 |
| Shrine of Storms 4-3 | `████████████████████` | **59.9** | 51 | **59.9** | 52 |
| Valley of Defilement 5-1 | `████████████████████` | **59.9** | 57 | **60.0** | 56 |
| Valley of Defilement 5-2 | `████████████████████` | **59.9** | 54 | **59.9** | 55 |
| Valley of Defilement 5-3 | `████████████████████` | **59.9** | 54 | **59.9** | 51 |

No frame of the M3 Max's run took longer than 33 ms, and the game used 21.0 GB of memory at most. The hero stands still at each level's start; in play the
first arena before the castle gives about 52 FPS and the heaviest bosses' arenas 47-52. With frame interpolation: about 47 frames drawn, 94 shown. A Mac that is hot
(right after the first start's shader preparation, for one) gives less: with 0.1.0 the same benchmark then came to 50.4 and not 57.5.

<p align="center"><img src="docs/images/launcher.jpg" alt="The launcher: resolution, frame rate and the benchmark" width="720"></p>

The game itself holds to 60. In automated tours of all 20 levels about 100 frames in 20 minutes took longer than 33 ms, most of
them under 50.

## Known issues

- Only two Macs have been tested. Macs with 16 or 18 GB are not supported yet.
- On a Mac with 24 GB macOS compresses part of the game's memory (12 of 21 GB in a benchmark on an M5 Pro). When a lot of it is
  needed at once, a frame takes 40-150 ms: a short pause now and then, mostly where the next part of a level comes in.
- Now and then macOS keeps some of the game's GPU memory after the game has ended (seen in about 1 run of 50, 4-11 GB). Only
  a restart gives it back. The launcher says so when it finds a lot held.
- Changing the menu or subtitle language makes the menu pause for a moment at each step.
- DualSense vibration and triggers are new and have had little play on a real controller.
- The game plays offline for now ([roadmap](#roadmap)).

**Report a Problem** in the launcher asks what you saw and where, picks the session's log and opens an issue filled in; after a crash
the launcher offers its own report. Both make a zip with the logs, your user name taken out: drag it into the issue. Nothing is
sent until you submit it. Benchmark reports are shared the same way. Never attach game files.

## Roadmap

- **More Macs.** Tests on other Apple Silicon models, then less memory use for Macs with 16 and 18 GB.
- **Trophies.** The game already reports them and the port writes them down. Next: a notice in the game and a list in the launcher.
- **Online.** Messages, bloodstains, phantoms and co-op need a server in place of Sony's. How to do that properly is still to be worked out.
- **Full DualSense haptics.** The game's own waveform instead of plain vibration.
- **Ultrawide.** 21:9 and 32:9, and the Mac's own 16:10 screen without bars: a wider view with the HUD kept in its proportions.
- **MetalFX above 1080p.** Output at 1440p and 4K, and 100 % as pure anti-aliasing in place of the game's own. (The slider in steps of 5 %
  is there since 0.1.1.)
- **Dynamic resolution.** The slider's value as a floor: the drawn size follows the GPU's load, so that heavy fights keep the frame rate.
- **A steady 60.** Most light places hold it since 0.1.2. Next, for the heavy ones: shadow maps kept for what does not move, cheaper smoke,
  less waiting between the processor and the graphics chip, native code tuned to the player's own chip.
- **More of Metal 4.** To be measured one by one, kept only when they pay:
  - flexible pipeline states: one general pipeline at once, the specialised one later, for a much shorter shader preparation;
  - pipeline harvesting and ahead-of-time compilation per GPU family, for the same reason;
  - MetalFX's denoising upscaler and ray tracing for reflections and ambient occlusion: a better picture on M3 and newer, as an option;
  - colour attachment mapping and pass suspension: fewer render passes and less memory traffic, which helps the base chips most.

## How it works

```
 your game folder
   │
   ├─ eboot.bin ──► lifter: x86-64 to C ──► clang (in the app) ──► liblifted.dylib, on your Mac
   │                                                                  │
   └─ shaders ────► translator: PS5 GPU code to SPIR-V to Metal ──►  prepared pipelines
                                                                      │
   runtime (Rust): loader, the PS5's system libraries, sound, input ──┤
   native renderer (Rust, from Regaliant) ──► vkmtl: Vulkan to Metal 4 ──► the screen
```

| Folder | What is in it |
|---|---|
| `crates/runtime` | The loader, the PS5's system libraries, sound, input, the native renderer's game side |
| `crates/native`, `crates/rdna` | The renderer's Vulkan side and the shader translator, from Regaliant |
| `crates/msl`, `crates/vkmtl` | SPIR-V to Metal, and Vulkan on Metal 4: residency, barriers, pipelines, MetalFX, frame interpolation |
| `crates/winshim`, `crates/macwin` | The Windows calls the runtime was written against, on macOS; the window, controllers and haptics |
| `lifter` | The static recompiler and the kit that builds the game's code on the player's Mac |
| `launcher-mac` | The launcher (SwiftUI) |

More: [the Metal 4 renderer](docs/macos/METAL.md), [building from source](docs/macos/BUILDING.md), and Regaliant's own
documents for [settings](docs/regaliant/settings.md) and [controls](docs/regaliant/controls.md), which describe the Windows port.

## Thanks

This port stands on other people's work.

**It is built on**

- [Regaliant](https://github.com/SulphurS16/Regaliant) by SulphurS16: the port this is a fork of. The runtime, the native
  renderer and the shader translator are its work.
- [iss_mac_port](https://github.com/satperm/iss_mac_port), our port of inFAMOUS Second Son: the launcher and the static recompiler
  began there.
- [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross), [Zydis](https://github.com/zyantific/zydis),
  [LLVM](https://github.com/llvm/llvm-project), [LibAtrac9](https://github.com/Thealexbarney/LibAtrac9) and
  [minimp3](https://github.com/lieff/minimp3).

**We learned from** (read and measured against; no code taken)

- [WinMac](https://github.com/sahib453/WinMac): the closest teacher for Metal on Apple Silicon. MetalFX and signing, barriers,
  thread priorities, stopping cleanly when a GPU faults.
- [PriSm5](https://github.com/andrewrduncan/PriSm5) and [sharpemu-mac](https://github.com/sharpemu/sharpemu-mac): PS5 games on
  macOS with Metal back ends of their own. Memory use, waiting threads, compute ordering.
- [KytyPS5](https://github.com/KytyPS5/KytyPS5) and its forks [KytyPS5-Demon](https://github.com/JonJon1992/KytyPS5-Demon) and
  [KytyPS5-zm-perf](https://github.com/Z0mbieee547/KytyPS5-zm-perf): what this very game asks of a renderer, measured and written down.
- [Lone-Shade](https://github.com/Future-Chocolate6122/Lone-Shade), [Regaliant-Cryfails](https://github.com/Cryfails/Regaliant) and
  [Monumental](https://github.com/v-maxson/Monumental): forks of Regaliant with careful lists of what paid and what did not.
- [nps5launcher](https://github.com/computerguy526/nps5launcher), [HedgehogWSI](https://github.com/masterhej/HedgehogWSI) and the other
  PS5 projects whose notes were read along the way.

If your project is here and you want it described differently, please open an issue.

## Licence and legal

GPL-3.0-or-later, as Regaliant ([LICENSE](LICENSE), [details](docs/regaliant/license.md)). Files under `launcher-mac` and `lifter` that come from
iss_mac_port are GPL-2.0-or-later. Other components keep their own licences: [THIRD_PARTY.md](THIRD_PARTY.md).

This is an independent, non-commercial project. It is not affiliated with, endorsed or sponsored by Sony Interactive
Entertainment, Bluepoint Games, FromSoftware, Apple or any other rights holder. Demon's Souls is a trademark of Sony
Interactive Entertainment. Please don't share game files, keys, decrypted files or links to them here.
