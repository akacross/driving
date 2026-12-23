--[[
    driving.gearbox - manual (sequential) transmission for the player's
    vehicle, plus the drivetrain telemetry driving.speedo renders.

    Writing m_nCurrentGear does nothing: cTransmission::CalculateDriveAcceleration
    (0x6D05E0) re-derives the gear from velocity on every physics step, walking
    it until the speed sits in [ChangeDownVelocity, ChangeUpVelocity]. So:
      1. tHandlingData is shared per model: the player's 0xE0-byte block is
         cloned into a persistent ffi buffer and CVehicle::m_pHandlingData is
         repointed at it, so edits stay private to the driven vehicle.
      2. Each tick the clone's gear table is reset and the selected gear alone
         gets ChangeUpVelocity = +INF / ChangeDownVelocity = -INF.
      3. gear.MaxVelocity is left alone: the game already fades drive to zero
         past it, a per-gear rev limiter.
      4. Neutral / clutch / the post-shift torque cut zero the clone's
         m_EngineAcceleration; braking (m_fBrakeDeceleration) keeps working.
      5. Realistic reverse: with a forward gear the brake key is suppressed below
         0.01 velocity (where ProcessControlInputs gives brakePedal = 0 anyway),
         so R must be selected to back up.
    Engine audio follows: CAEVehicleAudioEntity::ProcessVehicle reads
    m_nCurrentGear and the ratios through m_pHandlingData.

    The `Gearbox` config table is the entry's global, read at call time.

    SAFETY: the game stores our buffer's address, so the original pointer must
    go back before this Lua state dies: the entry's onScriptTerminate calls
    M.shutdown(), and restore() runs on every vehicle change and on disable.
    All memory access is gated on MOONDEV (no game process headless).
]]

local M = { _VERSION = '0.5.1' }

local ffi = require('ffi')
local bit = require('bit')
local mem = require('memory')
local gkeys = require('game.keys')
local pad = require('akacross.pad')
local game = require('akacross.platform').game   -- ReSAMP's functions on 64-bit, nil on 32-bit

-- ---------------------------------------------------------------------------
-- Game structures
-- ---------------------------------------------------------------------------
-- Source: gta-reversed cTransmission.h / tTransmissionGear.h / tHandlingData.h
-- / Entity/Vehicle/Vehicle.h. The CVehicle offsets are recomputed from the
-- repo's validated sizes (CPhysical 0x138, CAEVehicleAudioEntity 0x24C,
-- CAutoPilot 0x98, cTransmission 0x68, tHandlingData 0xE0) and cross-checked
-- against three independent landmarks that fall out of the same walk:
-- m_GasPedal 0x49C, m_fHealth 0x4C0, and the named `field_4EC` hole.
ffi.cdef[[
    typedef struct {
        float MaxVelocity;
        float ChangeUpVelocity;
        float ChangeDownVelocity;
    } ab_tTransmissionGear;

    typedef struct {
        ab_tTransmissionGear m_aGears[6];  // 0x00  index 0 is reverse
        uint8_t  m_nDriveType;             // 0x48
        uint8_t  m_nEngineType;            // 0x49
        uint8_t  m_nNumberOfGears;         // 0x4A  1..6
        uint8_t  _pad0;                    // 0x4B
        uint32_t m_handlingFlags;          // 0x4C
        float    m_EngineAcceleration;     // 0x50
        float    m_EngineInertia;          // 0x54
        float    m_MaxVelocity;            // 0x58
        float    m_MaxFlatVelocity;        // 0x5C
        float    m_MaxReverseVelocity;     // 0x60
        float    m_Velocity;               // 0x64
    } ab_cTransmission;
]]

local VEH_FLAGS         = 0x428  -- CVehicle vehicleFlags, first uint32
local VEH_HANDLING      = 0x384  -- CVehicle::m_pHandlingData
local VEH_GAS_PEDAL     = 0x49C  -- CVehicle::m_GasPedal   (-1..1)
local VEH_CURRENT_GEAR  = 0x4B4  -- CVehicle::m_nCurrentGear (uint8, 0 = reverse)

local HANDLING_SIZE     = 0xE0   -- sizeof(tHandlingData)
local HANDLING_TRANS    = 0x2C   -- tHandlingData::m_transmissionData
local HANDLING_MODELFLG = 0xCC   -- tHandlingData::m_nModelFlags
local MODELFLAG_BIKE    = 24     -- bit indices inside m_nModelFlags
local MODELFLAG_HELI    = 25
local MODELFLAG_PLANE   = 26
local MODELFLAG_BOAT    = 27

-- Speed units: the gear table (MaxVelocity / ChangeUpVelocity) is in per-frame
-- units (physics step 1/50 s); GET_CAR_SPEED returns m/s
-- (`m_vecMoveSpeed.Magnitude() * 50`, VehicleCommands.cpp); the gauge shows m/s
-- times a display factor. Speed comes from the native, like every SA
-- speedometer, so the figures match.
-- vehicleFlags bit 29 (bIsLawEnforcer = bit 0): bAudioChangingGear, which
-- CAutomobile::ProcessControl also reads physically (see the patches below).
local FLAG_AUDIO_CHANGING_GEAR = 0x20000000

-- CODE PATCHES, verified by disassembling this build (1.0 US HOODLUM, md5
-- ab3bcfde711302c96140e65fbfebadf5; agrees with gta-reversed). shutdown() must
-- revert both.
--
-- 1. CAutomobile::ProcessControl (0x6B1880) gates the gear-change body nod on
--    the audio flag:
--        6b24c2  mov  al, [esi+0x42B]
--        6b24c8  test al, 0x20          <- bAudioChangingGear
--        6b24d0  je   0x6b2693          <- skip the whole block
--    The audio entity re-raises the flag every frame, so clearing it from Lua
--    races physics; patching the test's immediate to 0 always skips. (0x42B/0x20
--    is corroborated by 0x6B210D `and byte [esi+0x42B], 0xDE`.)
local NOD_TEST_IMM = 0x6B24C9
local NOD_ORIGINAL = 0x20
local NOD_BLOCKED  = 0x00
--
-- 2. CAEVehicleAudioEntity::JustFinishedAccelerationLoop (0x4F5E50), the "has
--    the acceleration sound looped, change gear?" test. Its only caller,
--    0x4FC633, steps m_AuGear and raises the flag; on the limiter m_AuGear is
--    clamped straight back (`clamp(min(RealGear, m_AuGear), 1, NumGears-1)`), so
--    it retries forever: phantom shifting. Stubbed to `return false`
--    (__thiscall, no stack args: a plain `ret`).
local ACLOOP_FUNC  = 0x4F5E50
local ACLOOP_ORIG  = { 0x33, 0xC0, 0x66 }        -- xor eax,eax ; (mov ax,...)
local ACLOOP_BLOCK = { 0x31, 0xC0, 0xC3 }        -- xor eax,eax ; ret

local UNITS_PER_MS = 50.0    -- getCarSpeed = per-frame velocity * 50
local KMH_PER_MS   = 3.6     -- physically exact m/s -> km/h
local KMH_PER_MPH  = 1.609344

-- Wide enough that no vehicle velocity can reach it, small enough to stay
-- exact in a float: the sentinel band that stops the auto-shift loop.
local NO_SHIFT = 1.0e9

-- Gear indices used throughout this module and by the speedometer:
--   -1 = reverse, 0 = neutral, 1..numGears = forward
local GEAR_REVERSE, GEAR_NEUTRAL = -1, 0

-- ---------------------------------------------------------------------------
-- Module state
-- ---------------------------------------------------------------------------
-- The clone buffer is allocated once and never released: the game holds its
-- address (LuaJIT never moves an allocation).
local cloneBuffer   = ffi.new("uint8_t[?]", game and 0x100 or HANDLING_SIZE)
local clonePtr      = tonumber(ffi.cast("uintptr_t", cloneBuffer))
local cloneTrans    = ffi.cast("ab_cTransmission*", ffi.cast("uint8_t*", cloneBuffer) + HANDLING_TRANS)
-- Pointer ctypes parsed once: enforce() casts these every frame in a vehicle
-- (a string ctype is parsed on each call).
local CT = {u8 = ffi.typeof("uint8_t*"), u32 = ffi.typeof("uint32_t*"),
            ptr = ffi.typeof(game and "uint64_t*" or "uint32_t*"),   -- a pointer field
            f32 = ffi.typeof("float*"), trans = ffi.typeof("ab_cTransmission*")}

local patchedVehPtr = nil   -- CVehicle* we repointed, nil when nothing is patched
local patchedVehHandle = nil-- ...and its script handle, so restore() can pool-check it
local originalHandling = nil-- the tHandlingData* that vehicle came with
local pristineGears = {}    -- [0..5] = {max, up, down} snapshot of the original table
local pristineAccel = 0.0   -- original m_EngineAcceleration

local gear      = 1         -- the driver's selection (see GEAR_* above)
local numGears  = 1
local shiftAt   = -1        -- os.clock() of the last shift (drives the torque cut)
local clutchAt  = -1        -- os.clock() of the last clutch tick (a held bind)
local nodPending = false    -- a real shift happened; hand the game one body nod
local nodBlocked = false    -- current state of the ProcessControl patch
local acBlocked  = false    -- current state of the audio-loop patch
local limiterSince = -1     -- os.clock() the revs first pinned (dwell timer)

-- Telemetry for driving.speedo. Rebuilt in place every tick so the render
-- path never allocates; `stale` goes true the moment we are not driving.
local state = {
    inVehicle = false,   -- player is the driver of a supported vehicle
    manual    = false,   -- the manual box is actually engaged right now
    gear      = 0,       -- driver selection (-1 R, 0 N, 1..n)
    hwGear    = 0,       -- what the game's m_nCurrentGear holds
    numGears  = 0,
    rpm       = 0.0,     -- 0..1 of redline, smoothed
    velUnits  = 0.0,     -- per-frame velocity: the unit the gear table is in
    driving   = false,   -- in a driving gear with the clutch out (gates the shift lights)
    shiftUpCue= false,   -- past the upshift point with a taller gear available
    overRev   = false,   -- sitting on the limiter
    speedRaw  = 0.0,     -- m/s, exactly what getCarSpeed returns (speedo scales this)
    speedKmh  = 0.0,     -- true km/h, for anything that has to reason about speed
    maxSpeedRaw = 0.0,   -- m/s at the transmission's top gear
    gasPedal  = 0.0,     -- -1..1
    reversing = false,
    clutch    = false,
    shifting  = false
}

-- Every memory touch funnels through here. MOONDEV has no game process behind
-- these addresses, so a read/write there faults the whole runtime.
local function memoryUsable()
    return not MOONDEV
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- ---------------------------------------------------------------------------
-- Vehicle access
-- ---------------------------------------------------------------------------

--- The car the player is DRIVING (a passenger must not shift), or nil.
local function playerDrivenVehicle()
    if not memoryUsable() or not doesCharExist(PLAYER_PED) or not isCharInAnyCar(PLAYER_PED) then
        return nil
    end
    local car = storeCarCharIsInNoSave(PLAYER_PED)
    if not doesVehicleExist(car) then
        return nil
    end
    local driver = getDriverOfCar(car)
    if not driver or driver ~= PLAYER_PED then
        return nil
    end
    return car
end

--- Vehicle speed in gear-table units, unsigned (the game publishes direction
--- as gear 0, reverse).
local function speedInGearUnits(car)
    return getCarSpeed(car) / UNITS_PER_MS
end

--- Cars, bikes and quads. Helis/planes/boats keep the stock automatic.
local function handlingIsShiftable(handlingPtr)
    -- (64-bit: handlingFields has set HANDLING_MODELFLG to this game's offset)
    local flags = ffi.cast("uint32_t*", handlingPtr + HANDLING_MODELFLG)[0]
    local function bit_at(n) return bit.band(bit.rshift(flags, n), 1) == 1 end
    if bit_at(MODELFLAG_HELI) or bit_at(MODELFLAG_PLANE) or bit_at(MODELFLAG_BOAT) then
        return false
    end
    if bit_at(MODELFLAG_BIKE) and not Gearbox.Bikes[0] then
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Clone / restore of the handling block
-- ---------------------------------------------------------------------------

--- Where the vehicle's m_pHandlingData, gas pedal, gear and flags are. On 64-bit
--- ReSAMP says, along with its handling block's own layout.
local function vehicleFields(car, vehPtr)
    if not game then
        return vehPtr + VEH_HANDLING, vehPtr + VEH_GAS_PEDAL, vehPtr + VEH_CURRENT_GEAR, vehPtr + VEH_FLAGS
    end
    local s = game.getVehicleState(car)
    if not s then return nil end
    HANDLING_SIZE, HANDLING_TRANS, HANDLING_MODELFLG = s.handlingSize, s.transmissionOffset, s.modelFlagsOffset
    FLAG_AUDIO_CHANGING_GEAR = s.audioChangingGear
    cloneTrans = ffi.cast(CT.trans, ffi.cast(CT.u8, cloneBuffer) + HANDLING_TRANS)
    return s.handling, s.gasPedal, s.gear, s.flags
end

--- Give the vehicle its own handling block back. Safe to call at any time,
--- including when nothing is patched.
local function restore()
    -- doesVehicleExist first: the vehicle can be gone (blown up, streamed out),
    -- and with it the struct holding our pointer.
    if patchedVehPtr and originalHandling and memoryUsable()
        and patchedVehHandle and doesVehicleExist(patchedVehHandle)
    then
        -- only if the game still points at our buffer: SetModelIndex reassigns
        -- m_pHandlingData, and this write would clobber it
        local at = vehicleFields(patchedVehHandle, patchedVehPtr)
        local slot = at and ffi.cast(CT.ptr, at)
        if slot and tonumber(slot[0]) == clonePtr then
            slot[0] = originalHandling
        end
    end
    patchedVehPtr, patchedVehHandle, originalHandling = nil, nil, nil
end

--- Clone `vehPtr`'s handling block into our buffer and repoint the vehicle at
--- it. Returns false when the vehicle is not one we shift.
local function takeOver(car, vehPtr)
    local at = vehicleFields(car, vehPtr)
    if not at then return false end
    local slot = ffi.cast(CT.ptr, at)
    local source = tonumber(slot[0])
    if source == 0 or source == clonePtr then
        return false
    end
    if not handlingIsShiftable(source) then
        return false
    end

    ffi.copy(cloneBuffer, ffi.cast("uint8_t*", source), HANDLING_SIZE)

    local srcTrans = ffi.cast("ab_cTransmission*", source + HANDLING_TRANS)
    numGears = srcTrans.m_nNumberOfGears
    if numGears < 2 then
        return false -- single-speed (some trailers/RC): nothing to shift
    end
    for i = 0, 5 do
        local g = srcTrans.m_aGears[i]
        pristineGears[i] = pristineGears[i] or {}
        pristineGears[i].max  = g.MaxVelocity
        pristineGears[i].up   = g.ChangeUpVelocity
        pristineGears[i].down = g.ChangeDownVelocity
    end
    pristineAccel = srcTrans.m_EngineAcceleration

    originalHandling = source
    patchedVehPtr, patchedVehHandle = vehPtr, car
    slot[0] = clonePtr
    return true
end

--- The forward gear whose band contains `fwd`, so engaging at speed picks up
--- where the automatic left off.
local function gearForSpeed(fwd)
    for i = 1, numGears do
        if fwd <= pristineGears[i].max then
            return i
        end
    end
    return numGears
end

-- ---------------------------------------------------------------------------
-- Per-tick enforcement
-- ---------------------------------------------------------------------------

--- Write the pristine gear table back, then fence the selected gear in.
local function applyGearTable(hwGear, cutDrive)
    for i = 0, 5 do
        local p, g = pristineGears[i], cloneTrans.m_aGears[i]
        g.MaxVelocity        = p.max
        g.ChangeUpVelocity   = p.up
        g.ChangeDownVelocity = p.down
    end
    local held = cloneTrans.m_aGears[hwGear]
    held.ChangeUpVelocity   =  NO_SHIFT
    held.ChangeDownVelocity = -NO_SHIFT
    cloneTrans.m_EngineAcceleration = cutDrive and 0.0 or pristineAccel
end

--- Redline speed of a gear, in per-frame units: MaxVelocity is the ratio as a
--- road speed. Reverse's is negative (a direction), so take the magnitude.
local function gearTopSpeed(hwGear)
    local g = pristineGears[hwGear]
    if not g then
        return 0.0
    end
    return hwGear == 0 and math.abs(g.max) or g.max
end

--- A slow, irregular -1..1: three incommensurate sines, so the idle needle
--- never settles into a visible loop.
local function idleWave(t)
    return (math.sin(t * 6.3) * 0.6 + math.sin(t * 11.7 + 1.3) * 0.3 + math.sin(t * 2.9 + 0.7) * 0.4) / 1.3
end

--- Engine speed as a fraction of redline. In gear it is `vel / top` (the gear's
--- redline speed), continuous over the gear and 1.0 at the limiter, not a map of
--- the band [prev.max, this.max]: short-shifting would clamp the needle at idle,
--- then jump. Disengaged it follows the throttle. With the engine off it is 0;
--- near idle it wobbles by Gearbox.IdleWobble, fading out as the revs rise.
local function revTarget(top, vel, gasPedal, disengaged, engineOn, now)
    if not engineOn then
        return 0.0
    end
    local idle = Gearbox.IdleRpm[0]
    local base
    if disengaged then
        -- nothing driving the wheels: the needle answers the throttle, short of
        -- the limiter so blipping in neutral can't set off the shift lights
        local ceiling = clamp(Gearbox.FreeRevCeiling[0], idle + 0.05, 0.99)
        base = idle + (ceiling - idle) * clamp(math.abs(gasPedal), 0, 1)
    elseif top <= 1e-5 then
        base = idle
    else
        -- slightly past 1.0 so the limiter reads on the stop; the gauge clamps
        base = clamp(math.max(idle, vel / top), 0.0, 1.08)
    end
    local wobble = Gearbox.IdleWobble[0] * clamp(1.0 - (base - idle) / 0.08, 0.0, 1.0)
    if wobble <= 0 then
        return base
    end
    return math.max(0.0, base + wobble * idleWave(now))
end

--- Suppresses phantom gear changes while the manual box is engaged.
---
--- The audio entity runs a second gearbox, m_AuGear, stepped by its sound loop.
--- Each shift it raises bAudioChangingGear, which ProcessControl answers with
--- the body nod (`ApplyTurnForce(min(turnMass, 2500) * -0.008 * up, -forward)`,
--- gated on gas > 0.4 / brake < 0.1 / rolling forward). On the limiter the audio
--- box retries forever, so the car bucks. The flag is re-raised after our tick,
--- so both ends are patched instead: a patch holds for the whole frame.
local function setNodPatch(block)
    if not memoryUsable() or block == nodBlocked then return end
    mem.write(NOD_TEST_IMM, block and NOD_BLOCKED or NOD_ORIGINAL, 1, true)
    nodBlocked = block
end

local function setAcLoopPatch(block)
    if not memoryUsable() or block == acBlocked then return end
    local bytes = block and ACLOOP_BLOCK or ACLOOP_ORIG
    for i, b in ipairs(bytes) do
        mem.write(ACLOOP_FUNC + i - 1, b, 1, true)
    end
    acBlocked = block
end

--- Decides both patches for this tick. The nod is blocked by default and armed
--- for the length of a shift, so a real change still kicks the body. The audio
--- stub goes on only after the revs have been pinned a moment: m_AuGear only
--- climbs through the stubbed call and sets the engine note's pitch, so a
--- permanent stub would leave the note at first-gear pitch.
local function updatePatches(now)
    local armed = Gearbox.ShiftKick[0] and (now - shiftAt) < math.max(Gearbox.ShiftCut[0], 0.08)
    setNodPatch(not armed)

    if not Gearbox.QuietLimiter[0] then
        limiterSince = -1
        setAcLoopPatch(false)
        return
    end
    if state.driving and state.rpm >= 0.97 then
        if limiterSince < 0 then limiterSince = now end
        setAcLoopPatch((now - limiterSince) > 0.6)
    else
        limiterSince = -1
        setAcLoopPatch(false)
    end
end

--- Undoes both patches: whenever we are not driving the box, and from shutdown().
local function unpatchAll()
    setNodPatch(false)
    setAcLoopPatch(false)
    limiterSince = -1
end

--- Every tick from features' functionsToRun. Telemetry always (the speedometer
--- works with the stock automatic); takes the gearbox over only with Gearbox.Enable.
local function enforce()
    local car = playerDrivenVehicle()
    if not car then
        restore()
        unpatchAll()
        state.inVehicle, state.manual = false, false
        state.rpm = state.rpm * 0.85
        state.speedRaw, state.speedKmh, state.velUnits = 0.0, 0.0, 0.0
        -- clear the cues too, or a lit shift arrow stays while on foot
        state.driving, state.shiftUpCue, state.overRev = false, false, false
        return
    end

    local vehPtr = getCarPointer(car)
    if not vehPtr or vehPtr == 0 then
        restore()
        unpatchAll()
        state.inVehicle, state.manual = false, false
        state.speedRaw, state.speedKmh, state.velUnits = 0.0, 0.0, 0.0
        state.driving, state.shiftUpCue, state.overRev = false, false, false
        return
    end

    -- vehicle changed, or the game reassigned the handling block (model change /
    -- respawn): drop the old patch first
    if patchedVehPtr and patchedVehPtr ~= vehPtr then
        restore()
    end

    local atHandling, atGas, atGear, atFlags = vehicleFields(car, vehPtr)
    if not atHandling then return end
    local wantManual = Gearbox.Enable[0]
    if not wantManual then
        restore()
    elseif not patchedVehPtr then
        if takeOver(car, vehPtr) then
            gear = gearForSpeed(speedInGearUnits(car))
            shiftAt = -1
        end
    elseif tonumber(ffi.cast(CT.ptr, atHandling)[0]) ~= clonePtr then
        -- SetModelIndex handed it a fresh block; re-clone from that one.
        patchedVehPtr, patchedVehHandle, originalHandling = nil, nil, nil
        if takeOver(car, vehPtr) then
            gear = gearForSpeed(speedInGearUnits(car))
        end
    end

    local manual = patchedVehPtr == vehPtr
    local speedMs = getCarSpeed(car)          -- m/s, unsigned
    local vel = speedMs / UNITS_PER_MS        -- per-frame units: the gear table's own unit
    local gasPedal = ffi.cast(CT.f32, atGas)[0]
    -- CVehicle::vehicleFlags.bEngineOn (bit 4); SA-MP's SetVehicleParamsEx sets it
    local engineOn = isCarEngineOn(car)
    local now = os.clock()

    local hwGear
    if manual then
        local clutch = (now - clutchAt) < 0.15
        local shifting = Gearbox.AutoClutch[0] and (now - shiftAt) < Gearbox.ShiftCut[0]
        -- Neutral rides in first with no drive: the game has no neutral, and
        -- parking it in gear 0 would engage reverse ratios.
        hwGear = (gear == GEAR_REVERSE) and 0 or (gear == GEAR_NEUTRAL and 1 or gear)
        local disengaged = clutch or shifting or gear == GEAR_NEUTRAL

        applyGearTable(hwGear, disengaged)
        ffi.cast(CT.u8, atGear)[0] = hwGear
        -- with the code patch: while armed the flag must be up for the one nod
        local flags = ffi.cast(CT.u32, atFlags)
        if nodPending then
            flags[0] = bit.bor(flags[0], FLAG_AUDIO_CHANGING_GEAR)
            nodPending = false
        end

        -- see the header: no reverse thrust from the brake in a forward gear, no
        -- forward push from the throttle in R
        if Gearbox.RealisticReverse[0] and vel < 0.01 then
            if gear >= GEAR_NEUTRAL then
                pad.setKeyState(gkeys.vehicle.BRAKE, 0)
            else
                pad.setKeyState(gkeys.vehicle.ACCELERATE, 0)
            end
        end

        state.clutch, state.shifting = clutch, shifting
        state.rpm = state.rpm + (revTarget(gearTopSpeed(hwGear), vel, gasPedal, disengaged, engineOn, now) - state.rpm)
            * clamp(Gearbox.RevSmoothing[0], 0.01, 1.0)
        state.maxSpeedRaw = cloneTrans.m_MaxVelocity * UNITS_PER_MS
    else
        -- stock automatic: the game's gear, needle from the live handling block
        local handlingPtr = tonumber(ffi.cast(CT.ptr, atHandling)[0])
        hwGear = ffi.cast(CT.u8, atGear)[0]
        state.clutch, state.shifting = false, false
        if handlingPtr ~= 0 then
            local t = ffi.cast(CT.trans, handlingPtr + HANDLING_TRANS)
            numGears = t.m_nNumberOfGears
            hwGear = clamp(hwGear, 0, 5)
            -- the same model, with the ratio from the live block (the pristine
            -- snapshot exists only while we own the vehicle)
            local top = hwGear == 0 and math.abs(t.m_aGears[0].MaxVelocity) or t.m_aGears[hwGear].MaxVelocity
            state.rpm = state.rpm + (revTarget(top, vel, gasPedal, false, engineOn, now) - state.rpm)
                * clamp(Gearbox.RevSmoothing[0], 0.01, 1.0)
            state.maxSpeedRaw = t.m_MaxVelocity * UNITS_PER_MS
        end
        gear = hwGear == 0 and GEAR_REVERSE or hwGear
    end

    state.inVehicle = true
    state.manual    = manual
    state.gear      = gear
    state.hwGear    = hwGear
    state.numGears  = numGears
    state.gasPedal  = gasPedal
    state.velUnits  = vel
    -- a gear is connected: gates the shift lights and the upshift cue
    state.driving   = not (state.clutch or state.shifting) and gear ~= GEAR_NEUTRAL
    state.overRev   = state.driving and state.rpm >= 1.0
    state.shiftUpCue = state.driving and gear >= 1 and gear < numGears
        and state.rpm >= clamp(Gearbox.ShiftUpAt[0], 0.5, 1.0)
    state.speedRaw  = speedMs
    state.speedKmh  = speedMs * KMH_PER_MS
    -- The game publishes direction as the gear, not as a sign on the speed.
    state.reversing = hwGear == 0

    -- last, so the patch decision reads this tick's state; the stock automatic
    -- keeps the game's own gear-change feel
    if manual then
        updatePatches(now)
    else
        unpatchAll()
    end
end

-- ---------------------------------------------------------------------------
-- Driver controls
-- ---------------------------------------------------------------------------

local function gearLabel(g)
    if g == GEAR_REVERSE then return "R" end
    if g == GEAR_NEUTRAL then return "N" end
    return tostring(g)
end

--- Announce a shift, but only when the player asked for the chat spam.
local function announce(text, color)
    if Gearbox.ShiftMessages[0] then
        formattedAddChatMessage(text, color)
    end
end

--- Common tail of shiftUp/shiftDown. Returns false when the request was
--- refused so the caller can stay quiet.
local function selectGear(target)
    if target == gear then
        return false
    end
    -- Reverse is a gate, not a ratio: rolling into it at speed would spin the
    -- driveshaft the wrong way, so require a near standstill.
    if target == GEAR_REVERSE and state.speedKmh > Gearbox.ReverseMaxSpeed[0] then
        announce(("Too fast to select reverse (%.0f km/h)."):format(state.speedKmh), clr_YELLOW)
        return false
    end
    -- Over-rev guard: refuse any change into a driving gear that would turn the
    -- engine past its limiter (an upshift always passes; out of neutral may not).
    if Gearbox.BlockOverRev[0] and target > GEAR_NEUTRAL then
        local top = gearTopSpeed(target)
        if top > 1e-5 and (state.velUnits / top) > Gearbox.OverRevLimit[0] then
            announce(("Too fast for gear %d."):format(target), clr_YELLOW)
            return false
        end
    end
    gear = target
    shiftAt = os.clock()
    -- one nod on the next tick, so a real gear change still kicks the body
    nodPending = true
    return true
end

local function shiftUp()
    if not Gearbox.Enable[0] then
        formattedAddChatMessage("Manual transmission is off - enable it first.", clr_YELLOW)
        return
    end
    if not state.manual then return end
    -- Out of neutral, pick the gear matching road speed: a sequential box moves
    -- one gate, and first at speed is refused by the over-rev guard.
    local target
    if gear == GEAR_NEUTRAL then
        target = gearForSpeed(state.velUnits)
    else
        target = gear >= numGears and numGears or gear + 1
    end
    if selectGear(target) then
        announce(("Gear: {%06x}%s"):format(clr_REALGREEN, gearLabel(gear)))
    end
end

local function shiftDown()
    if not Gearbox.Enable[0] then
        formattedAddChatMessage("Manual transmission is off - enable it first.", clr_YELLOW)
        return
    end
    if not state.manual then return end
    local target = gear <= GEAR_REVERSE and GEAR_REVERSE or gear - 1
    if selectGear(target) then
        announce(("Gear: {%06x}%s"):format(clr_REALGREEN, gearLabel(gear)))
    end
end

--- The clutch is a hold: KeyDown re-fires every held frame, so a timestamp is
--- all the state; enforce() treats the clutch as in while it is fresh.
local function holdClutch()
    clutchAt = os.clock()
end

--- Toggle the whole feature. Returns the new state.
local function setEnabled(enabled)
    Gearbox.Enable[0] = enabled and true or false
    if not Gearbox.Enable[0] then
        restore()
    end
    return Gearbox.Enable[0]
end

--- Puts the vehicle's own handling block back. Must run on terminate/reload:
--- CVehicle keeps our buffer's address.
local function shutdown()
    restore()
    unpatchAll()
end

--- Test seam, not API: takeOver() can't run headless, so the host suite sets
--- the state it asserts against here.
function M._internalsForTest()
    return {
        -- The gear table a vehicle would have supplied. `gears` is indexed
        -- [0..n] where 0 is reverse, each entry {max = <per-frame units>}.
        setGearTable = function(n, gears) numGears, pristineGears = n, gears end,

        getGear = function() return gear end,
        setGear = function(g) gear = g end,

        -- settable: headless it is never populated, so asserting nil would be vacuous
        getPatch = function() return patchedVehPtr, patchedVehHandle, originalHandling end,
        setPatch = function(p, h, o) patchedVehPtr, patchedVehHandle, originalHandling = p, h, o end,

        getNodPending = function() return nodPending end,
        setNodPending = function(v) nodPending = v end,

        getClutchAt = function() return clutchAt end,
        setClutchAt = function(v) clutchAt = v end,

        revTarget = revTarget,
        idleWave = idleWave,
    }
end

M.GEAR_REVERSE   = GEAR_REVERSE
M.GEAR_NEUTRAL   = GEAR_NEUTRAL
M.KMH_PER_MS     = KMH_PER_MS
M.KMH_PER_MPH    = KMH_PER_MPH
M.enforce        = enforce
M.shiftUp        = shiftUp
M.shiftDown      = shiftDown
M.holdClutch     = holdClutch
M.selectGear     = selectGear
M.gearLabel      = gearLabel
M.setEnabled     = setEnabled
M.shutdown       = shutdown
M.getState       = function() return state end

return M
