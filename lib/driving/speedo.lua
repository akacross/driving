--[[
    driving.speedo - Need for Speed Underground style speedometer overlay. The
    entry owns the Speedometer window; this module draws inside it in one
    ImDrawList pass (no textures), so it scales to any size.

    Layout: a 220-degree rev arc with redline and numbered scale, a tapered
    needle, the digital speed readout with its unit, the gear block to the right
    and segmented shift lights across the top. Drivetrain numbers come from
    driving.gearbox (cTransmission each tick), so the needle is right for the
    manual box and the stock automatic alike. `Speedo` is the entry's global.
]]

local M = { _VERSION = '0.3.5' }

local imgui = require('akacross.mimgui')
local gearboxM = require('driving.gearbox') -- leaf (ffi + game.keys): safe to top-require
local scaleM = require('akacross.scale')  -- leaf (mimgui only): same
-- Label sizes memoised per face, px and string (every label was measured,
-- an ImVec2 each, every frame); dropped with the fonts on a scale rebuild.
local okTextsize, textsizeM = pcall(require, 'akacross.textsize')
if not okTextsize or type(textsizeM) ~= 'table' then
    textsizeM = {
        size = function(font, px, text)
            local m = font:CalcTextSizeA(px, 9999.0, 0.0, text)
            return m.x, m.y
        end,
        flush = function() end,
    }
end
scaleM.onRebuild(textsizeM.flush)

-- Design-space geometry, as fractions of the widget width (Speedo.Size drives
-- it all).
--
-- ASPECT is not free: the sweep runs 160 -> 380 degrees, through 180 and 360,
-- and its ends drop sin(160) = 0.342 R below the hub, so the arc's box is
-- 2R x 1.342R. Shrinking ASPECT without RADIUS_FRAC clips the arc's bottom.
-- RADIUS_FRAC 0.425 leaves ~19 design px for the panel's rounded corners.
local BASE_WIDTH   = 320.0
local ASPECT       = 0.70   -- height / width
local RADIUS_FRAC  = 0.425  -- arc radius as a fraction of the width
local ARC_START    = math.rad(160.0)
local ARC_END      = math.rad(380.0)
local ARC_DROP     = math.abs(math.sin(ARC_START)) -- how far below the hub the ends reach, in radii
local RPM_MAX_MARK = 8      -- top number on the scale (x1000)
local SHIFT_LIGHTS = 6

-- Scratch vectors, one per argument slot (sharing a slot within one call aliases).
local pA, pB, pC = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local colScratch = imgui.ImVec4(0, 0, 0, 0)
local winSize = imgui.ImVec2(0, 0)   -- renderSpeedo's window size, its own slot

local function V(v, x, y)
    v.x, v.y = x, y
    return v
end

--- ImVec4 -> packed U32 with an alpha override, through the scratch so the
--- per-frame colour variations (glow, dimmed track, flashes) allocate nothing.
local function u32(colour, alpha, brightness)
    brightness = brightness or 1.0
    colScratch.x = colour.x * brightness
    colScratch.y = colour.y * brightness
    colScratch.z = colour.z * brightness
    colScratch.w = alpha or colour.w
    return imgui.GetColorU32_Vec4(colScratch)
end

local function lerp(a, b, t) return a + (b - a) * t end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Blend two ImVec4s into the scratch and pack. Used for the arc colour, which
--- runs accent -> redline as the needle climbs into the red.
local function u32Mix(from, to, t, alpha)
    colScratch.x = lerp(from.x, to.x, t)
    colScratch.y = lerp(from.y, to.y, t)
    colScratch.z = lerp(from.z, to.z, t)
    colScratch.w = alpha or lerp(from.w, to.w, t)
    return imgui.GetColorU32_Vec4(colScratch)
end

--- Draws `text` centred on (x, y) at `px` pixels. A baked face looks clean
--- drawn at or a little under its size, so the entry bakes `speedo` for the
--- 44px digits and `speedoSmall` for the 11px and 10px labels; on a whole pixel,
--- or every glyph is filtered between two and small text blurs.
local function centredText(drawList, font, px, x, y, colour, text)
    local w, h = textsizeM.size(font, px, text)
    drawList:AddTextFontPtr(font, px,
        V(pA, math.floor(x - w * 0.5 + 0.5), math.floor(y - h * 0.5 + 0.5)), colour, text)
end

-- The scale's numbers, made once (tostring per major tick per frame before).
local SCALE_LABELS = {}
for i = 0, RPM_MAX_MARK * 2 do SCALE_LABELS[i] = tostring(math.floor(i / 2)) end

--- Point on the gauge circle at sweep fraction `t` (0 = left stop, 1 = right).
local function arcPoint(cx, cy, radius, t)
    local a = ARC_START + (ARC_END - ARC_START) * t
    return cx + math.cos(a) * radius, cy + math.sin(a) * radius
end

-- ---------------------------------------------------------------------------
-- Gauge parts
-- ---------------------------------------------------------------------------

--- A dark disc under the dial, so light tarmac can't wash out the digits.
local function drawFace(drawList, cx, cy, radius, u)
    drawList:AddCircleFilled(V(pA, cx, cy), radius - 3.0 * u,
        u32(Speedo.BackgroundColor, math.min(Speedo.BackgroundColor.w * 0.85 + 0.12, 0.95)), 64)
end

local function drawArcs(drawList, cx, cy, radius, u, rpm, redline)
    local track = u32(Speedo.AccentColor, 0.20, 0.7)

    -- Unlit track, then the redline stretch over it in a dim red.
    drawList:PathArcTo(V(pA, cx, cy), radius, ARC_START, ARC_END, 72)
    drawList:PathStroke(track, 9.0 * u)

    drawList:PathArcTo(V(pA, cx, cy), radius,
        ARC_START + (ARC_END - ARC_START) * redline, ARC_END, 24)
    drawList:PathStroke(u32(Speedo.RedlineColor, 0.30), 9.0 * u)

    if rpm <= 0.001 then
        return
    end

    -- Lit stretch in two pieces, accent to the redline and red past it, under
    -- one fat low-alpha bloom pass.
    local span = ARC_END - ARC_START
    local lit = ARC_START + span * rpm
    local red = ARC_START + span * redline
    local over = rpm > redline

    drawList:PathArcTo(V(pA, cx, cy), radius, ARC_START, lit, 72)
    drawList:PathStroke(u32(over and Speedo.RedlineColor or Speedo.AccentColor, 0.22), 20.0 * u)

    drawList:PathArcTo(V(pA, cx, cy), radius, ARC_START, over and red or lit, 72)
    drawList:PathStroke(u32(Speedo.AccentColor, 1.0), 9.0 * u)

    if over then
        drawList:PathArcTo(V(pA, cx, cy), radius, red, lit, 24)
        drawList:PathStroke(u32(Speedo.RedlineColor, 1.0), 9.0 * u)
    end
end

local function drawScale(drawList, small, cx, cy, radius, u, redline)
    local textCol = u32(Speedo.TextColor, 0.85)
    local majorCol = u32(Speedo.TextColor, 0.75)
    local minorCol = u32(Speedo.TextColor, 0.42)
    local redCol = u32(Speedo.RedlineColor, 0.95)

    local steps = RPM_MAX_MARK * 2 -- a minor tick between every pair of majors
    for i = 0, steps do
        local t = i / steps
        local major = (i % 2) == 0
        local inner = major and (radius - 15.0 * u) or (radius - 10.0 * u)
        local x1, y1 = arcPoint(cx, cy, inner, t)
        local x2, y2 = arcPoint(cx, cy, radius - 4.0 * u, t)
        local col = t >= redline and redCol or (major and majorCol or minorCol)
        drawList:AddLine(V(pA, x1, y1), V(pB, x2, y2), col, (major and 2.0 or 1.0) * u)

        if major and Speedo.ShowRpmScale[0] then
            local lx, ly = arcPoint(cx, cy, radius - 27.0 * u, t)
            centredText(drawList, small, 11.0 * u, lx, ly,
                t >= redline and redCol or textCol, SCALE_LABELS[i])
        end
    end
end

local function drawNeedle(drawList, cx, cy, radius, u, rpm)
    local a = ARC_START + (ARC_END - ARC_START) * rpm
    local ca, sa = math.cos(a), math.sin(a)
    local tipX, tipY = cx + ca * (radius - 3.0 * u), cy + sa * (radius - 3.0 * u)
    local backX, backY = cx - ca * (12.0 * u), cy - sa * (12.0 * u)
    local nx, ny = -sa, ca -- perpendicular, for the taper

    local half = 3.2 * u
    drawList:AddTriangleFilled(
        V(pA, tipX, tipY),
        V(pB, backX + nx * half, backY + ny * half),
        V(pC, backX - nx * half, backY - ny * half),
        u32(Speedo.NeedleColor, 0.25) -- soft under-pass reads as the needle's glow
    )
    half = 1.9 * u
    drawList:AddTriangleFilled(
        V(pA, tipX, tipY),
        V(pB, backX + nx * half, backY + ny * half),
        V(pC, backX - nx * half, backY - ny * half),
        u32(Speedo.NeedleColor, 1.0)
    )

    drawList:AddCircleFilled(V(pA, cx, cy), 9.0 * u, u32(Speedo.NeedleColor, 0.20), 20)
    drawList:AddCircleFilled(V(pA, cx, cy), 5.0 * u, u32(Speedo.NeedleColor, 1.0), 16)
    drawList:AddCircleFilled(V(pA, cx, cy), 2.2 * u, u32(Speedo.TextColor, 0.9), 12)
end

--- The bar of segments across the top: they light left-to-right with the revs
--- and the whole strip strobes once past the redline.
local function drawShiftLights(drawList, x, y, width, u, rpm, redline, driving)
    local gap = 5.0 * u
    local w = (width - gap * (SHIFT_LIGHTS - 1)) / SHIFT_LIGHTS
    local h = 4.5 * u
    -- `driving` gates the strip: blipping in neutral or with the clutch in
    -- must not light it
    local over = driving and rpm >= redline
    local flash = over and (math.sin(os.clock() * 26.0) > 0)
    -- Segments span the top 45% of the sweep, so they only wake up under load.
    local litFrom = redline * 0.55

    for i = 0, SHIFT_LIGHTS - 1 do
        local threshold = litFrom + (redline - litFrom) * (i / (SHIFT_LIGHTS - 1))
        local lit = driving and rpm >= threshold
        local col
        if over then
            col = flash and u32(Speedo.RedlineColor, 1.0) or u32(Speedo.RedlineColor, 0.25)
        elseif lit then
            col = u32Mix(Speedo.AccentColor, Speedo.RedlineColor, i / (SHIFT_LIGHTS - 1), 0.95)
        else
            col = u32(Speedo.AccentColor, 0.14, 0.7)
        end
        local left = x + i * (w + gap)
        drawList:AddRectFilled(V(pA, left, y), V(pB, left + w, y + h), col, h * 0.5)
    end
end

--- Gear block. Neutral and reverse get their own colours: the throttle doesn't
--- do what the driver expects there.
local function drawGear(drawList, font, cx, cy, u, st)
    local w, h = 40.0 * u, 48.0 * u
    local x0, y0 = cx - w * 0.5, cy - h * 0.5

    -- brightens with the upshift cue, so the gear itself is the prompt
    local cue = st.shiftUpCue
    drawList:AddRectFilled(V(pA, x0, y0), V(pB, x0 + w, y0 + h),
        u32(cue and Speedo.RedlineColor or Speedo.AccentColor, cue and 0.22 or 0.12, 0.6), 5.0 * u)

    local label = gearboxM.gearLabel(st.gear)
    local col
    if st.gear == gearboxM.GEAR_REVERSE then
        col = u32(Speedo.RedlineColor, 1.0)
    elseif st.gear == gearboxM.GEAR_NEUTRAL or st.clutch then
        col = u32(Speedo.TextColor, 0.55)
    elseif st.overRev then
        col = u32(Speedo.RedlineColor, 1.0)
    else
        col = u32(Speedo.AccentColor, 1.0)
    end
    centredText(drawList, font, 31.0 * u, cx, cy - 2.0 * u, col, label)

    -- Upshift arrow above the block once the revs ask for the next gear.
    if cue then
        local ay = y0 - 5.0 * u
        local half = 6.0 * u
        drawList:AddTriangleFilled(
            V(pA, cx, ay - 8.0 * u),
            V(pB, cx - half, ay),
            V(pC, cx + half, ay),
            u32(Speedo.RedlineColor, math.sin(os.clock() * 18.0) > 0 and 1.0 or 0.35)
        )
    end

end

-- ---------------------------------------------------------------------------
-- Public surface
-- ---------------------------------------------------------------------------

--- The readout: GET_CAR_SPEED m/s times `factor` (4.80 the usual SA scale, 3.60
--- exact km/h), mph divided by 1.609344. Under half a unit (a parked car's
--- physics jitter) it reads 0; from there it rounds up, so creeping reads 1.
local function displaySpeed(speedRaw, factor, mph)
    local shown = speedRaw * (mph and factor / gearboxM.KMH_PER_MPH or factor)
    if shown < 0.5 then
        return 0
    end
    return math.ceil(shown)
end

--- Window size in real pixels for the entry's buildWindowSizes: scaleM.auto(),
--- not scaleM.i(). The gauge follows the display but has its own Scale instead
--- of the UI slider.
local function windowSize()
    local w = math.floor(Speedo.Size[0] * Speedo.Scale[0] * scaleM.auto() + 0.5)
    return w, math.floor(w * ASPECT + 0.5)
end

--- by default the overlay exists only while the player is at a wheel
local function shouldRender()
    if not Speedo.Enable[0] then
        return false
    end
    if Speedo.OnlyWhenDriving[0] and not gearboxM.getState().inVehicle then
        return false
    end
    return true
end

-- The sample reading while the gauge is placed with nobody at the wheel: third
-- gear at a steady cruise. `manual` follows the gearbox switch.
local sampleState = {
    inVehicle = true, gear = 3, rpm = 0.55, driving = true, speedRaw = 17.5,
    shiftUpCue = false, overRev = false, clutch = false, manual = false,
}

--- `sample`: draw the sample reading instead of the gearbox's (see above).
local function renderSpeedo(sample)
    local st = gearboxM.getState()
    if sample then
        sampleState.manual = Gearbox.Enable[0] and true or false
        st = sampleState
    end
    local drawList = imgui.GetWindowDrawList()
    local pos = imgui.GetWindowPos()
    -- the size as numbers in a scratch (GetWindowSize made an ImVec2 a frame)
    local size = V(winSize, imgui.GetWindowWidth(), imgui.GetWindowHeight())
    -- the gauge's own faces, falling back to the UI face (only costs sharpness)
    local font = (fontData.speedo and fontData.speedo.ptr) or fontData.x2large.ptr
    if not font then
        return
    end
    local small = (fontData.speedoSmall and fontData.speedoSmall.ptr) or font

    -- design px at BASE_WIDTH to screen px
    local u = size.x / BASE_WIDTH
    local cx = pos.x + size.x * 0.5
    local radius = size.x * RADIUS_FRAC
    -- the arc ends land just inside the bottom edge at any size (see ASPECT)
    local cy = pos.y + size.y - radius * ARC_DROP - 10.0 * u
    local redline = clamp(Speedo.Redline[0], 0.4, 0.99)
    local rpm = clamp(st.rpm, 0, 1)

    if Speedo.ShowShiftLight[0] then
        drawShiftLights(drawList, pos.x + size.x * 0.16, pos.y + 6.0 * u,
            size.x * 0.68, u, rpm, redline, st.driving)
    end

    drawFace(drawList, cx, cy, radius, u)
    drawArcs(drawList, cx, cy, radius, u, rpm, redline)
    drawScale(drawList, small, cx, cy, radius, u, redline)
    -- needle before the readouts, so the digits and gear block sit on top
    drawNeedle(drawList, cx, cy, radius, u, rpm)

    local mph = Speedo.Units[0] == 1
    local digits = string.format("%d", displaySpeed(st.speedRaw, Speedo.SpeedFactor[0], mph))
    local digitY = cy - radius * 0.40
    -- shadow first, so the readout survives bright tarmac
    centredText(drawList, font, 44.0 * u, cx + 2.0 * u, digitY + 2.0 * u,
        u32(Speedo.BackgroundColor, 0.85, 0.0), digits)
    centredText(drawList, font, 44.0 * u, cx, digitY, u32(Speedo.TextColor, 1.0), digits)
    centredText(drawList, small, 11.0 * u, cx, digitY + 25.0 * u,
        u32(Speedo.TextColor, 0.6), mph and "MPH" or "KM/H")

    if Speedo.ShowGear[0] then
        -- on the hub line, clear of the "6" scale label
        drawGear(drawList, font, cx + radius * 0.52, cy - radius * 0.03, u, st)
    end

    -- Manual/Auto badge in the panel corner outside the arc (the needle sweeps
    -- under the gear block); a draw-list button with hover and click. Anchored
    -- at its left edge, and its text shrinks if it would reach the shift lights.
    do
        local badgeText = st.manual and "MANUAL" or "AUTO"
        local padX, padY = 3.5 * u, 3.0 * u
        local left = pos.x + 6.0 * u
        local roomFor = (pos.x + size.x * 0.16 - 4.0 * u) - left - 2 * padX
        local px = 10.0 * u
        local sizeX, sizeY = textsizeM.size(small, px, badgeText)
        if sizeX > roomFor and roomFor > 0 then
            px = px * roomFor / sizeX
            sizeX, sizeY = textsizeM.size(small, px, badgeText)
        end
        local by = pos.y + 15.0 * u
        local right = left + sizeX + 2 * padX
        local bx = (left + right) * 0.5
        local top = by - sizeY * 0.5 - padY
        local bottom = by + sizeY * 0.5 + padY

        local mouse = imgui.GetMousePos()
        local hovered = mouse.x >= left and mouse.x <= right and mouse.y >= top and mouse.y <= bottom
        local clicked = hovered and imgui.IsMouseClicked(0)

        -- background + border
        local bgCol = hovered and u32(Speedo.AccentColor, 0.20) or u32(Speedo.BackgroundColor, 0.12, 0.0)
        drawList:AddRectFilled(V(pA, left, top), V(pB, right, bottom), bgCol, 4.0 * u)
        drawList:AddRect(V(pA, left, top), V(pB, right, bottom), u32(Speedo.TextColor, hovered and 0.9 or 0.25), 4.0 * u)

        -- text
        centredText(drawList, small, px, bx, by, u32(Speedo.TextColor, hovered and 1.0 or 0.7), badgeText)

        if clicked then
            gearboxM.setEnabled(not Gearbox.Enable[0])
        end
    end
end

M.ASPECT       = ASPECT
M.displaySpeed = displaySpeed
M.BASE_WIDTH   = BASE_WIDTH
M.renderSpeedo = renderSpeedo
M.shouldRender = shouldRender
M.windowSize   = windowSize

return M
