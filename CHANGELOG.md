# Changelog

Regaliant's own changes up to 0.2.3, which this port starts from, are in [docs/regaliant/CHANGELOG.md](docs/regaliant/CHANGELOG.md).

## 0.1.0

The first release: Demon's Souls (PS5, 01.007.000) as a native Apple Silicon app.

- The game's code is translated from x86-64 to arm64 on your Mac, from your own game files. No Rosetta.
- A Metal 4 renderer: native 1080p at about 50-58 FPS on an M3 Max, MetalFX upscaling and frame interpolation.
- A launcher in the style of ISS for Mac: game folder, picture, controllers, saves with backups, logs and crash reports.
- A benchmark: the frame rate at the start of every level, what limits this Mac at each, and a report to share.
- Reports for GitHub from the launcher: problems, crashes and benchmarks, filled in and with a zip of the logs.
- Updates from the launcher: it looks for a new release once a day (can be turned off), checks the download and restarts itself.
- DualSense vibration, light bar and adaptive triggers.
