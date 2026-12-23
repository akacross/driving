-- SPDX-License-Identifier: GPL-3.0-or-later
script_name("driving")
script_description("Manual sequential transmission and an NFS-style speedometer overlay.")
script_version("0.1.19")
script_authors("akacross")
script_url("https://github.com/akacross/driving")

-- Profiler first (akacross.perf): it has to see every wait() and event handler
-- this script registers. Inert until /perf turns it on for every mod at once.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end

--[[
    driving - manual transmission + speedometer. One mod, because speedo needs
    gearbox's drivetrain telemetry (gear, rpm, clutch, inVehicle).
    `supersedes = {'autobind'}` (akacross.claims) quiets autobind's copies while
    this runs and hands them back on unload. See docs/EXTRACTION.md.
]]

local thisScriptRef = thisScript()
local scriptName    = thisScriptRef.name
local scriptVersion = thisScriptRef.version
local shortName     = "drv"
local MOD_ID        = 'driving'
local REPO_URL      = 'https://updates.akacross.com/akacross/driving'
local RELEASE_REF   = 'v' .. scriptVersion

-- Exit gate: set in onScriptTerminate so the draw callback stops before the D3D
-- teardown (docs/CRASH_ANALYSIS.md step 0).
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

-- ---------------------------------------------------------------------------
-- Bootstrap (BOOT-2/3): the same bytes in every mod - only the identity locals
-- (MOD_ID, REPO_URL, RELEASE_REF) and DEPENDENCIES above it differ. All it can
-- leave to the shared runtime is deps.boot (sync this release's manifest,
-- repair, load); what stays here fetches lib/akacross/deps.lua itself when it
-- is missing or too old to boot. Natives only: it repairs what it would import.
-- lib/akacross/test/entry_check.lua fails any entry whose copy has drifted.
-- ---------------------------------------------------------------------------
local function bootstrapDeps()
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then return false end
    local wd = getWorkingDirectory()
    local path = wd .. '\\lib\\akacross\\deps.lua'
    local f = io.open(path, 'rb')
    local text = f and f:read('*a') or ''
    if f then f:close() end
    if text:find('function deps.boot', 1, true) then return false end

    -- this release's manifest, for THIS version only: it names deps.lua's URL
    -- (the shared runtime's tag the release was built with)
    local function manifestAt(file)
        local h = io.open(file, 'rb')
        local chunk = h and loadstring(h:read('*a') or '')
        if h then h:close() end
        if not chunk then return nil end
        local ok, m = pcall(setfenv(chunk, {}))
        return ok and type(m) == 'table' and m.version == scriptVersion and type(m.files) == 'table' and m or nil
    end
    -- download, prove it, install, reload
    local function fetch(url, target, proven)
        local staging = target .. '.new'
        createDirectory(target:match('^(.*)\\'))
        os.remove(staging)
        downloadUrlToFile(url, staging, function(_, status)
            if status ~= 6 then return end
            lua_thread.create(function()
                wait(750)   -- status 6 fires before the handle closes
                if not proven(staging) then os.remove(staging) return end
                os.remove(target)
                if not os.rename(staging, target) then
                    -- Wine/Windows: rename fails while any handle is open
                    local src = io.open(staging, 'rb')
                    local dst = src and io.open(target, 'wb')
                    if dst then dst:write(src:read('*a')); dst:close() end
                    if src then src:close() end
                    os.remove(staging)
                end
                thisScriptRef:reload()
            end)
        end)
    end

    local say = '[' .. shortName:upper() .. '] lib/akacross/deps.lua is ' .. (#text > 0 and 'too old' or 'missing')
    local manifestPath = wd .. '\\lib\\' .. MOD_ID .. '\\manifest.lua'
    local m = manifestAt(manifestPath)
    if not m then
        print(say .. " - fetching this release's manifest to find it")
        fetch(REPO_URL .. '/-/raw/' .. RELEASE_REF .. '/lib/' .. MOD_ID .. '/manifest.lua', manifestPath, manifestAt)
        return true
    end
    local spec = m.files['akacross/deps.lua']
    local url = type(spec) == 'table' and type(spec.url) == 'string' and spec.url:find('^https://') and spec.url
    if not url then return false end
    if #text > 0 then
        -- an old copy is replaced at most once per version: a tag still
        -- serving it must not be refetched every launch
        local marker = wd .. '\\config\\' .. MOD_ID .. '\\.depsboot'
        local mf = io.open(marker, 'rb')
        local seen = mf and mf:read('*a')
        if mf then mf:close() end
        if seen == scriptVersion then return false end
        createDirectory(wd .. '\\config\\' .. MOD_ID)
        mf = io.open(marker, 'wb')
        if mf then mf:write(scriptVersion); mf:close() end
    end
    print(say .. ' - fetching it, then repairing the rest')
    fetch(url, path, function(file) return loadfile(file) ~= nil end)
    return true
end
-- 64-bit (ReSAMP's MoonLoader): the releases it would fetch are 32-bit, and deps.lua is
-- installed in lib64. bootstrapDeps itself stays the shared copy (entry_check).
if not (jit and jit.arch == 'x64') and bootstrapDeps() then
    function main() wait(-1) end
    return
end

-- deps.boot: sync against this release's manifest (fetched once when absent),
-- repair what is missing, then load DEPENDENCIES in order. `repairing` means a
-- download is under way and the script reloads when it lands, so this
-- instance parks; a failed load has printed what is missing and installed a
-- main() that repeats it in chat - a module cannot end the chunk that called it.
local okDeps, deps = pcall(require, 'akacross.deps')
if not (okDeps and type(deps) == 'table' and deps.boot) then
    print('[' .. shortName:upper() .. '] cannot start - lib/akacross/deps.lua is unavailable')
    return
end
local modules, depReport, repairing = deps.boot{
    mod = MOD_ID, repo = REPO_URL, ref = RELEASE_REF, version = scriptVersion,
    label = shortName:upper(), script = thisScriptRef, dependencies = DEPENDENCIES,
}
if repairing then
    function main() wait(-1) end
    return
end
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

-- akacross.log: errors and warnings to moonloader.log, info and up to
-- logs\akacross.log.
local logM = modules.logM
local cmdM = modules.cmdM
local log = logM.setup{name = scriptName}

local new = imgui.new

-- akacross.style's theme, given this mod's accent pair: ACCENT for live marks
-- (checks, grabs, headings), ACCENT_DIM for large resting fills. {r,g,b} floats:
-- a hex integer is ignored and the shared purple comes back.
local ACCENT = {0x3A / 255, 0xCF / 255, 0xDE / 255}          -- autofps cyan #3ACFDE
local ACCENT_DIM = {0x1C / 255, 0x6E / 255, 0x78 / 255}      -- the resting fill, #1C6E78

-- akacross.functions setfenv()s its globals onto the module table; this call
-- publishes them (keycheck, PressTypes, ...) into _G. Without it the keybind
-- poll dies on the first press.
require('akacross.functions').install_globals()

setChatTag(scriptName)

-- ---------------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------------
-- Globals: the modules read these at call time.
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
    IdleWobble = new.float[1](0.012),
    FreeRevCeiling = new.float[1](0.75),
    ShiftUpAt = new.float[1](0.90),
    RevSmoothing = new.float[1](0.25)
}

Speedo = {
    Enable = new.bool(false),
    Units = new.int(0),
    SpeedFactor = new.float[1](4.80),
    Size = new.float[1](320.0),        -- gauge width in design px
    -- independent of Settings.uiScale: the gauge follows the resolution factor
    -- and this only
    Scale = new.float[1](1.0),
    Redline = new.float[1](0.86),
    ShowGear = new.bool(true),
    ShowRpmScale = new.bool(true),
    ShowShiftLight = new.bool(true),
    OnlyWhenDriving = new.bool(true),
    -- redraw at the monitor's refresh rate instead of 60 Hz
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
    -- not persisted open; one command away
        Settings = new.bool(false),
    },
}

-- uiScale multiplies the automatic resolution factor (akacross.scale); 1.0 is
-- "auto only".
Settings = {
    uiScale = new.float[1](1.0),
}

Keybinds = {
    GearUp = {Toggle = new.bool(true), Keys = {VK_Z}, Types = {'KeyPressed'}},
    GearDown = {Toggle = new.bool(true), Keys = {VK_X}, Types = {'KeyPressed'}},
    -- KeyDown re-fires while held: the clutch is a hold control (gearbox.holdClutch)
    Clutch = {Toggle = new.bool(true), Keys = {VK_LCONTROL}, Types = {'KeyDown'}},
    ManualGearbox = {Toggle = new.bool(true), Keys = {VK_MENU, VK_G}, Types = {'KeyDown', 'KeyPressed'}},
    Speedometer = {Toggle = new.bool(true), Keys = {VK_MENU, VK_H}, Types = {'KeyDown', 'KeyPressed'}}
}

-- `trigger` is the Type the chord's last key gets: KeyPressed fires once per
-- press (one gear per press), KeyDown every held frame (the clutch hold). It
-- travels with the row, so rebinding keeps the behaviour.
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
-- Copies the user's gearbox/speedo settings from autobind on first run. Copy,
-- never move: autobind still reads its own. Writes only files that don't exist,
-- so it is idempotent and never clobbers settings changed here.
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

-- register() must see the defaults: cjc snapshots them for reset on first load.
-- The release (akacross.updater): check, offer, /driving update, the update
-- window and notice. State in config/driving/update.json.

local release = updaterM.release{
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
        -- Lists replace rather than merge, and only the binds the file restores
        -- are cleared: a bind newer than the file keeps its shipped keys.
        clear = hotkeysM.clearSaved,
    })

-- after open() creates config/driving/, before load() reads the copied file
migrateFromAutobind()
release:register(cfg)   -- config/driving/update.json
cfg:load()
cfg:autosave{quiet = 2000}

-- A file in which every bind is empty (the first build's clear hook wrote one)
-- gets the shipped chords back; see akacross.hotkeys.
bindSet:repair(cfg, 'keybinds')

-- The settings window is never restored open (the states table is persisted
-- whole for the speedometer's toggle).
Windows.states.Settings[0] = false

-- ---------------------------------------------------------------------------
-- Ownership
-- ---------------------------------------------------------------------------
-- Claimed before anything is driven, so autobind's copy stands down on its next
-- check. Refreshed by the main loop, handed back on unload.
local claimSet = claimsM.join{script = scriptName, supersedes = {'autobind'},
    claims = {'gearbox.control', 'speedo.render'}, log = log}

-- ---------------------------------------------------------------------------
-- Fonts
-- ---------------------------------------------------------------------------
-- x2large is UI text and follows the UI scale; the gauge's faces have its own
-- Scale over the resolution factor and are baked at the factor they are drawn
-- at. speedo is baked for the 44px speed digits (the 31px gear shrinks from it
-- cleanly); speedoSmall for the 11px labels and the 10px badge, which a 44px
-- face shrunk 4-5x without mipmaps renders thin and jagged. Each .ptr is nil
-- until OnInitialize, so speedo guards on them.
local SPEEDO_GLYPH_PX = 44.0
local SPEEDO_SMALL_PX = 11.0

--- The gauge's factor: resolution times the user's gauge scale, not
--- scaleM.get() (matches speedo.windowSize()).
local function gaugeFactor()
    return Speedo.Scale[0] * scaleM.auto()
end

--- Bake size for the gauge face, clamped: an unclamped atlas at 2.5x on 4K
--- (~220px) costs more than the sharpness is worth.
local function speedoFontPx()
    return math.min(SPEEDO_GLYPH_PX * gaugeFactor(), 120.0)
end

local function speedoSmallFontPx()
    return math.min(SPEEDO_SMALL_PX * gaugeFactor(), 40.0)
end

-- akacross.app: the menu face with icons is Fonts[0], then x2large and the
-- gauge face, re-baked together on every scale commit. `fontData` stays the
-- global lib/driving/speedo.lua reads.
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
        {name = 'speedoSmall', size = speedoSmallFontPx},
    }},
}
local windows = app.windows
fontData = app.fonts

local noBackground = imgui.ImVec4(0, 0, 0, 0)

-- While the settings window is open or the layout is edited, the gauge shows
-- even when off or on foot (with the sample reading), so it can be placed.
-- Not when another copy owns it.
local function placingSpeedo()
    return Windows.states.Settings[0] or windowM.editing()
end

-- fastmap's overlay guard: up with chat or a dialog open, hidden behind the
-- scoreboard and the pause menu, with the chat display off and while F10 is down.
local function overlaysAllowed()
    return isSampAvailable()
        and checkChatDialogScoreboardConsolePause(false, false, true, false, true)
        and sampGetChatDisplayMode() > 0
        and not isKeyDown(VK_F10)
end

windows:add('Speedometer', {
    -- 60 Hz, or the monitor's rate with Match Refresh Rate (on 144 Hz a 60 Hz
    -- needle steps against the world); the overlay host holds it in between
    refresh = function() return Speedo.MatchRefresh[0] and windowM.displayHz() or 60 end,
    open = Windows.states.Speedometer,
    conditions = function()
        return claimSet:owns('speedo.render') and overlaysAllowed()
            and (speedoM.shouldRender() or placingSpeedo())
    end,
    pos = Windows.positions.Speedometer,
    pivot = Speedo.Pivot,
    borderSize = Speedo.BorderSize,
    -- Moved and resized only while the layout is edited, so a stray click while
    -- driving can't shove it; the wheel sets the Speedo scale.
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

-- Settings: NoResize (content-sized); titlebarHeight bounds the drag zone so a
-- slider drag never moves the window. Tabbed and fixed-size so it fits small
-- screens; the height is the tallest tab's (Keybinds), measured in moondev at
-- 1.00x.
local SETTINGS_DESIGN = {w = 720, h = 512}

-- ---------------------------------------------------------------------------
-- The status card
-- ---------------------------------------------------------------------------
-- Live status at the top: the gearbox has four ways of not engaging (off,
-- another script's claim, on foot, unsupported vehicle). Strings are cached on
-- the values that decide them; style.card calls these every frame.
local cardCache = {onFor = nil, on = '', rightFor = nil, right = '', statusFor = nil, status = ''}

local function cardTitle()
    local on = Gearbox.Enable[0]
    if cardCache.onFor ~= on then
        cardCache.onFor = on
        cardCache.on = on and 'MANUAL ON' or 'MANUAL OFF'
    end
    return cardCache.on
end

--- Gear and speed while driving; refreshed when either changes.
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

--- The most disabling reason wins.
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


--- Height for a tab body (akacross.style).
local bodySize = styleM.tabBodySize

-- Save / Reset to defaults / Close (akacross.style).
local settingsFooter = styleM.footer{
    save = function()
        cfg:save()
        notification.Notification(scriptName, "Settings saved.", "success", 5.0)
    end,
    reset = function()
        cfg:reset()
        bindSet:reset()   -- cjc cannot reset binds; the set restores its own
        settingsM.resync()
        app:requestScale()
        notification.Notification(scriptName, "Settings reset to defaults.", "warn", 6.0)
    end,
    close = function() Windows.states.Settings[0] = false end,
}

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
                if imgui.BeginChild("##drvGbxBody", bodySize()) then
                    settingsM.renderTransmission()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- Next to Transmission: the needle is shaped from the gearbox's revs.
            if imgui.BeginTabItem("Rev Needle") then
                if imgui.BeginChild("##drvRevBody", bodySize()) then
                    settingsM.renderRevNeedle()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Speedometer") then
                if imgui.BeginChild("##drvSpdBody", bodySize()) then
                    settingsM.renderSpeedo()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            -- Appearance sits next to Speedometer: they are set up together
            if imgui.BeginTabItem("Appearance") then
                if imgui.BeginChild("##drvLookBody", bodySize()) then
                    settingsM.renderAppearance()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Keybinds") then
                if imgui.BeginChild("##drvBindBody", bodySize()) then
                    bindSet:render()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Interface") then
                if imgui.BeginChild("##drvUiBody", bodySize()) then
                    settingsM.renderInterface()
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            if imgui.BeginTabItem("Updates") then
                if imgui.BeginChild("##drvUpdBody", bodySize()) then
                    updateUiM.tab(release)
                end
                imgui.EndChild()
                imgui.EndTabItem()
            end
            imgui.EndTabBar()
        end

        settingsFooter()
    end,
})

settingsM.setSizeCallback(function() windows:buildSizes() end)
-- Flag only: the atlas re-bake is D3D work for the render thread (OnFrame).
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

-- The shared poller sorts by chord length, so Alt+G is not shadowed by bare G.
-- Key capture: onWindowMessage sees each press once, with its virtual-key code,
-- before the game acts on it. Consumed while capturing, so binding Z doesn't
-- also shift up.
function onWindowMessage(msg, wparam, lparam)
    -- an armed rebind takes the key first (Escape cancels the rebind)
    if bindSet:message(msg, wparam, lparam) then return end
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


    -- sampRegisterChatCommand doesn't arbitrate (a second registration shadows
    -- the first): /manual and /speedo are claimed only when no other script has them.
    cmdM.register("driving", function(params)
        -- `/driving log [level|area]`: what driving shows in chat (akacross.log)
        local logArgs = params:match('^%s*[Ll][Oo][Gg]%f[%A]%s*(.-)%s*$')
        if logArgs then log.reply(logArgs, '/driving log') return end
        if release:command(params) then return end   -- /driving update
        Windows.states.Settings[0] = not Windows.states.Settings[0]
    end)
    cmdM.register("manual", function()
        -- setEnabled hands the driven vehicle its own handling block back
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
        -- enforce() holds the selected gear; the claim stops two scripts fighting
        -- over the handling pointer
        if claimSet:owns('gearbox.control') then
            gearboxM.enforce()
        end
    end
end

-- ---------------------------------------------------------------------------
-- Teardown
-- ---------------------------------------------------------------------------
-- gearbox parks our ffi buffer's address in the driven vehicle's handling
-- pointer: restoring it is mandatory, even on a crash-unload.
function onScriptTerminate(scr, quitGame)
    if scr == thisScriptRef then
        -- close the exit gate first: everything below can yield or fault
        terminating = true
        pcall(cmdM.release, quitGame)   -- our chat commands; none while the game quits
        pcall(function() gearboxM.shutdown() end)
        pcall(function() cfg:flush() end)   -- file I/O, safe on quit too
        claimSet:shutdown()
    end
end

-- A superseding or superseded script appearing/leaving changes who owns what.
function onScriptLoad() claimSet:loaded() end   -- another script came up: look now
