# Changelog

Regaliant's own changes up to 0.2.3, which this port starts from, are in [docs/regaliant/CHANGELOG.md](docs/regaliant/CHANGELOG.md).

## 0.1.1

- A new player's shaders are now prepared whole. 0.1.0 made the programs ahead but not the pipelines that join them, so the
  first minutes in new places stuttered while they were made. After the update the launcher asks to prepare the shaders once
  more, 10 to 15 minutes.
- Compiled shader libraries are kept on Macs without Apple's developer tools too. There each session compiled many of them
  again, with pauses of up to two seconds in play.
- Preparing the shaders a second time, or after a stop, no longer loses what was made before.
- The preparation uses all cores but one, also on Macs with less than 32 GB of memory.
- Less waiting between the processor and the graphics chip: the Nexus on an M3 Max 52.8 -> 55.9 FPS.
- MetalFX: the drawn size on a slider, 50 to 100 % in steps of 5.

## 0.1.0

The first release: Demon's Souls (PS5, 01.007.000) as a native Apple Silicon app.

- The game's code is translated from x86-64 to arm64 on your Mac, from your own game files. No Rosetta.
- A Metal 4 renderer: native 1080p at about 50-58 FPS on an M3 Max, MetalFX upscaling and frame interpolation.
- A launcher in the style of ISS for Mac: game folder, picture, controllers, saves with backups, logs and crash reports.
- A benchmark: the frame rate at the start of every level, what limits this Mac at each, and a report to share.
- Reports for GitHub from the launcher: problems, crashes and benchmarks, filled in and with a zip of the logs.
- Updates from the launcher: it looks for a new release once a day (can be turned off), checks the download and restarts itself.
- DualSense vibration, light bar and adaptive triggers.
