--[[
    driving.settings - the settings window. Doesn't depend on autobind's UI;
    akacross.ui provides the colour editor. Gearbox and Speedo are the entry's
    globals, read at call time.
]]

local M = { _VERSION = '0.2.6' }

local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style = require('akacross.style')
local ifaceM = require('akacross.interface')  -- the Interface tab, shared with fastmap
local uiM = require('akacross.ui')
local gearboxM = require('driving.gearbox')

local new = imgui.new

-- one buffer per colour, allocated once (not per frame)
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

-- Set by the entry. A UI-scale change re-bakes the font atlas on the render
-- thread, so this only raises a flag.
local onScaleChanged = function() end
function M.setScaleCallback(fn) onScaleChanged = fn or function() end end

--- Re-reads the pending UI scale after a reset rewrote Settings.uiScale, so the
--- slider doesn't offer to "Apply" the old value.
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

--- The manual gearbox. The rev-needle shaping it feeds is renderRevNeedle.
function M.renderTransmission()
    seed()
    style.section("Manual Transmission")

    -- through setEnabled: off hands the vehicle its own handling block back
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
end

-- How the gauge's needle is shaped from the gearbox's revs.
function M.renderRevNeedle()
    seed()
    style.section("Rev Needle")
    style.labelled("Idle")
    imgui.SliderFloat("##GearboxIdle", Gearbox.IdleRpm, 0.0, 0.5, "%.2f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Where the needle rests with the engine running, as a fraction of the redline.")
    style.labelled("Idle wobble")
    imgui.SliderFloat("##GearboxIdleWobble", Gearbox.IdleWobble, 0.0, 0.05, "%.3f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("How much the needle breathes around idle, so a running engine never sits dead still. It fades out as the revs rise. 0 holds it steady.")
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
    imgui.SameLine()
    checkbox("Match Refresh Rate", "SpeedoMatchRefresh", Speedo.MatchRefresh,
        "Redraw the gauge at your monitor's refresh rate instead of 60 times a second.\n"
        .. "Smoother needle on a 120 or 144 Hz screen, for a little frame time.\nNo difference on a 60 Hz screen.")
    imgui.Combo_Str("##SpeedoUnits", Speedo.Units, "KM/H\0MPH\0\0")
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

-- How the gauge looks: its colours, and the rounding of its background plate.
function M.renderAppearance()
    seed()
    style.section("Plate")
    style.labelled("Rounding")
    imgui.SliderFloat("##SpeedoRounding", Speedo.Rounding, 0.0, 24.0, "%.0f")
    style.endLabelled()
    imgui_funcs.CustomTooltip("Corner radius of the gauge's background plate.")
    checkbox("Background", "SpeedoBg", Speedo.ShowBackground)
    imgui.SameLine()
    uiM.editColor('##SpeedoBgClr', buffers.background, Speedo.BackgroundColor, "Background", true)
    checkbox("Border", "SpeedoBorder", Speedo.ShowBorder)
    imgui.SameLine()
    uiM.editColor('##SpeedoBorderClr', buffers.border, Speedo.BorderColor, "Border", true)
    style.labelled("Border size")
    imgui.SliderFloat("##SpeedoBorderSize", Speedo.BorderSize, 0.0, 8.0, "%.1f")
    style.endLabelled()

    style.section("Dial")
    uiM.editColor('##SpeedoAccentClr', buffers.accent, Speedo.AccentColor, "Accent", true)
    imgui.SameLine()
    uiM.editColor('##SpeedoNeedleClr', buffers.needle, Speedo.NeedleColor, "Needle", true)
    uiM.editColor('##SpeedoRedlineClr', buffers.redline, Speedo.RedlineColor, "Redline", true)
    imgui.SameLine()
    uiM.editColor('##SpeedoTextClr', buffers.text, Speedo.TextColor, "Text", true)
end

--- Scaling: the tab is akacross.interface (shared with fastmap); this is the
--- driving-specific data it renders.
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
                -- geometry is live; the gauge face re-bakes on the drag-end commit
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
