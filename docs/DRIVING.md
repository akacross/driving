# driving

A manual sequential transmission and an NFS-style speedometer for GTA San
Andreas / SA-MP. A MoonLoader script.

Extracted from `autobind`; it runs standalone and needs nothing from it. See
[EXTRACTION.md](EXTRACTION.md) for why the split happened.

Gearbox and speedometer are **one mod, not two**: the gauge reads the gearbox's
drivetrain telemetry for its gear block and rev needle, so a speedometer that
needs the gearbox loaded is not a standalone thing. They are the same feature
seen twice.

## Install

Unpack into your `moonloader` folder, keeping the tree:

```
moonloader/
  driving.lua
  lib/driving/...        this mod
  lib/akacross/...       shared runtime (see SHARED_RUNTIME.md)
  lib/...                mimgui, vkeys, game.keys, ...
  resource/fonts/...
```

No downloaded assets - everything it needs is in the archive.

## Commands

| Command | Does |
|---|---|
| `/driving` | Opens the settings window |
| `/manual` | Toggles the manual transmission |
| `/speedo` | Toggles the speedometer |

## Keybinds

Rebindable in the settings window's Keybinds tab: click the chord button, then
press the keys. Modifiers accumulate and the first non-modifier ends the chord;
ESC cancels.

| Bind | Default | Fires |
|---|---|---|
| Shift Up | `Z` | once per press |
| Shift Down | `X` | once per press |
| Clutch | `LCTRL` | **held** - the drive cuts for as long as it is down |
| Toggle Manual | `ALT + G` | once per press |
| Toggle Speedometer | `ALT + H` | once per press |

The clutch is a hold control, not a toggle: its trigger type is `KeyDown`, which
re-fires every frame the key is down. That property lives on the bind row, so
rebinding the clutch keeps it.

Binds are ignored while chat, a dialog, the scoreboard, the SAMPFUNCS console or
the pause menu has focus - without that, typing a message containing Z or X
would shift gears.

**If your shift keys do nothing**, you are on a `config/driving/keybinds.json`
written by the first build, where every bind saved with an empty key list and
reloaded itself that way forever. Current builds detect exactly that state - all
binds empty - and restore the defaults once, logging
`every keybind was empty (first-build config); restored the defaults`.

## Settings window

`/driving`. Four tabs:

- **Transmission** - enable, bikes, realistic reverse, auto-clutch, shift cut
  length, shift kick, quiet limiter, reverse speed gate, over-rev block and
  tolerance, shift chat messages, and the rev-needle shaping (idle, smoothing,
  free-rev ceiling, upshift point)
- **Speedometer** - enable, km/h vs mph, speed factor, gauge size, redline
  point, gear / rpm scale / shift light toggles, only-while-driving,
  background / border / rounding, and the accent, needle, redline and text
  colours
- **Keybinds** - the five binds above
- **Interface** - UI scale (pending, behind Apply/Revert), speedo scale, and the
  resulting factors

**The gauge does not follow the UI scale.** It has its own scale on top of the
automatic resolution factor, because a readable menu and a readable instrument
are rarely the same size. The Interface tab reports both.

**Escape closes the top menu** instead of opening GTA's pause screen. Press it
again and it closes the next one down; it is not taken while chat, a dialog, the
SAMPFUNCS console or the pause menu is up, and a click-through overlay ignores
it entirely. This lives in `akacross.window` so every mod behaves the same way -
see [API.md](API.md#escape-closes-the-menu).

## Config

`config/driving/`:

| File | Holds |
|---|---|
| `gearbox.json` | Transmission settings and the rev-needle shaping |
| `speedo.json` | Gauge settings, geometry and palette |
| `keybinds.json` | The five binds |
| `windows.json` | Window positions and open/closed state |
| `settings.json` | UI scale |

On first run the mod **copies** `gearbox.json` and `speedo.json` out of
`config/autobind/` if they are there. Copy, not move: a user who removes this mod
should still find their old settings. Keybinds and window positions are not
migrated per key.

## How the gearbox works, and the one dangerous part

The transmission clones the driven vehicle's `tHandlingData` into an FFI buffer,
repoints `m_pHandlingData` at the clone, and holds the selected gear with a
per-tick fence.

**That pointer must be restored.** `onScriptTerminate` calls
`gearboxM.shutdown()` unconditionally, because leaving it in place after unload
is a dangling pointer into freed Lua memory - a crash, not a glitch. Two scripts
writing that pointer is the same class of problem, which is what the ownership
claim below exists for.

## Running alongside autobind

Coexistence is `akacross.claims`, not a flag. This mod declares
`supersedes = {'autobind'}` and claims `gearbox.control` and `speedo.render`;
autobind claims nothing any more, so this resolves to owned whenever driving is
loaded, and unloading it hands ownership back.

The keybind poll is gated on `owns('gearbox.control')`, so the shift keys go
quiet rather than fighting for the handling pointer.

## Module map

| File | Lines | Does |
|---|---:|---|
| `driving.lua` | ~1,017 | Entry: deps, config, windows, keybinds, commands, the main loop, teardown |
| `lib/driving/gearbox.lua` | ~768 | The transmission: handling clone, gear fence, drivetrain telemetry, `shutdown()` |
| `lib/driving/speedo.lua` | ~415 | The gauge: one `ImDrawList` pass - arc, scale, needle, readout, gear block, shift lights |
| `lib/driving/settings.lua` | ~245 | The Transmission / Speedometer tabs |

## Known gaps

- **No update check.** The version is static; there is no `update.json` channel,
  so a new release has to be installed by hand.

## Self-heal

A missing `lib/` file is repaired rather than fatal. Before anything is
`require`d, the entry checks every file it ships against `OWN_FILES`, fetches
whatever is absent or empty from
`https://updates.akacross.com/akacross/driving/-/raw/main/lib/`, validates it (non-empty,
not a 404 page, parses as Lua) and reloads the script.

That covers the common install mistake: dropping in `driving.lua` without
`lib/akacross/`, which leaves every shared module missing.

Third-party libraries (mimgui, vkeys, game.keys) are deliberately **not**
covered: they are not ours to serve from this repo, and a missing one is a
broken install rather than a missing update.

A repair that does not fix anything will not loop. The attempted file list is
written to `config/driving/.selfheal`; if the same files are still missing on
the next pass the mod reports them and stays down, clearing the marker so a
later launch may try again.
