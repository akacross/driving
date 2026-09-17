script_name("driving")
script_description("Manual sequential transmission and an NFS-style speedometer overlay.")
script_version("0.1.5")
script_authors("akacross")
script_url("https://akacross.net/")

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
    {name = 'mimgui',            var = 'imgui'},
    {name = 'game.keys',         var = 'gkeys'},
    {name = 'akacross.colors',   var = 'colors'},     -- clr_* globals (this one IS a load side effect)
    {name = 'akacross.functions',var = 'extra_funcs'},-- keycheck etc, via install_globals below
    {name = 'akacross.scale',    var = 'scaleM'},
    {name = 'akacross.config',   var = 'configM'},
    {name = 'akacross.window',   var = 'windowM'},
    {name = 'akacross.cursor',   var = 'cursorM'},
    {name = 'akacross.keybinds', var = 'keybindsM'},  -- the rebind editor, shared with fastmap
    {name = 'akacross.claims',   var = 'claimsM', required = false},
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

    `akacross.style` and `akacross.interface` are here but not in DEPENDENCIES,
    because driving.settings requires them directly - a missing copy used to
    fail inside that module rather than being named up front.
]]
local LIB_URL = 'https://gitlab.com/akacross/driving/-/raw/main/lib/'
local OWN_FILES = {
    'akacross/claims.lua', 'akacross/colors.lua', 'akacross/config.lua',
    'akacross/cursor.lua', 'akacross/deps.lua', 'akacross/hash.lua', 'akacross/functions.lua',
    'akacross/imgui_funcs.lua', 'akacross/interface.lua', 'akacross/keybinds.lua',
    'akacross/scale.lua', 'akacross/style.lua', 'akacross/window.lua',
    'driving/gearbox.lua', 'driving/settings.lua', 'driving/speedo.lua',
}

--[[
    SELF-HEAL, and why it runs before a single require().

    An install missing part of lib/ used to be terminal: deps.load() named the
    modules it could not find and the mod refused to start, with no way back
    except unpacking the archive again. That is exactly what a partial
    extraction produces - drop in the entry, miss lib/akacross, and every shared
    module is gone.

    So: check the files first, fetch what is absent, reload once.

    This runs BEFORE require() of anything, because the point is to repair the
    very files require() is about to look for, and it uses nothing but
    MoonLoader natives - reaching for akacross.deps here would make the healer
    depend on a file it exists to restore.

    Reload rather than continue: the entry builds its config tables, windows and
    keybinds at load time, so there is no seam to resume from once files arrive.

    LOOP GUARD: a reload after a download that fixed nothing would cycle
    forever. The marker records what was attempted; if the same files are still
    missing next pass, the mod reports and stays down.
]]
-- BOOTSTRAP: fetch the healer itself, if the healer is what is missing.
-- deps.selfHeal repairs lib/, and it lives in lib/akacross/deps.lua, so it is
-- the one file it cannot restore - and it is exactly the file a partial
-- extraction drops. Twelve lines of natives, then reload. This is the only
-- part that cannot be shared, because it is what makes the shared thing
-- loadable. See lib/akacross/deps.lua.
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local path = getWorkingDirectory() .. '\\lib\\akacross\\deps.lua'
    local probe = io.open(path, 'rb')
    local text = probe and probe:read('*a') or ''
    if probe then probe:close() end
    -- Present AND able to resolve release manifests (deps 0.5.0 `sync`). An
    -- older copy is replaced at most once per script version: the marker stops
    -- a branch still serving the old file from being refetched every launch.
    if text:find('function deps.sync', 1, true) then return false end
    if #text > 0 then
        local markerDir = getWorkingDirectory() .. '\\config\\driving'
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
        -- Reload rather than continue: everything below this point has already
        -- decided what deps is.
        if status == 6 then
            lua_thread.create(function()
                wait(750)   -- settle: status 6 fires before the handle closes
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

--[[
    SELF-HEAL, through akacross.deps.

    This was ~90 lines here, and the same ~90 lines in four other entries. The
    implementation is deps.selfHeal now; what stays is the only part that was
    ever per-mod - which files, from where, and where to put the loop-guard
    marker.

    SOFT-REQUIRED, and it has to be: deps.lua is itself one of the files a
    broken install may be missing, so a healer that cannot be loaded simply
    does not run. That is the honest answer rather than a fallback copy, which
    is what the five copies were.
]]
local function selfHeal()
    local okHeal, healer = pcall(require, 'akacross.deps')
    if not (okHeal and type(healer) == 'table') then return false end
    --[[
        deps 0.5.0 resolves this release's manifest (lib/driving/manifest.lua)
        against every other installed mod's: missing, stale and incompatible
        libraries are repaired, and a library another mod needs older is left
        alone. It falls back to the missing-files-only heal below when no
        manifest for this version can be had (a working copy).
    ]]
    if healer.sync then
        return healer.sync{
            label        = shortName:upper(),
            mod          = 'driving',
            version      = scriptVersion,
            manifestUrls = {
                'https://gitlab.com/akacross/driving/-/raw/main/lib/driving/manifest.lua',
                'https://gitlab.com/akacross/driving/-/raw/v' .. scriptVersion .. '/lib/driving/manifest.lua',
            },
            files        = OWN_FILES,
            baseUrl      = LIB_URL,
            markerDir    = getWorkingDirectory() .. '\\config\\driving',
            reinstallUrl = 'https://gitlab.com/akacross/driving/-/releases',
            reload       = function() thisScriptRef:reload() end,
        }
    end
    if not healer.selfHeal then return false end
    return healer.selfHeal{
        label        = shortName:upper(),
        files        = OWN_FILES,
        baseUrl      = LIB_URL,
        markerDir    = getWorkingDirectory() .. '\\config\\driving',
        reinstallUrl = 'https://gitlab.com/akacross/driving/-/releases',
        reload       = function() thisScriptRef:reload() end,
    }
end
if selfHeal() then
    function main() wait(-1) end
    return
end

-- akacross.deps is OPTIONAL: deleting lib/akacross/deps.lua must never stop a
-- script loading. Same fallback shape as autofps (docs/SHARED_RUNTIME.md).
local modules, depReport
local okDeps, deps = pcall(require, 'akacross.deps')
if okDeps and type(deps) == 'table' and deps.load then
    modules, depReport = deps.load(DEPENDENCIES, {label = shortName:upper()})
else
    modules, depReport = {}, {ok = true, missing = {}}
    for _, dep in ipairs(DEPENDENCIES) do
        local ok, result = pcall(require, dep.name)
        if ok and result then
            modules[dep.var] = result
        elseif dep.required ~= false then
            depReport.ok = false
            depReport.missing[#depReport.missing + 1] = dep.name
        end
    end
    if not depReport.ok then
        print(("[%s] cannot start - missing required module(s): %s")
            :format(shortName:upper(), table.concat(depReport.missing, ", ")))
    end
end
if not depReport.ok then return end

local imgui    = modules.imgui
local scaleM   = modules.scaleM
local configM  = modules.configM
local windowM  = modules.windowM
local cursorM  = modules.cursorM
local keybindsM = modules.keybindsM
local claimsM  = modules.claimsM
local gearboxM = modules.gearboxM
local speedoM  = modules.speedoM
local settingsM = modules.settingsM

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

    TITLEBAR_FILL is the second half. window 0.3.0's default onTitleBar lets the
    bar fill default to the active accent, which renders as a solid cyan strip;
    autofps's bar is the dark panel colour with the accent kept for the things
    that are actually live. styleM.titleBar takes `color` for exactly this, so
    the bar below is still the shared one taking an argument.
]]
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78
local TITLEBAR_FILL = imgui.ImVec4(0x1A / 255, 0x20 / 255, 0x29 / 255, 1.0)  -- #1A2029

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

-- Captured here, before any config machinery has touched the table: the clear
-- hook empties these lists before cjc snapshots them, so cjc's own "default" for
-- a bind is no keys at all. See akacross.keybinds for the full explanation.
local KEYBIND_DEFAULTS = keybindsM.captureDefaults(Keybinds)
local function restoreDefaultKeybinds()
    keybindsM.restoreDefaults(Keybinds, KEYBIND_DEFAULTS)
end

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
    local from = wd .. '\\config\\autobind\\'
    local to = wd .. '\\config\\driving\\'
    for _, name in ipairs({'gearbox.json', 'speedo.json'}) do
        local dst = to .. name
        local probe = io.open(dst, 'r')
        if probe then
            probe:close()
        else
            local src = io.open(from .. name, 'rb')
            if src then
                local body = src:read('*a')
                src:close()
                if body and #body > 0 then
                    local out = io.open(dst, 'wb')
                    if out then
                        out:write(body)
                        out:close()
                        print(("[%s] migrated %s from autobind"):format(shortName:upper(), name))
                    end
                end
            end
        end
    end
end

-- register() must see the defaults: cjc snapshots them for reset on first load
local cfg = configM.open('driving')
    :register('gearbox', Gearbox)
    :register('speedo', Speedo)
    :register('settings', Settings)
    :register('windows', Windows)
    :register('keybinds', Keybinds, {
        -- Lists must replace, not merge, or a rebound key accumulates - but
        -- clear ONLY the binds the file will restore. Wiping all of them means
        -- any bind added in a later version, one the saved file has never heard
        -- of, loads with no keys at all.
        clear = function(t, raw)
            for name, bind in pairs(t) do
                if type(bind) == 'table' and raw:find('"' .. name .. '"', 1, true) then
                    bind.Keys, bind.Types = {}, {}
                end
            end
        end
    })

-- must run after open() has created config/driving/ and before load(), or the
-- copied file would not be there for cjc to read
migrateFromAutobind()
cfg:load()

--[[
    Repair for a keybinds.json written by the first build of this mod, where
    EVERY bind loads with no keys and the shift keys are simply dead.

    How that file happened: the original clear hook wiped Keys/Types for every
    bind unconditionally, and akacross.config called it whether or not the file
    existed. On a first run there was no keybinds.json - nothing migrated it,
    the driving binds were never lifted out of autobind's - so the wipe ran
    against the freshly built defaults and cjc then CREATED the file from that
    emptied table. Every launch after that reloaded the empty file, so the
    damage was self-sustaining and there was no keybinds UI to undo it with.

    Both halves of the cause are fixed (the hook only clears binds the file
    actually names, and only fires when there is a file), but a fix on the write
    side does nothing for a file that is already empty. Hence this.

    "ALL of them empty" is the discriminator. One empty bind is a user who hit
    Clear in the Keybinds tab and must stay cleared; all five empty is not
    something anyone does by hand, and even if they did they get one restore and
    can clear them again. Dead shift keys with no way to notice why is the worse
    failure by a distance.
]]
if keybindsM.noneBound(Keybinds) then
    restoreDefaultKeybinds()
    cfg:save('keybinds')   -- so the repair survives even a crash-unload
    print(("[%s] every keybind was empty (first-build config); restored the defaults")
        :format(shortName:upper()))
end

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
local function owns(what)
    if not claimsM then return true end
    return claimsM.owns(what)
end

if claimsM then
    claimsM.setup{script = scriptName, supersedes = {'autobind'}}
    claimsM.claim('gearbox.control', 'speedo.render')
    local taken = claimsM.deferring('gearbox.control')
    if taken then
        print(("[%s] %s owns gearbox.control; standing down"):format(shortName:upper(), taken))
    end
end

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

fontData = {
    x2large = {base = 18.0, size = new.float(scaleM.font(18.0)), ptr = nil},
    speedo  = {base = SPEEDO_GLYPH_PX, size = new.float(SPEEDO_GLYPH_PX), ptr = nil},
}

local fontPaths = {
    getWorkingDirectory() .. '\\resource\\fonts\\SamsungSans-Medium.ttf',
    getFolderPath(0x14) .. '\\trebucbd.ttf', -- CSIDL_FONTS, autobind's fallback
}
local fontDefaultPath, fontBakedFactor
local fontRebuildDisabled = false

-- Forward declaration: commitUIScale below rebuilds the window sizes, and it is
-- defined before the registry is created. Without this it would resolve
-- `windows` as a global (nil) and silently skip the resize.
local windows

--[[
    Re-bake the atlas at the current factor so text is crisp rather than a
    stretched 1.0x bake. Mirrors autobind's rebuildFontAtlas, including the
    ordering that matters: release the D3D texture BEFORE building the new one,
    because re-creating without releasing crashed the DX9 backend.

    MUST run on the render thread. It is only ever called from the OnFrame
    callback via the uiScaleDirty flag - calling it from a lua_thread crashes
    the game.
]]
local function rebuildFontAtlas()
    if not fontDefaultPath then return end
    if fontRebuildDisabled then
        if fontBakedFactor then
            imgui.GetIO().FontGlobalScale = scaleM.get() / fontBakedFactor
        end
        return
    end
    local ok, err = pcall(function()
        imgui.InvalidateFontsTexture()
        local fonts = imgui.GetIO().Fonts
        fonts:Clear()
        fontData.x2large.size[0] = scaleM.font(fontData.x2large.base)
        fontData.x2large.ptr =
            fonts:AddFontFromFileTTF(fontDefaultPath, fontData.x2large.size[0])
        fontData.speedo.size[0] = speedoFontPx()
        fontData.speedo.ptr =
            fonts:AddFontFromFileTTF(fontDefaultPath, fontData.speedo.size[0])
        imgui.CreateFontsTexture()
    end)
    if ok then
        fontBakedFactor = scaleM.get()
        imgui.GetIO().FontGlobalScale = 1.0 -- baked at the exact factor: crisp
    else
        -- Soft fallback rather than a dead gauge: scale the existing bake.
        fontRebuildDisabled = true
        if fontBakedFactor then
            imgui.GetIO().FontGlobalScale = scaleM.get() / fontBakedFactor
        end
        print(("[%s] font atlas rebuild failed, fell back to FontGlobalScale: %s")
            :format(shortName:upper(), tostring(err)))
    end
end

-- Set from the settings slider; consumed by the OnFrame callback.
uiScaleDirty = false
function commitUIScale()
    scaleM.recompute(Settings.uiScale[0])
    rebuildFontAtlas()
    pcall(function() require('akacross.style').apply(ACCENT, ACCENT_DIM) end)
    if windows then windows:buildSizes() end
end

imgui.OnInitialize(function()
    imgui.GetIO().IniFilename = nil

    --[[
        Seed the scale, fold in the OS DPI, THEN record what the atlas is about
        to bake at. The order is the whole point.

        This used to record fontBakedFactor before setDpi and then set
        FontGlobalScale = get()/baked = DPI, on the theory (autobind's, where it
        holds) that the atlas was baked at the pre-DPI factor so DPI could be a
        multiplier instead of a re-bake. It does not hold here: the bake happens
        below through scaleM.font(), which reads the factor AFTER the DPI fold.
        DPI therefore landed twice - in the baked pixel size and again in
        FontGlobalScale - and every glyph came up DPI-times too large at boot.

        Invisible at 100% display scaling, and it healed on the first Apply,
        because rebuildFontAtlas gets it right: bake at the current factor,
        FontGlobalScale = 1. Worse here than in fastmap, though - this mod's
        Apply button only appears when the pending value DIFFERS, so there was
        no way to trigger the correction without changing the scale and
        changing it back.
    ]]
    scaleM.recompute(Settings.uiScale[0])
    local okDpi, d = pcall(function() return imgui.GetDpiScale() end)
    scaleM.setDpi(okDpi and d or 1.0)
    fontBakedFactor = scaleM.get()
    -- Explicit, not inherited: mimgui's own init sets FontGlobalScale to the
    -- DPI scale under scaling modes 1 and 2 (lib/mimgui/init.lua:103). Leaving
    -- that in place is what made the double-apply possible in the first place.
    imgui.GetIO().FontGlobalScale = 1.0

    for _, path in ipairs(fontPaths) do
        if doesFileExist(path) then fontDefaultPath = path break end
    end
    if not fontDefaultPath then
        print(("[%s] no usable font found; the speedometer will not draw"):format(shortName:upper()))
        return
    end
    fontData.x2large.size[0] = scaleM.font(fontData.x2large.base)
    fontData.x2large.ptr =
        imgui.GetIO().Fonts:AddFontFromFileTTF(fontDefaultPath, fontData.x2large.size[0])
    fontData.speedo.size[0] = speedoFontPx()
    fontData.speedo.ptr =
        imgui.GetIO().Fonts:AddFontFromFileTTF(fontDefaultPath, fontData.speedo.size[0])

    -- shared theme; every metric in it is scaled, so commitUIScale re-applies it
    require('akacross.style').apply(ACCENT, ACCENT_DIM)
end)

local mousePos = imgui.ImVec2(0, 0)
local noBackground = imgui.ImVec4(0, 0, 0, 0)

windows = windowM.new{
    screenRes = screenRes,
    mousePos = mousePos,
    -- The registry's own bar with one option changed - see TITLEBAR_FILL above.
    -- Overlays (the speedometer) never reach this: they carry NoTitleBar of
    -- their own and the registry skips the hook for them.
    onTitleBar = function(name, title)
        local e = windows and windows:get(name)
        if not e then return end
        local h = e.titlebarHeight and e.titlebarHeight[0]
        require('akacross.style').titleBar{
            title = title,
            color = TITLEBAR_FILL,
            -- the number the drag zone uses, so what you can see and what you
            -- can grab stay one rectangle
            scaledHeight = (h and h > 0) and h or nil,
            onClose = function() e.open[0] = false end,
        }
    end,
}

windows:add('Speedometer', {
    open = Windows.states.Speedometer,
    conditions = function() return owns('speedo.render') and speedoM.shouldRender() end,
    pos = Windows.positions.Speedometer,
    pivot = Speedo.Pivot,
    borderSize = Speedo.BorderSize,
    dragging = new.bool(true),
    titlebarHeight = new.int(-1),
    overlay = new.bool(true),
    allowCursor = new.bool(false),
    sizer = function(size) size.x, size.y = speedoM.windowSize() end,
    style = function(p)
        p:color(imgui.Col.WindowBg, Speedo.ShowBackground[0] and Speedo.BackgroundColor or noBackground)
        p:color(imgui.Col.Border, Speedo.ShowBorder[0] and Speedo.BorderColor or noBackground)
        p:varFloat(imgui.StyleVar.WindowBorderSize, Speedo.ShowBorder[0] and Speedo.BorderSize[0] or 0)
        p:varFloat(imgui.StyleVar.WindowRounding, Speedo.Rounding[0])
        p:varVec2(imgui.StyleVar.WindowPadding, Speedo.Padding)
    end,
    draw = function() speedoM.renderSpeedo() end,
})

-- Settings. A real titled window, unlike the overlay: NoResize because the
-- size is driven by content, and titlebarHeight bounds the drag zone so a
-- slider drag never moves the window instead of moving the slider.
-- Tabbed and explicitly sized, for the same reason fastmap's is: as one
-- auto-resizing column this panel was ~700px tall and would run off a smaller
-- screen with the footer buttons unreachable.
--
-- The height is the TALLEST tab's, measured rather than guessed: Transmission
-- runs eleven rows under two headings and at 520 its last slider sat under the
-- fold behind a scrollbar. Nothing scrolls at 540. The shorter tabs carry dead
-- space below their last row, which is what a fixed-size tabbed window costs;
-- the alternative was one thirteen-row Speedometer tab mixing the readout, the
-- geometry and six colour pickers, and that is the crowding this pass removes.
local SETTINGS_DESIGN = {w = 720, h = 540}
local settingsBody = imgui.ImVec2(0, 0)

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
    local taken = claimsM and claimsM.deferring('gearbox.control') or nil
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

--- Height for a tab body: measured, never guessed. GetContentRegionAvail is
--- already past the title and tab bar inside a tab item, so the only thing to
--- reserve is one button row plus the padding under it.
local function bodySize()
    local avail = imgui.GetContentRegionAvail()
    local st = imgui.GetStyle()
    local footer = imgui.GetFrameHeightWithSpacing() + st.ItemSpacing.y + st.WindowPadding.y
    settingsBody.x = 0
    settingsBody.y = math.max(avail.y - footer, scaleM.i(120))
    return settingsBody
end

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
    allowCursor = new.bool(true),
    sizer = function(size)
        size.x = scaleM.i(SETTINGS_DESIGN.w)
        size.y = scaleM.i(SETTINGS_DESIGN.h)
        scaleM.clampToScreen(size, 0.92)
    end,
    draw = function()
        styleM.card(CARD)

        if imgui.BeginTabBar("##drvTabs") then
            if imgui.BeginTabItem("Transmission") then
                if imgui.BeginChild("##drvGbxBody", bodySize(), false) then
                    settingsM.renderTransmission()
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
                    keybindsM.render(Keybinds, KEYBIND_ROWS)
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Interface") then
                if imgui.BeginChild("##drvUiBody", bodySize(), false) then
                    settingsM.renderInterface()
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
            formattedAddChatMessage("Settings saved.", clr_REALGREEN)
        end
        imgui.SameLine()
        if imgui.Button("Reset to defaults") then
            cfg:reset()
            -- cjc cannot reset the binds: the clear hook emptied them before it
            -- captured its defaults, so its "default" is no keys at all. Reset
            -- would therefore be a way to permanently unbind everything.
            restoreDefaultKeybinds()
            keybindsM.cancel()   -- an armed rebind now points at a stale chord
            settingsM.resync()
            uiScaleDirty = true
            windows:buildSizes()
            formattedAddChatMessage("Settings reset to defaults.", clr_YELLOW)
        end
        imgui.SameLine()
        if imgui.Button("Close") then Windows.states.Settings[0] = false end
    end,
})

settingsM.setSizeCallback(function() windows:buildSizes() end)
-- Flag only: the commit re-bakes the font atlas (D3D work) and must run on the
-- render thread, so the OnFrame callback picks this up.
settingsM.setScaleCallback(function() uiScaleDirty = true end)

windows:buildSizes()
scaleM.onRebuild(function() windows:buildSizes() end)

-- THREE arguments: imgui.OnFrame(cond, beforeFrame, draw).
--
-- The atlas rebuild MUST go in the before-frame hook, which runs on the render
-- thread BEFORE NewFrame. Doing it from the draw callback tears the font out
-- from under the frame ImGui is already building and faults inside
-- cimguidx9.dll (observed 2026-08-09: ACCESS_VIOLATION at cimguidx9.dll+0xD3D0
-- the moment the UI scale slider moved).
local mainFrame = imgui.OnFrame(function() return not terminating end,
function()
    if uiScaleDirty then
        uiScaleDirty = false
        commitUIScale()
    end
end,
function(player)
    -- Do NOT touch player.HideCursor / .LockPlayer here. attach() below hands
    -- both fields to akacross.cursor, which rewrites them every update from the
    -- live consumer set. Setting HideCursor in the render callback overwrites
    -- that decision every frame, so the pointer never appears no matter what
    -- any window asks for - which is exactly what happened on the first launch.
    mousePos.x, mousePos.y = getCursorPos()
    windows:render()
end)

cursorM.setup{guards = {spawned = false}}
cursorM.attach(mainFrame)
windows:attachCursor(cursorM, scriptName)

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

-- Longest chord first, so Alt+G cannot be shadowed by a bare-G bind.
local bindOrder = {}
for name in pairs(Keybinds) do bindOrder[#bindOrder + 1] = name end
table.sort(bindOrder, function(a, b) return #Keybinds[a].Keys > #Keybinds[b].Keys end)

local BIND_DEBOUNCE = 0.1
local lastFired = {}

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
    -- Escape closes the top menu instead of opening the game's pause screen.
    if windowM.escapeKey(msg, wparam, lparam) then return end

    -- WM_KEYDOWN / WM_SYSKEYDOWN only: KEYUP would bind on release, and CHAR
    -- gives a character rather than a key.
    if msg == 256 or msg == 260 then
        -- Never steal keys destined for chat or a dialog, even mid-rebind: the
        -- capture consumes the message, so arming a rebind and then typing
        -- would swallow the user's text.
        if not checkChatDialogScoreboardConsolePause(true, true, false, true, false) then
            return
        end
        if keybindsM.isCapturing() and keybindsM.captureKey(wparam) then
            consumeWindowMessage(true, false)
        end
    end
end

local function pollKeybinds()
    -- A rebind in progress must not also fire the bind being rebound - and with
    -- a gearbox that means not shifting through the box while picking a key.
    if keybindsM.isCapturing() then return end
    if not owns('gearbox.control') then return end

    -- All five guards: typing in chat, a dialog, the scoreboard, the SAMPFUNCS
    -- console and the pause menu all mean the keypress belongs to something
    -- else. Without this, writing a message containing Z or X shifts gears.
    -- Same predicate autobind's keybind loop used.
    if not checkChatDialogScoreboardConsolePause(true, true, true, true, true) then
        return
    end
    local now = os.clock()
    for _, name in ipairs(bindOrder) do
        local bind = Keybinds[name]
        if bind.Toggle[0] and #bind.Keys > 0 and #bind.Types > 0 and keycheck(bind) then
            if not lastFired[name] or (now - lastFired[name]) >= BIND_DEBOUNCE then
                local fn = keyFunctions[name]
                if fn then
                    local ok, err = pcall(fn)
                    if not ok then
                        print(("[%s] bind %s error: %s"):format(shortName:upper(), name, tostring(err)))
                    end
                end
                lastFired[name] = now
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------
function main()
    if not isSampLoaded() then return end
    while not isSampAvailable() do wait(100) end

    if claimsM then claimsM.refresh() end

    -- /manual and /speedo are ours now: autobind stopped registering them when
    -- gearbox/speedo were deleted from it. sampRegisterChatCommand does not
    -- arbitrate - a second registration silently shadows the first - so these
    -- may only be claimed once no other script is registering them.
    sampRegisterChatCommand("driving", function()
        Windows.states.Settings[0] = not Windows.states.Settings[0]
    end)
    sampRegisterChatCommand("manual", function()
        -- setEnabled, not a raw flag flip: disabling has to hand the driven
        -- vehicle its own handling block back.
        local enabled = gearboxM.setEnabled(not Gearbox.Enable[0])
        formattedAddChatMessage(("Manual transmission: {%06x}%s"):format(
            enabled and clr_REALGREEN or clr_RED, enabled and "on" or "off"))
    end)
    sampRegisterChatCommand("speedo", function()
        Speedo.Enable[0] = not Speedo.Enable[0]
        formattedAddChatMessage(("Speedometer: {%06x}%s"):format(
            Speedo.Enable[0] and clr_REALGREEN or clr_RED, Speedo.Enable[0] and "on" or "off"))
    end)
    print(("[%s] ready - /driving, /manual, /speedo"):format(shortName:upper()))

    while true do
        wait(0)
        pollKeybinds()
        -- enforce() is what actually holds the selected gear; without the claim
        -- two scripts would fight over the same handling pointer.
        if owns('gearbox.control') then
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
        pcall(function() gearboxM.shutdown() end)
        pcall(function() cfg:save() end)
        if claimsM then pcall(claimsM.shutdown) end
    end
end

-- A superseding or superseded script appearing/leaving changes who owns what.
function onScriptLoad() if claimsM then claimsM.refresh() end end
