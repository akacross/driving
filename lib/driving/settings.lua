--[[
    driving.settings - the settings window for the driving mod.

    Carries over autobind's Driving tab (autobind/ui/menus.lua
    renderDrivingSettings) with the same controls, ranges and tooltips, so a
    user moving to this mod finds the same knobs in the same order.

    Deliberately does NOT depend on autobind/ui/{style,widgets}. Those pull in
    the font atlas, the icon set and autobind's colour tables - a lot of weight
    for what this needs, which is checkboxes, sliders and a colour picker.
    editColor is the one helper worth having and it is twenty lines, so it
    lives here rather than dragging ui.style across.

    Gearbox and Speedo are read as globals at call time, same as the other
    driving modules; the entry owns them.
]]

local M = { _VERSION = '0.2.0' }

local imgui = require('mimgui')
local scaleM = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style = require('akacross.style')
local ifaceM = require('akacross.interface')  -- the Interface tab, shared with fastmap
local gearboxM = require('driving.gearbox')

local new = imgui.new

-- Colour picker. ImGui edits a float[4]; the config holds an ImVec4, so the
-- buffer is synced in before the widget and back out only when it reports a
-- change. Same shape as autobind's ui.style.editColor.
local function editColor(label, buffer, colorVec, displayLabel, useAlpha)
    local changed = false
    buffer[0], buffer[1], buffer[2] = colorVec.x, colorVec.y, colorVec.z
    if useAlpha then buffer[3] = colorVec.w end

    local flags = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel
        + (useAlpha and imgui.ColorEditFlags.AlphaBar or 0)
    local fn = useAlpha and imgui.ColorEdit4 or imgui.ColorEdit3
    if fn(label .. displayLabel, buffer, flags) then
        colorVec.x, colorVec.y, colorVec.z = buffer[0], buffer[1], buffer[2]
        if useAlpha then colorVec.w = buffer[3] end
        changed = true
    end
    imgui.SameLine()
    imgui.Text(displayLabel)
    return changed
end

-- One buffer per colour, allocated once. Allocating inside the render loop
-- would churn a cdata object every frame the window is open.
local buffers
local function ensureBuffers()
    if buffers then return end
    buffers = {
        background = new.float[4](0, 0, 0, 0),
        border     = new.float[4](0, 0, 0, 0),
        accent     = new.float[4](0, 0, 0, 0),
        needle     = new.float[4](0, 0, 0, 0),
        redline    = new.float[4](0, 0, 0, 0),
        text       = new.float[4](0, 0, 0, 0),
    }
end

-- Set by the entry so the size slider can re-run the window sizer.
local onSizeChanged = function() end
function M.setSizeCallback(fn) onSizeChanged = fn or function() end end

-- Set by the entry. A UI-scale change re-bakes the font atlas, which is D3D
-- work and must happen on the render thread, so this only raises a flag - the
-- entry's OnFrame does the actual commit.
local onScaleChanged = function() end
function M.setScaleCallback(fn) onScaleChanged = fn or function() end end

--- Re-read the pending UI scale from the config. The entry calls this after a
--- reset, which rewrites Settings.uiScale underneath us; without it the slider
--- would keep showing the pre-reset value and offer to "Apply" it back.
function M.resync()
    ifaceM.resync(Settings.uiScale)
end

local function checkbox(label, id, cdata, tooltip)
    imgui.Checkbox(("%s %s##%s"):format(label, cdata[0] and "On" or "Off", id), cdata)
    if tooltip then imgui_funcs.CustomTooltip(tooltip) end
end

local function seed()
    ensureBuffers()
end

--- Transmission + the rev-needle shaping that feeds the gauge.
function M.renderTransmission()
    seed()
    style.section("Manual Transmission")

    -- Through setEnabled, not a raw checkbox on the cdata: turning it off has
    -- to hand the vehicle its own handling block back, not just clear a flag.
    local manualOn = Gearbox.Enable[0]
    if imgui.Checkbox(("Enable %s##GearboxEnable"):format(manualOn and "On" or "Off"), Gearbox.Enable) then
        Gearbox.Enable[0] = manualOn -- let setEnabled own the transition
        gearboxM.setEnabled(not manualOn)
    end
    imgui_funcs.CustomTooltip("Take the gearbox off automatic. Shift with the Gear Up / Gear Down binds.")

    imgui.SameLine()
    checkbox("Bikes", "GearboxBikes", Gearbox.Bikes,
        "Shift bikes and quads too. Helicopters, planes and boats always stay automatic.")
    imgui.SameLine()
    checkbox("Auto Clutch", "GearboxAutoClutch", Gearbox.AutoClutch,
        "Cut drive briefly on every shift, so a gear change costs you a moment of drive like a real one.")
    imgui.SameLine()
    checkbox("Shift Kick", "GearboxShiftKick", Gearbox.ShiftKick,
        "Nod the body on a gear change.\nThe game normally fires this off its ENGINE SOUND loop, which keeps firing while you hold a gear on the limiter - that is the bucking. Manual mode takes it over and nods once, when you actually shift.")
    imgui.SameLine()
    checkbox("Quiet Limiter", "GearboxQuietLimiter", Gearbox.QuietLimiter,
        "Stop the engine sound inventing gear changes while you sit on the limiter.")

    checkbox("Realistic Reverse", "GearboxReverse", Gearbox.RealisticReverse,
        "You must select R to back up.\nWith this off, holding the brake at a standstill reverses you the way the stock game does.")
    imgui.SameLine()
    checkbox("Shift Messages", "GearboxMessages", Gearbox.ShiftMessages,
        "Echo every gear change to chat.\nThis fires on EVERY shift, so it fills the chat log while you drive.")
    imgui.SameLine()
    checkbox("Block Over-Rev", "GearboxOverRev", Gearbox.BlockOverRev,
        "Refuse a downshift that would send the engine past its limiter, the way a real sequential box locks the gate out.")
    style.labelled("Shift cut")
    imgui.SliderFloat("##GearboxShiftCut", Gearbox.ShiftCut, 0.0, 0.5, "%.2fs")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How long drive is cut for on each shift (auto clutch).")
    style.labelled("Reverse below")
    imgui.SliderFloat("##GearboxReverseSpeed", Gearbox.ReverseMaxSpeed, 0.0, 40.0, "%.0f km/h")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Fastest you can be going and still drop it into reverse.")
    style.labelled("Over-rev allowed")
    imgui.SliderFloat("##GearboxOverRevLimit", Gearbox.OverRevLimit, 1.0, 1.5, "%.2fx")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How far past the limiter a downshift may land before it is refused. 1.00 blocks anything over the redline.")
    style.section("Rev Needle")
    style.labelled("Idle")
    imgui.SliderFloat("##GearboxIdle", Gearbox.IdleRpm, 0.0, 0.5, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Where the needle rests with the engine running, as a fraction of the redline.")
    style.labelled("Smoothing")
    imgui.SliderFloat("##GearboxSmoothing", Gearbox.RevSmoothing, 0.02, 1.0, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How fast the needle chases the real value. 1.00 is instant and twitchy.")
    style.labelled("Free rev ceiling")
    imgui.SliderFloat("##GearboxFreeRev", Gearbox.FreeRevCeiling, 0.3, 0.99, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How high the revs climb on the throttle in neutral or with the clutch in. Kept under the redline so blipping never sets the shift lights off.")
    style.labelled("Shift up at")
    imgui.SliderFloat("##GearboxShiftUpAt", Gearbox.ShiftUpAt, 0.5, 1.0, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Revs at which the gauge lights the shift arrow and the gear block asks for the next gear.")
end

--- The gauge: what it shows and how big it is. The colours are
--- renderAppearance below.
function M.renderSpeedo()
    seed()
    style.section("Speedometer")
    checkbox("Enable", "SpeedoEnable", Speedo.Enable, "Show the speedometer overlay.")
    imgui.SameLine()
    checkbox("Only While Driving", "SpeedoDriving", Speedo.OnlyWhenDriving,
        "Hide the gauge whenever you are not at a wheel.")
    imgui.SameLine()
    checkbox("Gear Block", "SpeedoGear", Speedo.ShowGear, "Show the selected gear.")

    checkbox("Rev Scale", "SpeedoScale", Speedo.ShowRpmScale, "Draw the rev arc and its ticks.")
    imgui.SameLine()
    checkbox("Shift Lights", "SpeedoShiftLight", Speedo.ShowShiftLight,
        "Light the upshift arrow as the revs approach the shift point.")
    imgui.ComboStr("##SpeedoUnits", Speedo.Units, "KM/H\0MPH\0\0")
    imgui_funcs.CustomTooltip("Units on the readout.")
    style.labelled("Speed scale")
    imgui.SliderFloat("##SpeedoFactor", Speedo.SpeedFactor, 2.0, 8.0, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Displayed speed = raw speed x this. 3.60 is exact km/h; 4.80 is what SA speedometers have always shown.")

    -- the gauge is sized from this, so the window has to be remeasured
    style.labelled("Size")
    if imgui.SliderFloat("##SpeedoSize", Speedo.Size, 180, 700, "%.0f px") then
        onSizeChanged()
    end
    style.endLabelled()
    imgui_funcs.CustomTooltip("Gauge width in design pixels, before UI scale.")
    style.labelled("Redline at")
    imgui.SliderFloat("##SpeedoRedline", Speedo.Redline, 0.40, 0.99, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Fraction of the sweep painted red.")
end

--[[
    How the gauge LOOKS, split off the Speedometer tab (0.2.0).

    One panel used to carry both what the gauge shows and every colour in it,
    and at the window's design height the last two colour rows were below the
    fold - the redline and text pickers could only be reached by scrolling a
    tab that gave no sign it scrolled. They are also two genuinely different
    jobs: the tab above decides what the instrument reads, this one decides how
    it is painted, and nothing here changes a number.

    Rounding comes with them rather than staying above: it is the corner radius
    of the gauge's own background plate, which is only meaningful next to the
    background and border it rounds.
]]
function M.renderAppearance()
    seed()
    style.section("Plate")
    style.labelled("Rounding")
    imgui.SliderFloat("##SpeedoRounding", Speedo.Rounding, 0.0, 24.0, "%.0f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Corner radius of the gauge's background plate.")
    checkbox("Background", "SpeedoBg", Speedo.ShowBackground)
    imgui.SameLine()
    editColor('##SpeedoBgClr', buffers.background, Speedo.BackgroundColor, "Background", true)
    checkbox("Border", "SpeedoBorder", Speedo.ShowBorder)
    imgui.SameLine()
    editColor('##SpeedoBorderClr', buffers.border, Speedo.BorderColor, "Border", true)
    style.labelled("Border size")
    imgui.SliderFloat("##SpeedoBorderSize", Speedo.BorderSize, 0.0, 8.0, "%.1f")
    style.endLabelled()

    style.section("Dial")
    editColor('##SpeedoAccentClr', buffers.accent, Speedo.AccentColor, "Accent", true)
    imgui.SameLine()
    editColor('##SpeedoNeedleClr', buffers.needle, Speedo.NeedleColor, "Needle", true)
    editColor('##SpeedoRedlineClr', buffers.redline, Speedo.RedlineColor, "Redline", true)
    imgui.SameLine()
    editColor('##SpeedoTextClr', buffers.text, Speedo.TextColor, "Text", true)
end

--- Scaling. The tab itself is akacross.interface, shared with fastmap so the
--- two mods cannot drift apart again; everything below is the driving-specific
--- data it renders.
function M.renderInterface()
    ensureBuffers()
    ifaceM.render{
        uiScale = Settings.uiScale,
        onApply = onScaleChanged,
        scaleTooltip =
            "Size of this mod's windows, on top of the automatic resolution scaling.\n" ..
            "1.00 is auto only - already larger than design size on a display above 1080p.\n" ..
            "The speedometer has its own scale below and does not follow this.",
        overlays = {
            {
                label = "Speedo scale", id = "SpeedoScale", cdata = Speedo.Scale,
                min = 0.5, max = 2.5,
                -- Geometry is live: it costs one window measurement. The gauge
                -- also has its own baked font face, so the re-bake goes on the
                -- drag-end commit rather than every frame of the drag.
                onChange = function() onSizeChanged() end,
                onCommit = function() onScaleChanged() end,
                tooltip = "Size of the speedometer only. Independent of the UI scale above, because a readable menu and a readable instrument are rarely the same size.",
            },
        },
        factors = {
            {label = "Windows", value = function() return scaleM.get() end},
            {label = "Gauge",   value = function() return Speedo.Scale[0] * scaleM.auto() end},
        },
        notes = {
            "The UI scale moves this mod's windows only. The gauge follows",
            "the display size and its own scale.",
        },
    }
end

return M
