# Changelog

Regaliant's own changes up to 0.2.3, which this port starts from, are in [docs/regaliant/CHANGELOG.md](docs/regaliant/CHANGELOG.md).

## 0.1.15

- The game no longer stops for good at the load of a level. In 0.1.14 two parts of the port could, rarely, wait for each other there:
  the picture stood still and the game had to be closed. Saves were not harmed. Earlier versions do not have this fault.

## 0.1.14

- 3 to 6 GB less memory. Standing at the start of a level with the settings a 24 GB Mac gets, measured on an M3 Max: 1-1 takes 15.2 GB
  instead of 18.5, 2-1 15.0 instead of 19.2, 4-1 14.9 instead of 20.7. Textures lay in memory twice, as the game's own bytes and as
  Metal's; now they lie there once. Memory the game has freed goes back to macOS.
- Fewer and shorter pauses when memory is tight: 1.1 seconds lost to long frames instead of 2.1 in a test that leaves the game as much
  memory as a 24 GB Mac has, the longest frame about 90 ms instead of 260.
- More shaders are prepared before the game. The game's code and the shaders are built once more after this update: about eight minutes
  on an M3 Max. Your saves stay as they are.
- A file of the shader store that grew with every start, and was read whole each time, is kept small.

## 0.1.13

- The launcher takes both executables of version 01.007.000. Until now it refused one of them, with the message that the copy may be of
  another version, changed or damaged, though it is the right one ([issue 1](https://github.com/satperm/boletarian-apple/issues/1)).
- When an executable is refused, the message shows its SHA-256, and the text can be selected and copied.

## 0.1.12

- The leeches of 5-1 no longer vanish for single frames. The port leaves out leeches that cannot be seen, and in some frames judged them by a
  lamp's view and not by the camera's.
- The far haze of 2-1 no longer flashes. In one frame of five to twenty it lost a layer, because two drawing passes into the same picture
  could overlap.
- The game no longer stops when one of its own scripts fails, as it did in the fight with the Old Monk (3-3). A console writes such an
  error to its log and plays on; the port could not come back from it.
- No more single frames of thick white fog. When the game first draws its smoke at half size, the port could miss that the picture had been
  cleared and laid the smoke over what was left in memory (seen in 3-2, about once in 25 returns to life).
- Textures and reflections show their new content at once when the game moves them in memory. Before, a wall could stand in all the
  colours of the rainbow for up to a third of a second after a jump to another place. For this the game's code is built once more after
  this update: about four minutes on an M3 Max. Your saves stay as they are.
- 4,500 more shader variants, met in long play and in tours of all levels, are prepared before the game. The shaders are prepared once more after this update: one to two
  minutes on an M3 Max.
- The sky a level takes its indirect light from is cleared to the game's own colour instead of black. No difference to be seen so far.

## 0.1.11

- After the update to 0.1.10 the first look at almost every place could stand still for a moment, up to 285 ms. The update had made the
  game forget where its prepared shaders lie, so each one was looked for anew during play. If you updated to 0.1.10 from an older version,
  this one mends it, and later updates check for it themselves.
- The backs of banners, cloth, hair and leaves are lit as backs. The banners at the gate of 1-1 looked nearly white; they are deep blue now.
- Two kinds of long frames are gone: one of about 170 ms, when the game reset one of its screen-sized pictures, and those of the first point.
- One in seven of the game's drawing states is no longer made twice.
- 2,100 more shader variants, met in long play on an M5 Pro, are prepared before the game instead of during it.
- The shaders are prepared once more after this update: about two minutes on an M3 Max.

## 0.1.10

- Memory no longer grows by about 1 GB an hour. When the game replaced a picture, something of ours could go on holding the old one, and
  with it a block of 64 MB, until the game was closed.
- Fewer and shorter pauses on Macs with 24 GB. Memory the graphics chip uses now lies together, so macOS keeps about 4 GB less of it
  locked in place; and what macOS had packed away is unpacked by several processor cores at once when you come back to a place. In
  one long session on an M5 Pro with 24 GB, 8 frames took longer than 80 ms, against 26 in a session as long with a test build of 0.1.9.
- The port reads far less of the game's memory to look for changed textures: about half as much on a Mac with 24 GB.

## 0.1.9

- A crash after many level loads in one session is fixed; every earlier version has it. Each load used up a little of the address space the
  graphics chip can see. After 30 to 70 loads a level's data lay outside it, part of the chip's work was skipped, and the game crashed soon after.
- A rare crash when a level is left is fixed. When the game gave up an object it had not finished making, it closed that object
  through an address that was not there yet.
- Fewer short pauses on Macs with 24 GB. At every menu screen the port searched the whole of the game's memory for menu items, for two to
  four seconds, and pulled memory out of macOS's compressor to do it: about half of all long frames in our recordings of play. With a
  controller it now searches once, at the first menu; with a mouse it reads a third of the memory.
- Fewer long frames when the game gives back the textures of an area just left: its threads no longer wait for the port's own check of
  those textures, up to 150 ms of one frame before.
- A shorter pause when a boss appears on a Mac short of memory. The game looks for its scene's parts by name then, through memory macOS had
  packed away, one page after another: 190 to 350 ms of a standing picture before the Old Monk in 3-3, about 100 ms now. The native
  game is built once more after this update for it: some minutes.
- Less memory in use: textures that have not changed for a long time are checked less and less often, and pictures the game replaced are
  given back. In a test walk on a Mac set up like one with 24 GB the game held 17 GB instead of 19.
- On Macs short of memory macOS no longer packs away and unpacks memory the game has given up: about a sixth fewer long frames in play in
  our tests on a Mac set up like one with 24 GB.
- With the game's limit of 30 FPS its frames now come at even distances; one in sixteen came too early or too late.
- The film behind the main menu no longer shows blocks of the film before it.
- After a crash the game's memory goes back to macOS; up to 12 GB could stay taken until the Mac was restarted. When the game stops itself
  because of an error of its own, the crash report now says so; it used to close without a word.
- 280 more variants of the shaders are prepared ahead. The preparation runs once more after this update and makes only what is missing.
- The benchmark measures 1-3 and 4-2 at places where one can stand: in 1-3 the hero fell to their death, in 4-2 they stood inside the rock.
  Results for these two levels, and the average, can't be compared with those of earlier versions.

## 0.1.8

- Shorter pauses where the game loads the next part of a level, most of all on Macs with 24 GB. The game's threads waited for the
  port in three places: up to 45 ms for memory given back while textures were being checked, up to 21 ms for new memory to be
  zeroed, up to 20 ms for the textures of a new area to be written one after another. In our tests these waits are now under 10 ms
  in nearly every frame.
- The rain in the Depraved Chasm (5-1) no longer hides the level: its drops were drawn solid and are now nearly transparent, as the game
  asks for.
- The preparation also builds 1,700 more variants of the shaders, those three hours of play on an M5 Pro asked for. The shaders are prepared once
  more after this update.
- Memory kept for the graphics chip's commands is given back when it has grown, so it no longer adds up through a long session.

## 0.1.7

- A little faster where the graphics chip is the limit: about 2 to 3 % in 1-1 (54-55 FPS at 1080p on an M3 Max with 30 GPU cores, 53-54
  before), under 1 % in 1-4, no difference elsewhere. Two causes: the graphics chip stood idle for part of a frame while a long list of short
  passes was still being written down, and images once marked as written by shaders lost Metal's compression for good.
- A new player's first session is as smooth as the later ones. The preparation did not know which forms the game asks some of its
  drawing shaders in: about 5,000 were made during the first play, objects were missing for a moment until theirs was ready, and
  the benchmark ran at 57 FPS instead of 58.4 with twice the long frames (82, now 36). They are now prepared too. The launcher asks for it
  after the update: about two and a half minutes, once (a new installation: three minutes more).
- The first preparation is much shorter on Macs without Apple's developer tools. When Apple's compiler ran out of room it dropped some 40 of the
  biggest shaders at once, and those were compiled again one at a time, a quarter of an hour or more; now four at a time, about four minutes.
- Macs with 24 GB: memory set aside for images is packed together sooner, about 75 MB less of it lies empty.

## 0.1.6

- Macs with 24 GB: memory held for the graphics chip no longer grows through a session. Every page of the game's memory that the
  chip had once written stayed reserved for it, 2.5 GB of them after 45 minutes on an M5 Pro; its memory was then full, and
  the frame rate fell from 58 to 10-20 FPS for a minute and a half. Such pages are now given back after ten seconds without use,
  like the others.
- The preparation also builds 11,092 more variants of the compute shaders, those the game is known to ask for. A new player's
  first session made about 1,600 of them during play, at a lower frame rate until each was ready (55 FPS in the benchmark on an M3 Max,
  58 with them made). About two and a half minutes more, once; the launcher asks for it after the update. The list that ships
  with the port holds only hashes and settings, nothing of the game's.
- The launcher shows the game's picture also when the folder chosen is the one around `app0`.

## 0.1.5

- Shaders prepared by 0.1.1 could lack some of the game's effects, on Macs without Apple's developer tools above all: when Apple's
  compiler fell over one program, the ones beside it were left out, and the preparation still counted as done. On an M5 Pro 37 of
  10,691 were missing, and the game stopped for 26 seconds when the Phalanx died, while two of them were compiled. 0.1.2 mended the
  preparation itself but did not ask for it again. The launcher now does, once: what is there is kept and only what is
  missing is compiled (20 seconds when nothing is).

## 0.1.4

- Macs with 24 GB: far fewer long frames while moving through a level. The port read every texture in sight whole twice a second to
  notice changes, up to 5 GB a second, and macOS kept unpacking and packing memory for it. Textures that have stopped changing are
  now looked at in a few points and read whole only now and then. In 1-1's walk with 12 GB of an M3 Max's 36 GB held back, long
  frames after the load went from 34 to 13-19 and their sum from 2.0 s to 0.7-0.9 s. Less work for the CPU on every Mac.

## 0.1.3

- At 60 FPS each frame stands for the same number of the screen's refreshes: 580-596 of 600 at the places that hold 60, where it was
  420-590. Up to 12 ms more from the controller to the screen, about 5 on average.

## 0.1.2

- Macs with 24 GB: the game could close after 40 minutes or so, when macOS had no memory left for the graphics chip. The
  game now holds about 2 GB less for the graphics chip there, and gives more back at once when macOS runs short instead of
  closing. If there is no memory left at all, the launcher says so.
- Steadier frame rate in light places: a frame that comes a little late no longer costs its whole delay. Valley of
  Defilement 5-2 on an M3 Max: 56.1 -> 59.8 FPS.
- 0.1.1 made some places slower: Shrine of Storms 4-1 lost about 10 % of its frame rate on an M3 Max. Put right (52.8 -> 58 FPS
  there), and the Nexus gains more than it did: 55 FPS with 0.1.0, 59 now.
- The launcher in the game's look. Its background and logo come from your own game folder; the app still carries no artwork.
  Folders are shown as `~/…`, without your user name.
- Preparing the shaders: when Apple's compiler falls over a program, the ones beside it are tried again instead of being left out.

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
