-- SPDX-License-Identifier: GPL-3.0-or-later
script_name("driving")
script_description("Manual sequential transmission and an NFS-style speedometer overlay.")
script_version("0.1.11")
script_authors("akacross")
script_url("https://gitlab.com/akacross/driving")

-- Profiler first (akacross.perf): it has to see every wait() and event handler
-- this script registers. Inert until /perf turns it on for every mod at once.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end

--[[
    driving - manual transmission + speedometer, extracted from autobind.

    The two are one mod rather than two because speedo top-requires gearbox for
    its drivetrain telemetry (gear, rpm, clutch, inVehicle). A speedometer that
    cannot run without the gearbox module loaded is not a standalone mod.

    Coexistence with autobind is handled by akacross.claims, not by a flag:
    this script declares `supersedes = {'autobind'}`, so while both are loaded
    autobind's own gearbox/speedo go quiet, and unloading this one hands them
    straight back. Nothing is deleted from autobind to make that work, which is
    what makes the side-by-side verification safe.

    See docs/EXTRACTION.md.
]]

local thisScriptRef = thisScript()
local scriptName    = thisScriptRef.name
local scriptVersion = thisScriptRef.version
local shortName     = "drv"
local MOD_ID        = 'driving'
local REPO_URL      = 'https://gitlab.com/akacross/driving'
local RELEASE_REF   = 'v' .. scriptVersion

-- Exit gate. Set true in onScriptTerminate so the OnFrame draw callback stops
-- before the D3D teardown. docs/CRASH_ANALYSIS.md step 0 (the #7/#8/#9 family):
-- the fault fires on a plain /q quit, drawing into a device that is being
-- released, so a renderer that keeps running through teardown is the exposure.
-- carbCrosshair.lua:824 is the reference implementation.
local terminating = false

-- ---------------------------------------------------------------------------
-- Dependencies
-- ---------------------------------------------------------------------------
local DEPENDENCIES = {
    {name = 'moonloader',        var = 'moonloader'},
    {name = 'ffi',               var = 'ffi'},
    {name = 'memory',            var = 'memory'},
    {name = 'bit',               var = 'bit'},
    {name = 'akacross.mimgui',            var = 'imgui'},
    {name = 'game.keys',         var = 'gkeys'},
    {name = 'akacross.pad',       var = 'pad'},
    {name = 'akacross.colors',   var = 'colors'},     -- clr_* globals (this one IS a load side effect)
    {name = 'akacross.functions',var = 'extra_funcs'},-- keycheck etc, via install_globals below
    {name = 'akacross.scale',    var = 'scaleM'},
    {name = 'akacross.config',   var = 'configM'},
    {name = 'akacross.window',   var = 'windowM'},
    {name = 'akacross.app',      var = 'appM'},
    {name = 'akacross.updater',       var = 'updaterM'},   -- the release flow (UI-free)
    {name = 'akacross.update_ui',     var = 'updateUiM'},   -- its banner, section and window
    {name = 'akacross.style',    var = 'styleM'},
    {name = 'akacross.ui',       var = 'uiM'},
    {name = 'akacross.imgui_funcs', var = 'imguiF'},
    {name = 'akacross.cursor',   var = 'cursorM'},
    {name = 'akacross.notifications', var = 'notification'},
    {name = 'akacross.log', var = 'logM'},
    {name = 'akacross.commands', var = 'cmdM'},   -- chat commands, handed back on terminate
    {name = 'akacross.hotkeys',  var = 'hotkeysM'},   -- the bind set (editor: akacross.keybinds)
    {name = 'akacross.font_atlas', var = 'fontAtlasM'},
    {name = 'akacross.claims',   var = 'claimsM'},
    {name = 'driving.gearbox',   var = 'gearboxM'},
    {name = 'driving.speedo',    var = 'speedoM'},
    {name = 'driving.settings',  var = 'settingsM'},
}

--[[
    Self-heal: the files this mod ships, and where to refetch them.

    Deliberately NOT the DEPENDENCIES table - that one is the require manifest
    and its ORDER is the load sequence, so hanging file paths off it would mean
    requiring modules early just to learn their filenames. This is a plain path
    list, checked before anything is required.

    Only files that are ours to serve. Third-party libraries (mimgui, vkeys,
    game.keys) are excluded: not ours to redistribute from this repo, and a
    missing one is a broken install rather than a missing update.

    `akacross.style`, `akacross.interface` and `akacross.ui` are here but not
    in DEPENDENCIES because driving.settings requires them directly.
]]
local OWN_FILES = {
    'akacross/claims.lua', 'akacross/colors.lua', 'akacross/config.lua', 'akacross/carbJsonConfig.lua', 'akacross/pad.lua',
    'akacross/cursor.lua', 'akacross/deps.lua', 'akacross/hash.lua', 'akacross/functions.lua',
    'akacross/notifications.lua', 'akacross/log.lua',
    'akacross/font_atlas.lua', 'akacross/hotkeys.lua', 'akacross/imgui_funcs.lua', 'akacross/interface.lua',
    'akacross/keybinds.lua', 'akacross/scale.lua', 'akacross/style.lua', 'akacross/ui.lua', 'akacross/window.lua', 'akacross/omp_browser.lua',
    'akacross/overlay_client.lua', 'akacross/overlay_host.lua',
    'akacross/overlay_queue.lua', 'akacross/overlay_painter.lua',
    'akacross/overlay_windows.lua',
    'driving/gearbox.lua', 'driving/settings.lua', 'driving/speedo.lua',
    'akacross/draw.lua', 'akacross/draw_imgui.lua', 'akacross/fonts.lua', 'akacross/overlay_toasts.lua',
    'akacross/render.lua',
    'akacross/app.lua',
    'akacross/update_ui.lua', 'akacross/updater.lua',
    'akacross/commands.lua',
    'akacross/perf.lua', 'akacross/perf_host.lua',   -- /perf, every mod at once
}

-- ---------------------------------------------------------------------------
-- Bootstrap (BOOT-2/3): the same bytes in every mod - only the identity locals
-- (MOD_ID, REPO_URL, RELEASE_REF), DEPENDENCIES and OWN_FILES above it differ.
-- lib/akacross/test/entry_check.lua fails any entry whose copy has drifted.
-- ---------------------------------------------------------------------------

-- Pinned to THIS release's tag, never a branch. A repair restores the bytes the
-- installed version shipped; fetching a missing file from main would install
-- newer code nobody asked for, which is an update - and updates are offered,
-- never pushed.
local LIB_URL = REPO_URL .. '/-/raw/' .. RELEASE_REF .. '/lib/'

-- Stage zero: fetch deps.lua itself when it is the file that is missing or too
-- old to run deps.prepare. Natives only - it repairs the thing it would import.
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local path = getWorkingDirectory() .. '\\lib\\akacross\\deps.lua'
    local probe = io.open(path, 'rb')
    local text = probe and probe:read('*a') or ''
    if probe then probe:close() end
    if text:find('function deps.prepare', 1, true) then return false end
    if #text > 0 then
        -- an old copy is replaced at most once per version: a tag still
        -- serving it must not be refetched every launch
        local markerDir = getWorkingDirectory() .. '\\config\\' .. MOD_ID
        local mf = io.open(markerDir .. '\\.depsboot', 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(markerDir)
        mf = io.open(markerDir .. '\\.depsboot', 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end

    print('[' .. shortName:upper() .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing') .. ' - fetching it, then repairing the rest')
    createDirectory(getWorkingDirectory() .. '\\lib')
    createDirectory(getWorkingDirectory() .. '\\lib\\akacross')
    local staging = path .. '.new'
    os.remove(staging)
    downloadUrlToFile(LIB_URL .. 'akacross/deps.lua', staging, function(_, status)
        if status == 6 then
            lua_thread.create(function()
                wait(750)   -- status 6 fires before the handle closes
                if not loadfile(staging) then os.remove(staging) return end
                os.remove(path)
                if not os.rename(staging, path) then
                    -- Wine/Windows: rename fails while any handle is open
                    local src = io.open(staging, 'rb')
                    local dst = src and io.open(path, 'wb')
                    if dst then dst:write(src:read('*a')); dst:close() end
                    if src then src:close() end
                    os.remove(staging)
                end
                thisScriptRef:reload()
            end)
        end
    end)
    return true
end

if bootstrapDeps() then
    function main() wait(-1) end
    return
end

-- Everything after stage zero is deps.prepare: sync against this release's
-- manifest (fetched once when absent), self-heal missing files, then load
-- DEPENDENCIES in order. `repairing` means a download is under way and the
-- script reloads when it lands, so this instance parks.
local okDeps, deps = pcall(require, 'akacross.deps')
if not (okDeps and type(deps) == 'table' and deps.prepare) then
    print('[' .. shortName:upper() .. '] cannot start - lib/akacross/deps.lua is unavailable')
    return
end
local modules, depReport, repairing = deps.prepare{
    label        = shortName:upper(),
    mod          = MOD_ID,
    version      = scriptVersion,
    manifestUrls = {   -- this version's manifest only; deps rejects any other version
        LIB_URL .. MOD_ID .. '/manifest.lua',
    },
    files        = OWN_FILES,
    baseUrl      = LIB_URL,
    markerDir    = getWorkingDirectory() .. '\\config\\' .. MOD_ID,
    reinstallUrl = REPO_URL .. '/-/releases',
    reload       = function() thisScriptRef:reload() end,
    dependencies = DEPENDENCIES,
}
if repairing then
    function main() wait(-1) end
    return
end
-- deps.load has already printed what is missing and installed a main() that
-- repeats it in chat; a module cannot abort the chunk that required it.
if not depReport.ok then return end

local imgui    = modules.imgui
local scaleM   = modules.scaleM
local configM  = modules.configM
local windowM  = modules.windowM
local appM     = modules.appM
local updaterM   = modules.updaterM
local updateUiM  = modules.updateUiM
local styleM   = modules.styleM
local uiM      = modules.uiM
local imguiF   = modules.imguiF
local cursorM  = modules.cursorM
local notification = modules.notification
local hotkeysM = modules.hotkeysM
local fontAtlasM = modules.fontAtlasM
local claimsM  = modules.claimsM
local gearboxM = modules.gearboxM
local speedoM  = modules.speedoM
local settingsM = modules.settingsM

-- The script's logger (akacross.log): errors and warnings to moonloader.log,
-- info and above to logs\akacross.log as well, shared with the other mods.
local logM = modules.logM
local cmdM = modules.cmdM
local log = logM.setup{name = scriptName}

local new = imgui.new

--[[
    THE ACCENT, AND THE TITLE BAR FILL.

    The whole theme change for this mod is two arguments. akacross.style 0.5.0
    takes the accent pair as parameters and deriveAccentColors pushes them through the
    section headings, the card edge and title, the checkmarks, the slider grabs,
    the tab highlights and the registry's default title bar - so the metrics,
    the greys and the rounding stay the shared theme's and this mod keeps
    tracking it when that file changes. There is no palette here and there is
    not going to be one.

    TWO COLOURS, BECAUSE THERE ARE TWO JOBS. ACCENT is the LIVE mark - check
    marks, slider grabs, the section headings, the card edge - and it is meant
    to be bright, because those are small. ACCENT_DIM is the RESTING FILL:
    tabs, headers, hover states, borders, separators. Those are large areas,
    and painting them at full accent turns a selected tab into a solid bar of
    pure colour with the label sitting on top of it. #1C6E78 is autofps's own
    dim half of the same pair, so this is that palette rather than a guess.

    style.apply takes both (0.5.0); pass one and it behaves like 0.4.0, pass
    none and the shared purple pair is unchanged.

    {r,g,b} floats: that is what style.toAccent takes (it also accepts an ImVec4
    out of a colour picker, which is how autobind feeds it a user setting). A
    hex integer is silently ignored and the shared purple comes back. Each mod
    declares its own pair rather than reading one from akacross.style, because
    autobind's accent is a USER SETTING - the shared module owns the role split,
    not the hue.

    The title bar is the dark panel colour (#1A2029, akacross.app's default)
    with the accent kept for the things that are actually live.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78

-- akacross.functions does setfenv(1, extra_funcs), so everything that LOOKS
-- like a global definition in that file (keycheck, PressTypes, getZoneName,
-- ...) actually lands on the module table. Requiring it is not enough; this
-- call is what publishes the helpers into _G, and autobind has always made it
-- (autobind.lua:932).
--
-- Without it `keycheck` is nil and the keybind poll dies on the first press.
-- That was invisible until the binds had keys at all: the poll short-circuits
-- on `#bind.Keys > 0` first, so an empty keybinds.json hid it completely.
require('akacross.functions').install_globals()

-- ---------------------------------------------------------------------------
-- Chat helper
-- ---------------------------------------------------------------------------
-- autobind.utils.formattedAddChatMessage is autobind-owned; this is the same
-- two lines rather than a dependency on the script we are splitting away from.
--[[
    The chat tag.

    `formattedAddChatMessage` used to be written out here, and identically in
    four other entries - the shared runtime owns it now (akacross.functions).
    All this does is tell it which name to print.
]]
setChatTag(scriptName)

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
-- Read at call time by the modules as globals, exactly as they were under
-- autobind - which is why gearbox.lua moved across untouched.
Gearbox = {
    Enable = new.bool(false),
    Bikes = new.bool(true),
    RealisticReverse = new.bool(true),
    AutoClutch = new.bool(true),
    ShiftKick = new.bool(true),
    QuietLimiter = new.bool(true),
    ShiftCut = new.float[1](0.12),
    ReverseMaxSpeed = new.float[1](8.0),
    ShiftMessages = new.bool(false),
    BlockOverRev = new.bool(true),
    OverRevLimit = new.float[1](1.05),
    IdleRpm = new.float[1](0.14),
    FreeRevCeiling = new.float[1](0.75),
    ShiftUpAt = new.float[1](0.90),
    RevSmoothing = new.float[1](0.25)
}

Speedo = {
    Enable = new.bool(false),
    Units = new.int(0),
    SpeedFactor = new.float[1](4.80),
    Size = new.float[1](320.0),        -- gauge width in design px
    -- Independent of Settings.uiScale on purpose: the gauge follows the
    -- resolution factor and this, never the UI slider.
    Scale = new.float[1](1.0),
    Redline = new.float[1](0.86),
    ShowGear = new.bool(true),
    ShowRpmScale = new.bool(true),
    ShowShiftLight = new.bool(true),
    OnlyWhenDriving = new.bool(true),
    -- Redraw at the monitor's refresh rate instead of a fixed 60 Hz (the
    -- Speedometer window's refresh). Off by default, as fastmap's is.
    MatchRefresh = new.bool(false),
    ShowBackground = new.bool(true),
    BackgroundColor = imgui.ImVec4(0.03, 0.04, 0.06, 0.82),
    ShowBorder = new.bool(false),
    BorderColor = imgui.ImVec4(0.50, 0.0, 0.50, 1.0), -- TWPURPLE
    BorderSize = new.float[1](1.0),
    Rounding = new.float[1](10.0),
    Padding = imgui.ImVec2(0.0, 0.0),
    Pivot = imgui.ImVec2(0.5, 1.0),
    AccentColor = imgui.ImVec4(0.16, 0.78, 1.00, 1.0),
    RedlineColor = imgui.ImVec4(1.00, 0.22, 0.16, 1.0),
    NeedleColor = imgui.ImVec4(1.00, 0.45, 0.07, 1.0),
    TextColor = imgui.ImVec4(1.0, 1.0, 1.0, 1.0)
}

local screenX, screenY = getScreenResolution()
screenRes = imgui.ImVec2(screenX, screenY) -- global: akacross.scale reads it

Windows = {
    positions = {
        Speedometer = imgui.ImVec2(screenRes.x / 2, screenRes.y - 12),
        Settings = imgui.ImVec2(screenRes.x / 2, screenRes.y / 2),
    },
    states = {
        Speedometer = new.bool(true),
        -- not persisted open: a settings window that reopens itself every
        -- launch is a nuisance, and it is one command away
        Settings = new.bool(false),
    },
}

-- Mod-wide settings. uiScale is the user multiplier on top of the automatic
-- resolution factor akacross.scale derives; 1.0 means "auto only", which is
-- what autobind's own UI scale slider means.
Settings = {
    uiScale = new.float[1](1.0),
}

Keybinds = {
    GearUp = {Toggle = new.bool(true), Keys = {VK_Z}, Types = {'KeyPressed'}},
    GearDown = {Toggle = new.bool(true), Keys = {VK_X}, Types = {'KeyPressed'}},
    -- KeyDown on purpose: it re-fires every frame the key is held, which is
    -- what makes the clutch a hold control (see gearbox.holdClutch).
    Clutch = {Toggle = new.bool(true), Keys = {VK_LCONTROL}, Types = {'KeyDown'}},
    ManualGearbox = {Toggle = new.bool(true), Keys = {VK_MENU, VK_G}, Types = {'KeyDown', 'KeyPressed'}},
    Speedometer = {Toggle = new.bool(true), Keys = {VK_MENU, VK_H}, Types = {'KeyDown', 'KeyPressed'}}
}

--[[
    The rebindable keys. `trigger` is the Type the chord's LAST key gets, and it
    is the whole hold-vs-tap decision:

      KeyPressed  fires once per press - a shift is one gear per press, and a
                  repeat would run the box to top gear while you held it.
      KeyDown     re-fires every frame the key is held, which is what makes the
                  clutch a hold control rather than a toggle (gearbox.holdClutch
                  reads it as "still held this frame").

    So the clutch row is not a typo, and rebinding it keeps the hold behaviour
    because the trigger travels with the ROW, not with the old key.
]]
local KEYBIND_ROWS = {
    {key = 'GearUp', label = 'Shift Up', trigger = 'KeyPressed',
     desc = 'One gear up per press. Defaults to Z.'},
    {key = 'GearDown', label = 'Shift Down', trigger = 'KeyPressed',
     desc = 'One gear down per press. Defaults to X.'},
    {key = 'Clutch', label = 'Clutch (hold)', trigger = 'KeyDown',
     desc = 'Held, not tapped - the drive cuts for as long as it is down. Defaults to LCTRL.'},
    {key = 'ManualGearbox', label = 'Toggle Manual', trigger = 'KeyPressed',
     desc = 'Switches the manual transmission on and off. Defaults to ALT + G.'},
    {key = 'Speedometer', label = 'Toggle Speedometer', trigger = 'KeyPressed',
     desc = 'Shows or hides the gauge. Defaults to ALT + H.'},
}

-- The bind set (akacross.hotkeys): made before the config loads, so it holds
-- the shipped chords; `menu` adds the bindable Menu key (unbound).
local bindSet = hotkeysM.set{binds = Keybinds, rows = KEYBIND_ROWS, menu = Windows.states.Settings, log = log}

-- ---------------------------------------------------------------------------
-- Config migration: autobind -> driving
-- ---------------------------------------------------------------------------
-- Adopt the user's tuned gearbox/speedo settings on first run instead of
-- handing them defaults. COPY, never move: autobind still reads its own copy
-- until the feature is deleted from it (step 7), and a user who unloads this
-- mod must find their old settings intact.
--
-- Idempotent by construction - it only ever writes a file that does not exist,
-- so a second run is a no-op and a later edit here can never clobber settings
-- the user has since changed on this side.
local function migrateFromAutobind()
    local wd = getWorkingDirectory()
    configM.copyMissing{
        from = wd .. '\\config\\autobind\\',
        to = wd .. '\\config\\driving\\',
        files = {'gearbox.json', 'speedo.json'},
        onCopy = function(name)
            log.info("migrated %s from autobind", name)
        end,
    }
end

-- register() must see the defaults: cjc snapshots them for reset on first load
-- The release (akacross.updater): the offer-only update flow every mod shares -
-- the check, the offer, /driving update, the update window, the "updated from X"
-- notice. Its state is config/driving/update.json; the UI half is akacross.update_ui.
-- The in-game changelog (META-4), newest first: /driving version and the
-- "updated to" notice read it. Player-facing lines only.
local CHANGELOG = {
    ["0.1.11"] = {
        "Hides under open.mp's in-game server browser (F9) again with open.mp launcher 1.7, whose updated client it did not recognise.",
        "Uses a little less time per frame while it is on screen: the game's chat, dialog and pause state is checked up to ten times a second instead of every frame (still every frame while a menu is open).",
    },
    ["0.1.10"] = {
        "Hidden while open.mp's in-game server browser (F9) is open, so nothing draws over it; it comes back when the browser closes.",
    },
    ["0.1.9"] = {
        "A missing or damaged file is repaired from this version's own copy, never a newer one.",
        "The menu and notifications use the akacross font from the first frame, not only after the first Apply.",
        "Settings save themselves two seconds after you stop changing them, and when the game closes.",
        "A Menu key you can bind to open this window (unbound by default).",
        "Updates are offered, never installed on their own: Interface tab > Updates shows what an update would download, and /driving update installs it. Checking at startup is off by default.",
        "Menus and on-screen panels redraw only when something changes or you use them, which leaves more frames for the game; /perf shows what every akacross mod costs per frame.",
        "A key you have just bound no longer fires on the same press that bound it.",
        "Closing the game no longer releases graphics objects into a device that is shutting down (a crash on exit).",
        "The speedometer moves and resizes only while you edit the layout (Interface tab > Edit layout for this mod, Edit all mods for every mod at once, or /layout): drag to move, scroll over it to resize, Escape or Done to finish. Opening the settings window no longer makes it movable. While editing it shows even on foot.",
        "Speedometer > Match Refresh Rate (off by default): the needle redraws at your monitor's refresh rate instead of 60 times a second, smoother on a faster screen.",
        "While the settings window is open or you edit the layout, the speedometer shows even switched off or on foot, with a sample reading, so you can place it.",
        "/driving version shows this list.",
    },
}

local release = updaterM.release{
    changeLog = CHANGELOG,
    label = 'Driving', mod = MOD_ID, repo = REPO_URL, version = scriptVersion,
    scriptPath = thisScriptRef.path, command = '/driving', log = log,
    say = function(t) formattedAddChatMessage(t) end,
    toast = function(text, kind) notification.Notification(scriptName, text, kind or 'info', 8.0) end,
    reload = function() thisScriptRef:reload() end,
}

local cfg = configM.open('driving')
    :register('gearbox', Gearbox, {schema = {version = 1}})
    :register('speedo', Speedo, {schema = {version = 1}})
    :register('settings', Settings, {schema = {version = 1, ranges = {uiScale = {0.5, 2.0}}}})
    :register('windows', Windows, {schema = {version = 1}})
    :register('keybinds', Keybinds, {
        schema = {version = 1},
        -- Lists must replace, not merge, or a rebound key accumulates - but
        -- clear ONLY the binds the file will restore. Wiping all of them means
        -- any bind added in a later version, one the saved file has never heard
        -- of, loads with no keys at all.
        clear = hotkeysM.clearSaved,
    })

-- must run after open() has created config/driving/ and before load(), or the
-- copied file would not be there for cjc to read
migrateFromAutobind()
release:register(cfg)   -- config/driving/update.json
cfg:load()
cfg:autosave{quiet = 2000}

-- A file in which every bind is empty (the first build's clear hook wrote one)
-- gets the shipped chords back; see akacross.hotkeys.
bindSet:repair(cfg, 'keybinds')

-- The settings window is never restored open. It is in windows.json only
-- because the whole states table is persisted together (the speedometer's
-- toggle genuinely should survive a restart), so force it shut after the load
-- rather than leaving the user with a menu in their face every launch.
Windows.states.Settings[0] = false

-- ---------------------------------------------------------------------------
-- Ownership
-- ---------------------------------------------------------------------------
-- Declared before anything is driven, so autobind's copy stands down on its
-- next check rather than fighting us for a frame.
-- The claim set (akacross.claims): supersedes autobind's copy, refreshed by
-- the main loop, handed back on unload. Logs who it stands down for.
local claimSet = claimsM.join{script = scriptName, supersedes = {'autobind'},
    claims = {'gearbox.control', 'speedo.render'}, log = log}

-- ---------------------------------------------------------------------------
-- Window
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- Fonts
-- ---------------------------------------------------------------------------
--[[
    TWO faces, baked at DIFFERENT factors on purpose.

    x2large is UI text - menus and labels - and follows the UI scale.

    speedo is the gauge. It gets its own face because the gauge deliberately
    does not follow the UI scale: it has its own Scale control over the
    resolution factor. Sharing one face meant the atlas was baked at the UI
    factor while the glyphs were drawn at the gauge factor, so the digits went
    soft or sharp depending on how far the two had drifted apart.

    Its base is 44 because that is the largest glyph the gauge draws (the speed
    digits; the rest are 31, 11 and 9). The old shared face was baked at 18 and
    drawn at 44 - a 2.4x upscale at DEFAULT settings, so the numbers were soft
    all along, not only after a scale change.

    Both .ptr stay nil until OnInitialize runs (the renderer must exist before a
    font can be baked), which is why speedo guards on it and returns early.
]]
local SPEEDO_GLYPH_PX = 44.0

--- The factor the gauge is drawn at: resolution only, times the user's gauge
--- scale. Deliberately not scaleM.get() - matches speedo.windowSize().
local function gaugeFactor()
    return Speedo.Scale[0] * scaleM.auto()
end

--- Bake size for the gauge face, clamped. At 2.5x scale on 4K the unclamped
--- size is ~220px and an atlas that large costs more than the sharpness is
--- worth; past the clamp the glyphs minify slightly, which is invisible next
--- to the upscaling this replaces.
local function speedoFontPx()
    return math.min(SPEEDO_GLYPH_PX * gaugeFactor(), 120.0)
end

--[[
    The UI half every mod shares (akacross.app): the menu face with icons is
    Fonts[0], then x2large and the gauge face, re-baked together on every
    scale commit. `fontData` stays the global lib/driving/speedo.lua reads.
]]
local app = appM.new{
    imgui = imgui, scale = scaleM, style = styleM, window = windowM, cursor = cursorM,
    notification = notification, fontAtlas = fontAtlasM, icons = uiM, imguiF = imguiF,
    name = scriptName, label = shortName:upper(), log = log,
    alive = function() return not terminating end,
    accent = ACCENT, accentDim = ACCENT_DIM, uiScale = Settings.uiScale,
    screenRes = screenRes,
    fonts = {faces = {
        {name = 'menu', icons = true},
        {name = 'x2large', size = 18.0},
        {name = 'speedo', size = speedoFontPx},
    }},
}
local windows = app.windows
fontData = app.fonts

local noBackground = imgui.ImVec4(0, 0, 0, 0)

--[[
    Placing the gauge: while the settings window is open or the layout is
    edited it shows even when it would not - switched off, or on foot with
    "only when driving" - and on foot it draws the sample reading
    (speedo.renderSpeedo(true)), so it can be put where it belongs. Not when
    another copy owns it: that copy draws its own.
]]
local function placingSpeedo()
    return Windows.states.Settings[0] or windowM.editing()
end

windows:add('Speedometer', {
    -- The needle at 60 Hz, or at the monitor's rate with Match Refresh Rate
    -- on (akacross.window displayHz: on a 144 Hz screen a 60 Hz needle steps
    -- against the world); the overlay host holds the gauge in between.
    refresh = function() return Speedo.MatchRefresh[0] and windowM.displayHz() or 60 end,
    open = Windows.states.Speedometer,
    conditions = function()
        return claimSet:owns('speedo.render') and (speedoM.shouldRender() or placingSpeedo())
    end,
    pos = Windows.positions.Speedometer,
    pivot = Speedo.Pivot,
    borderSize = Speedo.BorderSize,
    -- Moved and resized only while the layout is edited (Interface tab: Edit
    -- layout / Edit all mods, or /layout), so a stray click while driving
    -- cannot shove the gauge across the screen. Shown while placing even on
    -- foot or switched off (placingSpeedo above); the wheel sets the Speedo
    -- scale - geometry at once, the gauge's face once the wheel rests.
    movable = true, label = 'Speedometer',
    resize = {get = function() return Speedo.Scale end, min = 0.5, max = 2.5,
        onChange = function() windows:buildSizes() end, onCommit = function() app:requestScale() end},
    titlebarHeight = new.int(-1),
    overlay = new.bool(true),
    role = windowM.ROLE_OVERLAY,
    allowCursor = new.bool(false),
    sizer = function(size) size.x, size.y = speedoM.windowSize() end,
    style = function(p)
        p:color(imgui.Col.WindowBg, Speedo.ShowBackground[0] and Speedo.BackgroundColor or noBackground)
        p:color(imgui.Col.Border, Speedo.ShowBorder[0] and Speedo.BorderColor or noBackground)
        p:varFloat(imgui.StyleVar.WindowBorderSize, Speedo.ShowBorder[0] and Speedo.BorderSize[0] or 0)
        p:varFloat(imgui.StyleVar.WindowRounding, Speedo.Rounding[0])
        p:varVec2(imgui.StyleVar.WindowPadding, Speedo.Padding)
    end,
    draw = function()
        speedoM.renderSpeedo(placingSpeedo() and not gearboxM.getState().inVehicle)
    end,
})

-- Settings. A real titled window, unlike the overlay: NoResize because the
-- size is driven by content, and titlebarHeight bounds the drag zone so a
-- slider drag never moves the window instead of moving the slider.
-- Tabbed and explicitly sized, for the same reason fastmap's is: as one
-- auto-resizing column this panel was ~700px tall and would run off a smaller
-- screen with the footer buttons unreachable.
--
-- The height is the TALLEST tab's, measured rather than guessed (moondev,
-- 1.00x). It was 540 for Transmission's eleven rows under two headings; with
-- Rev Needle split into its own tab, Keybinds' five binds are the tallest, and
-- 512 leaves ~20px between their last line and the footer, the same room the
-- other menus in the family get. The shorter tabs still carry dead space below
-- their last row, which is what a fixed-size tabbed window costs.
local SETTINGS_DESIGN = {w = 720, h = 512}

-- ---------------------------------------------------------------------------
-- The status card
-- ---------------------------------------------------------------------------
--[[
    What the window is configuring, live, at the top of it - the pattern autofps
    settled on and akacross.style.card now carries for every mod here.

    It earns its place in this one specifically because the gearbox has FOUR
    ways of not being engaged that all look identical from the settings panel:
    switched off, another script owning the claim, not in a vehicle, or in a
    vehicle the box does not support. The Transmission tab could only ever show
    the first of those.

    Every string is cached on the value that decides it. style.card calls these
    once per frame, and formatting a gear readout sixty times a second is
    exactly the waste the rest of this mod avoids.
]]
local styleM = require('akacross.style')

local cardCache = {onFor = nil, on = '', rightFor = nil, right = '', statusFor = nil, status = ''}

local function cardTitle()
    local on = Gearbox.Enable[0]
    if cardCache.onFor ~= on then
        cardCache.onFor = on
        cardCache.on = on and 'MANUAL ON' or 'MANUAL OFF'
    end
    return cardCache.on
end

--- Gear and speed while driving, so the panel doubles as a readout when the
--- gauge is off. Keyed on both, so it refreshes when either moves.
local function cardRight()
    local st = gearboxM.getState()
    local key = st.manual and (st.gear * 10000 + math.floor(st.speedKmh)) or false
    if cardCache.rightFor ~= key then
        cardCache.rightFor = key
        if not key then
            cardCache.right = 'not driving'
        else
            cardCache.right = ('gear %s   %d km/h')
                :format(gearboxM.gearLabel(st.gear), math.floor(st.speedKmh))
        end
    end
    return cardCache.right
end

--- The most disabling reason wins, so the user is told the one thing actually
--- stopping the box engaging rather than the first fact that happens to be
--- false.
local function cardStatus()
    local st = gearboxM.getState()
    local taken = claimSet:deferring('gearbox.control')
    local key = taken or (not Gearbox.Enable[0] and 'off')
        or (not st.inVehicle and 'out') or (st.manual and 'on') or 'idle'
    if cardCache.statusFor ~= key then
        cardCache.statusFor = key
        if taken then
            cardCache.status = ('%s owns the gearbox; this copy is standing down'):format(taken)
        elseif key == 'off' then
            cardCache.status = 'Manual transmission is switched off'
        elseif key == 'out' then
            cardCache.status = 'Not driving a vehicle the gearbox supports'
        elseif key == 'on' then
            cardCache.status = ('%d-speed box engaged'):format(st.numGears)
        else
            cardCache.status = 'Engaged, waiting on a drive gear'
        end
    end
    return cardCache.status
end

local CARD = {
    title = cardTitle,
    right = cardRight,
    status = cardStatus,
    tooltip = 'Click to switch the manual transmission on or off.',
    onClick = function() gearboxM.setEnabled(not Gearbox.Enable[0]) end,
}


--- Height for a tab body: measured, never guessed. See akacross.style, which
--- owns the rule now - this was one of ten identical copies of it.
local bodySize = styleM.tabBodySize

windows:add('Driving Settings', {
    open = Windows.states.Settings,
    pos = Windows.positions.Settings,
    pivot = imgui.ImVec2(0.5, 0.5),
    size = imgui.ImVec2(SETTINGS_DESIGN.w, SETTINGS_DESIGN.h),
    flags = imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoTitleBar
        + imgui.WindowFlags.NoSavedSettings,
    borderSize = new.float(1),
    dragging = new.bool(true),
    titlebarHeight = new.int(30),
    overlay = new.bool(false),
    role = windowM.ROLE_WINDOW,
    allowCursor = new.bool(true),
    sizer = function(size)
        size.x = scaleM.i(SETTINGS_DESIGN.w)
        size.y = scaleM.i(SETTINGS_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        styleM.card(CARD)
        updateUiM.banner(release)

        if imgui.BeginTabBar("##drvTabs") then
            if imgui.BeginTabItem("Transmission") then
                if imgui.BeginChild("##drvGbxBody", bodySize(), false) then
                    settingsM.renderTransmission()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- Next to Transmission: the needle is shaped from the gearbox's revs.
            if imgui.BeginTabItem("Rev Needle") then
                if imgui.BeginChild("##drvRevBody", bodySize(), false) then
                    settingsM.renderRevNeedle()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Speedometer") then
                if imgui.BeginChild("##drvSpdBody", bodySize(), false) then
                    settingsM.renderSpeedo()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- Appearance sits next to Speedometer, not after Keybinds: the two
            -- are read together when you are setting the gauge up.
            if imgui.BeginTabItem("Appearance") then
                if imgui.BeginChild("##drvLookBody", bodySize(), false) then
                    settingsM.renderAppearance()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Keybinds") then
                if imgui.BeginChild("##drvBindBody", bodySize(), false) then
                    bindSet:render()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Interface") then
                if imgui.BeginChild("##drvUiBody", bodySize(), false) then
                    settingsM.renderInterface()
                    updateUiM.section(release)
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            imgui.EndTabBar()
        end

        -- Footer outside every child, so it cannot be scrolled away from.
        imgui.Separator()
        if imgui.Button("Save") then
            cfg:save()
            notification.Notification(scriptName, "Settings saved.", "success", 5.0)
        end
        imgui.SameLine()
        if imgui.Button("Reset to defaults") then
            cfg:reset()
            bindSet:reset()   -- cjc cannot reset binds; the set restores its own
            settingsM.resync()
            app:requestScale()
            notification.Notification(scriptName, "Settings reset to defaults.", "warn", 6.0)
        end
        imgui.SameLine()
        if imgui.Button("Close") then Windows.states.Settings[0] = false end
    end,
})

settingsM.setSizeCallback(function() windows:buildSizes() end)
-- Flag only: the commit re-bakes the font atlas (D3D work) and must run on the
-- render thread, so the OnFrame callback picks this up.
settingsM.setScaleCallback(function() app:requestScale() end)

updateUiM.attach(release, app)
app:start()

-- ---------------------------------------------------------------------------
-- Keybinds
-- ---------------------------------------------------------------------------
local keyFunctions = {
    GearUp = function() gearboxM.shiftUp() end,
    GearDown = function() gearboxM.shiftDown() end,
    Clutch = function() gearboxM.holdClutch() end,
    ManualGearbox = function()
        local enabled = gearboxM.setEnabled(not Gearbox.Enable[0])
        formattedAddChatMessage(("Manual transmission: {%06x}%s"):format(
            enabled and clr_REALGREEN or clr_RED, enabled and "on" or "off"))
    end,
    Speedometer = function()
        Speedo.Enable[0] = not Speedo.Enable[0]
        formattedAddChatMessage(("Speedometer: {%06x}%s"):format(
            Speedo.Enable[0] and clr_REALGREEN or clr_RED, Speedo.Enable[0] and "on" or "off"))
    end,
}

-- The shared poller sorts current chord lengths on every pass, so a rebind to
-- Alt+G cannot be shadowed by a bare-G action.
--[[
    Key capture for the Keybinds tab.

    onWindowMessage is the only place a press arrives exactly once, with its
    virtual-key code, before the game acts on it - a settings window cannot see
    raw key messages, and polling isKeyDown in a render pass catches the click
    that armed the rebind.

    The message is CONSUMED while capturing, so binding Z does not also shift up
    on the press that bound it.
]]
function onWindowMessage(msg, wparam, lparam)
    -- An armed rebind takes the key first (Escape included: it cancels the
    -- rebind rather than closing the menu).
    if bindSet:message(msg, wparam) then return end
    -- Escape closes the focused menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end
end

-- The gearbox binds act only while this script owns the gearbox.
local function bindsAllowed() return claimSet:owns('gearbox.control') end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
function main()
    if not isSampLoaded() then return end
    -- the SA-MP API is SAMPFUNCS' (and it needs CLEO for its opcodes)
    if not isSampfuncsLoaded() then log.error('SAMPFUNCS (with CLEO) is required - not starting') return end
    while not isSampAvailable() do wait(100) end
    release:start()   -- the post-update notice, then the startup check when turned on


    -- /manual and /speedo are ours now: autobind stopped registering them when
    -- gearbox/speedo were deleted from it. sampRegisterChatCommand does not
    -- arbitrate - a second registration silently shadows the first - so these
    -- may only be claimed once no other script is registering them.
    cmdM.register("driving", function(params)
        -- `/driving log [level|area]`: what driving shows in chat (akacross.log)
        local logArgs = params:match('^%s*[Ll][Oo][Gg]%f[%A]%s*(.-)%s*$')
        if logArgs then log.reply(logArgs, '/driving log') return end
        if release:command(params) then return end   -- /driving update
        Windows.states.Settings[0] = not Windows.states.Settings[0]
    end)
    cmdM.register("manual", function()
        -- setEnabled, not a raw flag flip: disabling has to hand the driven
        -- vehicle its own handling block back.
        local enabled = gearboxM.setEnabled(not Gearbox.Enable[0])
        formattedAddChatMessage(("Manual transmission: {%06x}%s"):format(
            enabled and clr_REALGREEN or clr_RED, enabled and "on" or "off"))
    end)
    cmdM.register("speedo", function()
        Speedo.Enable[0] = not Speedo.Enable[0]
        formattedAddChatMessage(("Speedometer: {%06x}%s"):format(
            Speedo.Enable[0] and clr_REALGREEN or clr_RED, Speedo.Enable[0] and "on" or "off"))
    end)
    log.info("ready - /driving, /driving log, /manual, /speedo")
    -- a config file the schema had to reset was backed up first; say where
    for _, note in ipairs(cfg:notes()) do formattedAddChatMessage(note, clr_YELLOW) end

    while true do
        wait(0)
        claimSet:tick()   -- claims refresh every 2 s
        cfg:poll(getGameTimer())
        bindSet:poll(keyFunctions, bindsAllowed)
        -- enforce() is what actually holds the selected gear; without the claim
        -- two scripts would fight over the same handling pointer.
        if claimSet:owns('gearbox.control') then
            gearboxM.enforce()
        end
    end
end

-- ---------------------------------------------------------------------------
-- Teardown
-- ---------------------------------------------------------------------------
-- gearbox parks OUR ffi buffer's address in the driven vehicle's handling
-- pointer. Leaving it there after unload is a dangling pointer into freed Lua
-- memory, so the restore is mandatory and must run even on a crash-unload.
function onScriptTerminate(scr, quitGame)
    if scr == thisScriptRef then
        -- Close the exit gate first: everything below can yield or fault,
        -- and the renderer must not still be drawing while it does.
        terminating = true
        pcall(cmdM.release, quitGame)   -- our chat commands; none while the game quits
        pcall(function() gearboxM.shutdown() end)
        pcall(function() cfg:flush() end)   -- file I/O, safe on quit too
        claimSet:shutdown()
    end
end

-- A superseding or superseded script appearing/leaving changes who owns what.
function onScriptLoad() claimSet:loaded() end   -- another script came up: look now
