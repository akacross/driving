--[[
    driving.speedo - Need for Speed Underground style speedometer overlay.
    Loaded with require() into the same Lua state as the main script.

    Registered as a window exactly like FastMap/MiniMap/VehicleStorage/Wanted:
    the entry owns menu.Speedometer (position, pivot, drag, persisted open
    state), this module owns what gets drawn inside it. Everything is one
    ImDrawList pass - no textures, no fonts baked for it - so the widget scales
    to any size from the Size slider and to any UI scale.

    Layout, in Underground 2 order: a 220-degree rev arc with its redline
    segment and numbered scale, a tapered needle on a hub, the big digital
    speed readout with its unit under it, the gear block to the right, and the
    segmented shift lights across the top.

    Drivetrain numbers come from driving.gearbox, which reads them straight out
    of cTransmission every tick - so the needle is the game's real gear band
    position, not a guess from speed, and it reads correctly whether the manual
    box is engaged or the stock automatic is driving.

    De-globalized: every function is module-local and the entry reaches the
    public surface through M (renderSpeedo, shouldRender, windowSize). The
    `Speedo` config table lives in driving.lua and is read at call time.
]]

local M = { _VERSION = '0.3.0' }  -- 0.3.0: renderSpeedo(sample) draws the sample reading (placing the gauge on foot)

local imgui = require('akacross.mimgui')
local gearboxM = require('driving.gearbox') -- leaf (ffi + game.keys): safe to top-require
local scaleM = require('akacross.scale')  -- leaf (mimgui only): same

-- Design-space geometry. Everything below is expressed as a fraction of the
-- widget width, so one number (Speedo.Size) drives the whole gauge.
--
-- ASPECT is not free: the sweep runs 160 -> 380 degrees, so it passes through
-- both 180 and 360 (the arc is a full 2R wide) and its two ends drop
-- sin(160) = 0.342 R below the hub. The arc's bounding box is therefore
-- 2R x 1.342R, and with RADIUS_FRAC = 0.45 that needs a height of at least
-- 1.342 * 0.45 = 0.604 W, plus the stroke and the shift-light strip above it.
-- Shrinking ASPECT without shrinking RADIUS_FRAC clips the bottom of the arc.
-- RADIUS_FRAC was 0.45, which left the arc's outer stroke about 11 design px
-- from the panel edge - in-game frames showed the bottom-left and bottom-right
-- ends of the arc being eaten by the panel's rounded corners. 0.425 puts ~19 px
-- of clearance there, which the corner radius fits inside.
local BASE_WIDTH   = 320.0
local ASPECT       = 0.70   -- height / width
local RADIUS_FRAC  = 0.425  -- arc radius as a fraction of the width
local ARC_START    = math.rad(160.0)
local ARC_END      = math.rad(380.0)
local ARC_DROP     = math.abs(math.sin(ARC_START)) -- how far below the hub the ends reach, in radii
local RPM_MAX_MARK = 8      -- top number on the scale (x1000)
local SHIFT_LIGHTS = 6

-- Scratch vectors: the render path runs every frame while the overlay is open,
-- and a fresh ImVec2 per draw call is the kind of per-frame allocation the UI
-- plan calls out. One scratch per ARGUMENT SLOT - never share a slot between
-- two arguments of the same call, they would alias.
local pA, pB, pC = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local colScratch = imgui.ImVec4(0, 0, 0, 0)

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
    return imgui.GetColorU32Vec4(colScratch)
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
    return imgui.GetColorU32Vec4(colScratch)
end

--- Draw `text` centred on (x, y) at `px` pixels. ImGui will scale a baked face
--- to any requested size, but only MINIFYING looks clean - the entry therefore
--- bakes a dedicated `speedo` face at this gauge's own factor, sized for the
--- largest glyph drawn here (the 44px speed digits).
local function centredText(drawList, font, px, x, y, colour, text)
    local size = font:CalcTextSizeA(px, 9999.0, 0.0, text)
    drawList:AddTextFontPtr(font, px, V(pA, x - size.x * 0.5, y - size.y * 0.5), colour, text)
end

--- Point on the gauge circle at sweep fraction `t` (0 = left stop, 1 = right).
local function arcPoint(cx, cy, radius, t)
    local a = ARC_START + (ARC_END - ARC_START) * t
    return cx + math.cos(a) * radius, cy + math.sin(a) * radius
end

-- ---------------------------------------------------------------------------
-- Gauge parts
-- ---------------------------------------------------------------------------

--- A dark disc under the dial. The gauge is a translucent overlay sitting on
--- whatever the road happens to be, and light tarmac washed the digits and the
--- scale out completely - this gives everything inside the arc its own backing
--- without making the whole panel opaque.
local function drawFace(drawList, cx, cy, radius, u)
    drawList:AddCircleFilled(V(pA, cx, cy), radius - 3.0 * u,
        u32(Speedo.BackgroundColor, math.min(Speedo.BackgroundColor.w * 0.85 + 0.12, 0.95)), 64)
end

local function drawArcs(drawList, cx, cy, radius, u, rpm, redline)
    local track = u32(Speedo.AccentColor, 0.20, 0.7)

    -- Unlit track, then the redline stretch over it in a dim red.
    drawList:PathArcTo(V(pA, cx, cy), radius, ARC_START, ARC_END, 72)
    drawList:PathStroke(track, false, 9.0 * u)

    drawList:PathArcTo(V(pA, cx, cy), radius,
        ARC_START + (ARC_END - ARC_START) * redline, ARC_END, 24)
    drawList:PathStroke(u32(Speedo.RedlineColor, 0.30), false, 9.0 * u)

    if rpm <= 0.001 then
        return
    end

    -- Lit stretch, in two pieces: accent up to the redline and red past it, so
    -- how far into the red you are is readable at a glance instead of the whole
    -- sweep changing colour together. Under both, one fat low-alpha pass for
    -- the bloom the NFS gauges have.
    local span = ARC_END - ARC_START
    local lit = ARC_START + span * rpm
    local red = ARC_START + span * redline
    local over = rpm > redline

    drawList:PathArcTo(V(pA, cx, cy), radius, ARC_START, lit, 72)
    drawList:PathStroke(u32(over and Speedo.RedlineColor or Speedo.AccentColor, 0.22), false, 20.0 * u)

    drawList:PathArcTo(V(pA, cx, cy), radius, ARC_START, over and red or lit, 72)
    drawList:PathStroke(u32(Speedo.AccentColor, 1.0), false, 9.0 * u)

    if over then
        drawList:PathArcTo(V(pA, cx, cy), radius, red, lit, 24)
        drawList:PathStroke(u32(Speedo.RedlineColor, 1.0), false, 9.0 * u)
    end
end

local function drawScale(drawList, font, cx, cy, radius, u, redline)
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
            centredText(drawList, font, 11.0 * u, lx, ly,
                t >= redline and redCol or textCol, tostring(math.floor(i / 2)))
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
    -- `driving` gates the whole strip: the lights are a "take the next gear"
    -- cue, so blipping the throttle in neutral or with the clutch in must not
    -- light them. Without this the strip went full red at a standstill.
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

--- Gear block. Neutral and reverse get their own colours because they are the
--- two states where the throttle does not do what the driver expects.
--- Gear block. Neutral and reverse get their own colours because they are the
--- two states where the throttle does not do what the driver expects. Sized to
--- be read in peripheral vision - it is the one thing a manual driver looks at.
local function drawGear(drawList, font, cx, cy, u, st)
    local w, h = 40.0 * u, 48.0 * u
    local x0, y0 = cx - w * 0.5, cy - h * 0.5

    -- The block brightens with the upshift cue, so the gear itself is the
    -- prompt and the chat echo is never the only way to know you should shift.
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

--- Window size in real pixels for the entry's buildWindowSizes.
--- Gauge size. Deliberately scaleM.auto() and NOT scaleM.i(): the gauge grows
--- with the display like everything else, but it does not follow the UI scale
--- slider. It has its own Scale control, because a readable menu and a readable
--- instrument are different sizes and tying them together means you cannot get
--- both right.
local function windowSize()
    local w = math.floor(Speedo.Size[0] * Speedo.Scale[0] * scaleM.auto() + 0.5)
    return w, math.floor(w * ASPECT + 0.5)
end

--- menu.Speedometer.conditions: the overlay is a driving instrument, so by
--- default it only exists while the player is actually at a wheel.
local function shouldRender()
    if not Speedo.Enable[0] then
        return false
    end
    if Speedo.OnlyWhenDriving[0] and not gearboxM.getState().inVehicle then
        return false
    end
    return true
end

--[[
    The sample reading: what the gauge shows while it is being placed (the
    settings window open or the layout edited) with nobody at the wheel - a
    car in third at a steady cruise, so every part of the face has something
    on it. `manual` follows the gearbox switch, so the MANUAL/AUTO badge still
    tells the truth and its click still reads right.
]]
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
    local pos, size = imgui.GetWindowPos(), imgui.GetWindowSize()
    -- The gauge's own face, baked at the GAUGE factor. Falls back to the UI
    -- face if the entry did not build one, which only costs sharpness.
    local font = (fontData.speedo and fontData.speedo.ptr) or fontData.x2large.ptr
    if not font then
        return
    end

    -- One factor turns design px into screen px; every constant above is in
    -- design px at BASE_WIDTH.
    local u = size.x / BASE_WIDTH
    local cx = pos.x + size.x * 0.5
    local radius = size.x * RADIUS_FRAC
    -- Hub placed so the two arc ends land just inside the bottom edge, whatever
    -- size the user picked - see the ASPECT note above.
    local cy = pos.y + size.y - radius * ARC_DROP - 10.0 * u
    local redline = clamp(Speedo.Redline[0], 0.4, 0.99)
    local rpm = clamp(st.rpm, 0, 1)

    if Speedo.ShowShiftLight[0] then
        drawShiftLights(drawList, pos.x + size.x * 0.16, pos.y + 6.0 * u,
            size.x * 0.68, u, rpm, redline, st.driving)
    end

    drawFace(drawList, cx, cy, radius, u)
    drawArcs(drawList, cx, cy, radius, u, rpm, redline)
    drawScale(drawList, font, cx, cy, radius, u, redline)
    -- Needle before the readouts: it sweeps right through the middle of the
    -- dial, so the digits and the gear block have to sit on top of it to stay
    -- legible - the same order a real cluster's printed face and needle use.
    drawNeedle(drawList, cx, cy, radius, u, rpm)

    -- Speed readout. gearbox hands over the raw GET_CAR_SPEED value in m/s and
    -- the gauge scales it here, so the number matches what every other SA
    -- speedometer shows: Speedo.SpeedFactor is that scale (4.80 is the usual
    -- SA speedo scale, 3.60 is physically exact km/h) and mph is just that
    -- factor divided by 1.609344 - the same 4.80 / 2.98 pair the stock
    -- Speedometer script uses. Rounded up, so creeping never reads a flat 0.
    local mph = Speedo.Units[0] == 1
    local factor = Speedo.SpeedFactor[0]
    if mph then
        factor = factor / gearboxM.KMH_PER_MPH
    end
    local digits = string.format("%.0f", math.ceil(st.speedRaw * factor))
    local digitY = cy - radius * 0.40
    -- Shadow first: the readout is the one element that has to survive being
    -- drawn over bright tarmac, and an offset dark copy costs one draw call.
    centredText(drawList, font, 44.0 * u, cx + 2.0 * u, digitY + 2.0 * u,
        u32(Speedo.BackgroundColor, 0.85, 0.0), digits)
    centredText(drawList, font, 44.0 * u, cx, digitY, u32(Speedo.TextColor, 1.0), digits)
    centredText(drawList, font, 11.0 * u, cx, digitY + 25.0 * u,
        u32(Speedo.TextColor, 0.6), mph and "MPH" or "KM/H")

    if Speedo.ShowGear[0] then
        -- Sat at -0.16R originally, which put the upshift arrow right on top of
        -- the "6" scale label. Dropped to the hub line so the arrow has clear
        -- air above it at every size.
        drawGear(drawList, font, cx + radius * 0.52, cy - radius * 0.03, u, st)
    end

    -- Manual-box badge. It used to hang under the gear block, which is exactly
    -- where the needle sweeps once the revs come up - it was drawn over the
    -- needle at high rpm. The panel corner outside the arc is dead space at
    -- every size, so it lives there instead.
    -- Manual/Auto badge rendered as a draw-list button: hover feedback and
    -- click detection.
    do
        local badgeText = st.manual and "MANUAL" or "AUTO"
        local px = 9.0 * u
        local bx = pos.x + 27.0 * u
        local by = pos.y + 15.0 * u
        local sizeT = font:CalcTextSizeA(px, 9999.0, 0.0, badgeText)
        local padX, padY = 6.0 * u, 3.0 * u
        local left = bx - sizeT.x * 0.5 - padX
        local top = by - sizeT.y * 0.5 - padY
        local right = bx + sizeT.x * 0.5 + padX
        local bottom = by + sizeT.y * 0.5 + padY

        local mouse = imgui.GetMousePos()
        local hovered = mouse.x >= left and mouse.x <= right and mouse.y >= top and mouse.y <= bottom
        local clicked = hovered and imgui.IsMouseClicked(0)

        -- background + border
        local bgCol = hovered and u32(Speedo.AccentColor, 0.20) or u32(Speedo.BackgroundColor, 0.12, 0.0)
        drawList:AddRectFilled(V(pA, left, top), V(pB, right, bottom), bgCol, 4.0 * u)
        drawList:AddRect(V(pA, left, top), V(pB, right, bottom), u32(Speedo.TextColor, hovered and 0.9 or 0.25), 4.0 * u)

        -- text
        centredText(drawList, font, px, bx, by, u32(Speedo.TextColor, hovered and 1.0 or 0.7), badgeText)

        if clicked then
            Gearbox.Enable[0] = not Gearbox.Enable[0]
            gearboxM.setEnabled(Gearbox.Enable[0])
        end
    end
end

M.ASPECT       = ASPECT
M.BASE_WIDTH   = BASE_WIDTH
M.renderSpeedo = renderSpeedo
M.shouldRender = shouldRender
M.windowSize   = windowSize

return M
