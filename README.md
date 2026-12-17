# inso

[Official website](https://inso.minusgn.no) / [Discord](https://discord.com/invite/2WrxyQc)

An osu! clone with Lua and GLSL shader support for beatmaps. Made for YEAST3, a sightreading tournament that first ran on stage at [COE2026](https://cavoe.events).
Integrates with existing osu! maps; check the [docs](https://inso.minusgn.no/docs/) for usage/guides.

Written in [Odin](https://odin-lang.org/).

## Installation guide

Get the latest release [here](https://github.com/isakvik/inso/releases/latest). If you run into issues, ensure you have your latest graphics drivers; they may improve OpenGL support and/or performance.

### Windows

Unzip, add songs to your inso folder's songs/ and run inso.exe.

### Linux

BASS has a dependency on `libasound2`.
OpenGL rendering depends on `libGL` being available; ensure you have supported GPU drivers for your system.

Unzip, add songs to your inso folder's songs/ and run inso.

## Usage

You can open maps/skins with the "open external" button under each dropdown. Ctrl+F5 will refresh the map/skin dropdowns, in case you add things to the folders while the program is open.

The intended workflow for mappers is to create your maps using stable, open your map using "open external", and add an .inso file/scripts/shaders to the map folder. Updates to any relevant file/asset while the map is open will reload the map, and you should see the changes applied at once.

You can also write your own custom mods by adding Lua files to the mods/ folder. They use the same API as map scripts, and several can be enabled at once (on maps without custom scripts of their own). Editing one while it's enabled reloads it. Check the [Custom mod guide](https://inso.minusgn.no/docs/lua-guide/#custom-mods) for more information.

inso command line flags:

| flag | effect |
|---|---|
| `--tournament <path>` | tournament client mode with the map / song folder at the path |
| `--gen-lua-docs` | regenerates the lua docs and exits |
| `--disable-raw-input` | disables raw input (NVIDIA Nsight may crash with it enabled) |

Edit mode keybinds:

| key | action |
|---|---|
| `escape` / `space` | pause / resume playback |
| `left` / `right` | scrub backward / forward one grid step (1/4 beat) |
| `ctrl+left` / `ctrl+right` | jump to previous / next bookmark |
| `ctrl+o` | open a beatmap file |
| `ctrl+c` | copy playhead time in ms |
| `ctrl+shift+c` | copy playhead as osu-style timestamp (`mm:ss:mmm`) |
| `ctrl+v` | jump to the `mm:ss:mmm` timestamp in the clipboard |
| `f5` | play mode from the playhead |
| `shift+f5` | play mode from the first hitobject's preempt window |
| `r` | soft reload the current beatmap |
| `shift+r` | reload beatmap incl. assets |
| `z` | jump to first hitobject (or map start if already there) |
| `home` | reset playback rate to 1x |
| `pageup` / `pagedown` | speed up / slow down playback (x1.5 steps) |
| mouse scroll | scrub along the beat grid (up = backward) |

## inso LAN tournament mode

inso has a tournament mode where the client will load up a map and wait. It opens a listener on port 8727, waiting for a start packet to arrive (or ctrl+enter to be pressed).

The bundled executable inso_lan_broadcast sends a number of inso command packets to an IP, meant for broadcasting start packets to waiting clients. The clients will handle real time synchronization based on the arriving packet payload, and should all start playing at the same time, so you can simply display capture each setup and run a synchronized stream that way. This is how YEAST3 was streamed.

Usage: `inso_lan_broadcast [start|abort] [broadcast ip] [wait ms]`
