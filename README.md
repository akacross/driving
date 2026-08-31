# driving

A manual sequential transmission and an NFS-style speedometer for GTA San
Andreas / SA-MP. A MoonLoader script.

Extracted from [autobind](https://gitlab.com/akacross/autobind); it runs
standalone and requires nothing from it.

Gearbox and speedometer are one mod, not two: the gauge reads the gearbox's
drivetrain telemetry for its gear block and rev needle. They are the same
feature seen twice.

![The driving settings window](media/menu.png)

## Install

Drop the archive's contents into your `moonloader` folder, keeping the tree:

```
moonloader/
  driving.lua
  lib/driving/...     this mod
  lib/akacross/...    shared runtime
  lib/...             mimgui, vkeys, game.keys
  resource/fonts/...
```

No downloaded assets - everything it needs is in the archive. Needs MoonLoader
026, or 027+ with an external `memory.lua`.

## Commands

| Command | Does |
|---|---|
| `/driving` | Opens the settings window |
| `/manual` | Toggles the manual transmission |
| `/speedo` | Toggles the speedometer |

## Keybinds

Rebindable in the settings window. Click the chord button, then press the keys -
modifiers accumulate, the first non-modifier ends the chord, ESC cancels.

| Bind | Default | Fires |
|---|---|---|
| Shift Up | `Z` | once per press |
| Shift Down | `X` | once per press |
| Clutch | `LCTRL` | **held** - the drive cuts for as long as it is down |
| Toggle Manual | `ALT + G` | once per press |
| Toggle Speedometer | `ALT + H` | once per press |

Binds are ignored while chat, a dialog, the scoreboard, the SAMPFUNCS console or
the pause menu has focus, so typing a message with Z or X in it cannot shift.

## Settings

`/driving` opens the window: **Transmission**, **Speedometer**, **Keybinds** and
**Interface** tabs.

The gauge does not follow the UI scale - it has its own, on top of the automatic
resolution factor, because a readable menu and a readable instrument are rarely
the same size.

## Docs

- [docs/DRIVING.md](docs/DRIVING.md) - commands, keybinds, config files, how the
  gearbox repoints the handling data and why the restore is mandatory
- [docs/SHARED_RUNTIME.md](docs/SHARED_RUNTIME.md) - the `akacross.*` shared layer
- [docs/EXTRACTION.md](docs/EXTRACTION.md) - why this was split out of autobind

## Running alongside autobind

Coexistence is `akacross.claims`, not a flag: this declares
`supersedes = {'autobind'}` and claims `gearbox.control` and `speedo.render`.
That matters more here than elsewhere - the gearbox parks an FFI buffer's
address in the driven vehicle's handling pointer, and two scripts writing that
pointer is a crash, not a glitch.

## Known gaps

- No update check - the version is static, so a new release is a manual install.

## Self-heal

A missing `lib/` file is repaired, not fatal. Before anything is required the
entry checks every file it ships, refetches whatever is absent from this repo,
validates it (non-empty, not a 404 page, parses as Lua) and reloads. Third-party
libraries are excluded - not ours to serve. A repair that fixes nothing does not
loop: the attempt is recorded and the mod reports and stays down instead.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

Copyright (C) 2026 akacross
