--[[
    driving.gearbox - manual (sequential) transmission for the player's
    vehicle, plus the drivetrain telemetry driving.speedo renders.
    Loaded with require() into the same Lua state as the main script.

    WHY THIS IS NOT JUST "WRITE m_nCurrentGear"
    GTA's gearbox is fully automatic and cTransmission::CalculateDriveAcceleration
    (0x6D05E0) re-derives the gear from the current velocity on EVERY physics
    step: it loops `currentGear++` / `currentGear--` until the speed sits inside
    that gear's [ChangeDownVelocity, ChangeUpVelocity] band, and only then
    computes drive force. A gear written from Lua is therefore undone inside the
    same call and changes nothing. The only way to hold a gear is to change the
    band the game tests against.

    HOW IT WORKS
      1. tHandlingData is shared by every vehicle of a model, so the player's
         0xE0-byte handling block is cloned into a persistent ffi buffer and
         CVehicle::m_pHandlingData is repointed at the copy. Every edit below is
         then private to the vehicle being driven - traffic is untouched.
      2. Each tick the clone's gear table is reset to the pristine values and the
         selected gear alone gets ChangeUpVelocity = +INF / ChangeDownVelocity =
         -INF, so the auto-shift loop can no longer walk out of it.
      3. gear.MaxVelocity is deliberately left ALONE. The tail of
         CalculateDriveAcceleration already fades drive acceleration to zero once
         the speed passes it - that is a per-gear rev limiter the game ships
         with. Holding first at 120 km/h therefore bounces off the limiter
         instead of pulling, exactly like a real box, with no extra work here.
      4. Neutral / clutch / the post-shift torque cut zero the clone's
         m_EngineAcceleration: drive goes away while braking
         (m_fBrakeDeceleration, a different field) keeps working.
      5. Realistic reverse: at a standstill GTA turns the brake key into negative
         gas, which would reverse the car while first is engaged. With a forward
         gear selected the brake key is suppressed below 0.01 velocity - where
         CAutomobile::ProcessControlInputs returns brakePedal = 0 anyway, so
         nothing is lost - and R has to be selected to back up.

    Engine audio follows for free: CAEVehicleAudioEntity::ProcessVehicle reads
    the gear from m_nCurrentGear and the ratios through m_pHandlingData, so it
    sees the held gear and revs with it.

    De-globalized: everything is module-local and exported on M. The `Gearbox`
    config table lives in driving.lua and is read at call time (the entry
    owns the global, as autobind did before the split).

    SAFETY: the game stores our buffer's address in its own struct, so the
    original pointer MUST go back before this Lua state dies, or the vehicle is
    left dereferencing freed memory. The entry's onScriptTerminate calls
    M.shutdown() for exactly that reason (the entry calls it from onScriptTerminate), and
    restore() also runs on every vehicle change and on disable. All memory
    access is gated on MOONDEV - the headless dev runtime has no game process
    behind these addresses.
]]

local M = { _VERSION = '0.4.1' }  -- 0.4.1: the reverse-gear key release goes through akacross.pad

local ffi = require('ffi')
local bit = require('bit')
local mem = require('memory')
local gkeys = require('game.keys')
local pad = require('akacross.pad')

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

-- SPEED UNITS. Three of them are in play and mixing them up is the whole
-- reason the readout has to be this explicit:
--   * per-frame units - what the gear table (MaxVelocity / ChangeUpVelocity)
--     is expressed in, because SA's physics step is 1/50 s.
--   * m/s - what the GET_CAR_SPEED native returns:
--     `veh.m_vecMoveSpeed.Magnitude() * 50` (VehicleCommands.cpp GetCarSpeed).
--   * the number on the gauge - m/s times a display factor.
-- Speed is taken from the native rather than read out of m_vecMoveSpeed
-- directly: it is the same source every working SA speedometer uses, so the
-- figures match what players already have on screen, and it keeps this module
-- down to the struct offsets that the gearbox genuinely needs.
-- vehicleFlags bit 29, counting the bitfield from bIsLawEnforcer at bit 0.
-- "sounds like vehicle is changing gear" - but CAutomobile::ProcessControl
-- reads it PHYSICALLY too, see the patch notes below.
local FLAG_AUDIO_CHANGING_GEAR = 0x20000000

-- CODE PATCHES. Both were verified by disassembling this exact build
-- (1.0 US HOODLUM, md5 ab3bcfde711302c96140e65fbfebadf5); addresses agree with
-- gta-reversed. Both MUST be reverted by shutdown().
--
-- 1. CAutomobile::ProcessControl (0x6B1880) gates the gear-change body nod on
--    the audio flag:
--        6b24c2  mov  al, [esi+0x42B]
--        6b24c8  test al, 0x20          <- bAudioChangingGear
--        6b24d0  je   0x6b2693          <- skip the whole block
--    Clearing the flag from Lua does NOT work: the audio entity re-raises it
--    every frame, and our tick cannot be guaranteed to land between that and
--    the next physics read. Patching the test's immediate to 0 makes the
--    branch always skip, which is immune to frame ordering. (0x42B/0x20 is
--    corroborated by 0x6B210D `and byte [esi+0x42B], 0xDE`, the skipPhysics
--    path clearing bAudioChangingGear + bVehicleColProcessed together.)
local NOD_TEST_IMM = 0x6B24C9
local NOD_ORIGINAL = 0x20
local NOD_BLOCKED  = 0x00
--
-- 2. CAEVehicleAudioEntity::JustFinishedAccelerationLoop (0x4F5E50) is the
--    "has the acceleration sound looped, should I change gear" test. It has
--    exactly ONE caller, 0x4FC633, inside the player-vehicle engine path, and
--    that caller answers by stepping m_AuGear and raising the flag. Held on the
--    limiter, m_AuGear is immediately clamped back down by
--    `m_AuGear = clamp(min(RealGear, m_AuGear), 1, NumGears-1)`, so it fires
--    again, and again - the phantom shifting. Stubbing it to `return false`
--    stops the futile retry. __thiscall with no stack args, so a plain `ret`.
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
-- The clone buffer is allocated ONCE and never released: the game holds its
-- address, and LuaJIT's collector never moves an allocation, so a single
-- long-lived buffer removes any chance of the vehicle outliving it.
local cloneBuffer   = ffi.new("uint8_t[?]", HANDLING_SIZE)
local clonePtr      = tonumber(ffi.cast("uintptr_t", cloneBuffer))
local cloneTrans    = ffi.cast("ab_cTransmission*", ffi.cast("uint8_t*", cloneBuffer) + HANDLING_TRANS)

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

--- Vehicle speed in the per-frame unit the gear table uses, always positive.
--- Direction is not carried here - nothing downstream needs a signed speed,
--- and the game already publishes the direction as gear 0 (reverse).
local function speedInGearUnits(car)
    return getCarSpeed(car) / UNITS_PER_MS
end

--- True for anything whose gearbox a driver would plausibly row: cars, bikes
--- and quads. Helis/planes/boats keep the stock automatic - their "gears" are
--- an audio abstraction, not something you shift.
local function handlingIsShiftable(handlingPtr)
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

--- Give the vehicle its own handling block back. Safe to call at any time,
--- including when nothing is patched.
local function restore()
    -- doesVehicleExist FIRST: the vehicle can be gone by the time we notice we
    -- are no longer in it (blown up, streamed out, /veh removed), and touching
    -- a freed CVehicle to undo the patch would be a worse bug than the one this
    -- is preventing. If it is gone, so is the struct holding our pointer.
    if patchedVehPtr and originalHandling and memoryUsable()
        and patchedVehHandle and doesVehicleExist(patchedVehHandle)
    then
        -- Only put it back if the game is still looking at OUR buffer: a model
        -- change (CVehicle::SetModelIndex reassigns m_pHandlingData) means the
        -- game already moved on and this write would clobber its choice.
        local slot = ffi.cast("uint32_t*", patchedVehPtr + VEH_HANDLING)
        if tonumber(slot[0]) == clonePtr then
            slot[0] = originalHandling
        end
    end
    patchedVehPtr, patchedVehHandle, originalHandling = nil, nil, nil
end

--- Clone `vehPtr`'s handling block into our buffer and repoint the vehicle at
--- it. Returns false when the vehicle is not one we shift.
local function takeOver(car, vehPtr)
    local slot = ffi.cast("uint32_t*", vehPtr + VEH_HANDLING)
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

--- The forward gear whose band contains `fwd`, so engaging manual at speed (or
--- climbing into a moving car) picks up where the automatic left off instead of
--- slamming into first.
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

--- Where the rev needle should sit for `fwd` in `hwGear`: the position of the
--- speed inside that gear's velocity band, which is exactly what the ratios
--- encode. Idle is the floor so the needle never bottoms out with the engine
--- running.
--- Redline speed of a gear, in per-frame units. A gear's MaxVelocity IS its
--- ratio expressed as a road speed - the speed at which that gear is wound out
--- - which is exactly what turning road speed into engine speed needs.
--- Reverse's is negative (it encodes a direction), so take it as a magnitude.
local function gearTopSpeed(hwGear)
    local g = pristineGears[hwGear]
    if not g then
        return 0.0
    end
    return hwGear == 0 and math.abs(g.max) or g.max
end

--- Engine speed as a fraction of redline.
---
--- This is deliberately NOT a map of the gear's band [prev.max, this.max] onto
--- [idle, redline]. That was the first cut and it reads wrong on the road: a
--- driver who short-shifts sits BELOW prev.max for the whole lower half of the
--- gear, so the needle clamps flat at idle and then leaps once it crosses the
--- boundary. In-game frames showed exactly that - 148 mph in top read idle,
--- 170 mph read 5500.
---
--- Engine speed is road speed over the gear ratio, so the honest form is
--- `vel / gearTopSpeed`: continuous over the whole gear, 1.0 exactly at the
--- limiter, and half-speed in a gear reads half revs. Lugging a high gear now
--- reads low instead of pinned, which is the feedback that makes a manual box
--- legible in the first place.
local function revTargetFor(hwGear, vel, gasPedal, disengaged)
    local idle = Gearbox.IdleRpm[0]
    if disengaged then
        -- Nothing driving the wheels, so the needle answers the throttle. It
        -- stops short of the limiter on purpose: the shift lights are a
        -- road-speed cue, and blipping in neutral must not set them off.
        local ceiling = clamp(Gearbox.FreeRevCeiling[0], idle + 0.05, 0.99)
        return idle + (ceiling - idle) * clamp(math.abs(gasPedal), 0, 1)
    end
    local top = gearTopSpeed(hwGear)
    if top <= 1e-5 then
        return idle
    end
    -- Allowed slightly past 1.0 so sitting on the limiter is visibly ON the
    -- stop rather than merely near it; the gauge clamps for drawing.
    return clamp(math.max(idle, vel / top), 0.0, 1.08)
end

--- Suppress the game's phantom gear changes while the manual box is engaged.
---
--- The audio entity runs a SECOND, independent gearbox: m_AuGear, stepped by
--- its own acceleration sound loop rather than by m_nCurrentGear. Every time it
--- decides it shifted it raises vehicleFlags.bAudioChangingGear - and that flag
--- is not cosmetic. CAutomobile::ProcessControl consumes it physically and
--- answers with `ApplyTurnForce(min(turnMass, 2500) * -0.008 * up, -forward)`,
--- the body nod on a gear change, gated on gas > 0.4 / brake < 0.1 / rolling
--- forward. Hold a gear on the limiter and the audio box keeps trying to
--- upshift - `m_AuGear = clamp(min(RealGear, m_AuGear), 1, NumGears-1)` drags it
--- straight back down, so it retries forever - and the nod fires with it. That
--- is the bucking, and the shift sounds that come with it.
---
--- Clearing the flag from Lua is not enough (it gets re-raised after our tick,
--- before the next physics read), so both ends are patched instead. A patch is
--- in force for the whole frame, which makes it immune to where our tick lands.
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

--- Decide both patches for this tick.
---
--- The nod is blocked by default and armed for the length of the shift, so a
--- real gear change still kicks the body the way the stock game does - the
--- window is the shift itself rather than one frame, because our tick is not
--- guaranteed to be the one physics reads.
---
--- The audio stub is narrower: it only goes on once the revs have been pinned
--- for a moment. m_AuGear can ONLY climb through the call being stubbed, and
--- the frequency of the engine note is taken from m_AuGear, so blocking it
--- permanently would ratchet the note down to first-gear pitch and leave it
--- there. Gating on a dwell lets it climb normally through ordinary driving and
--- only silences the retry once the car is genuinely stuck against the limiter.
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

--- Undo both patches. Called whenever we are not driving the box, and by
--- shutdown() - leaving either in place would break the game's gear feel and
--- engine audio for the rest of the session.
local function unpatchAll()
    setNodPatch(false)
    setAcLoopPatch(false)
    limiterSince = -1
end

--- Runs every tick from features' functionsToRun. Always refreshes telemetry
--- (the speedometer works with the stock automatic box too); only takes the
--- gearbox over while Gearbox.Enable is set.
local function enforce()
    local car = playerDrivenVehicle()
    if not car then
        restore()
        unpatchAll()
        state.inVehicle, state.manual = false, false
        state.rpm = state.rpm * 0.85
        state.speedRaw, state.speedKmh, state.velUnits = 0.0, 0.0, 0.0
        -- Clear the cues too, or the gauge keeps a lit shift arrow from the
        -- last shift for as long as the player is out of the car.
        state.driving, state.shiftUpCue, state.overRev = false, false, false
        return
    end

    local vehPtr = getCarPointer(car)
    if not vehPtr or vehPtr == 0 then
        restore()
        unpatchAll()
        state.inVehicle, state.manual = false, false
        return
    end

    -- Vehicle changed, or the game reassigned the handling block under us
    -- (model change / respawn): drop the old patch before touching the new one.
    if patchedVehPtr and patchedVehPtr ~= vehPtr then
        restore()
    end

    local wantManual = Gearbox.Enable[0]
    if not wantManual then
        restore()
    elseif not patchedVehPtr then
        if takeOver(car, vehPtr) then
            gear = gearForSpeed(speedInGearUnits(car))
            shiftAt = -1
        end
    elseif tonumber(ffi.cast("uint32_t*", vehPtr + VEH_HANDLING)[0]) ~= clonePtr then
        -- SetModelIndex handed it a fresh block; re-clone from that one.
        patchedVehPtr, patchedVehHandle, originalHandling = nil, nil, nil
        if takeOver(car, vehPtr) then
            gear = gearForSpeed(speedInGearUnits(car))
        end
    end

    local manual = patchedVehPtr == vehPtr
    local speedMs = getCarSpeed(car)          -- m/s, unsigned
    local vel = speedMs / UNITS_PER_MS        -- per-frame units: the gear table's own unit
    local gasPedal = ffi.cast("float*", vehPtr + VEH_GAS_PEDAL)[0]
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
        ffi.cast("uint8_t*", vehPtr + VEH_CURRENT_GEAR)[0] = hwGear
        -- Belt and braces alongside the code patch: while armed we WANT the
        -- flag up so the one nod we allow actually has something to fire on.
        local flags = ffi.cast("uint32_t*", vehPtr + VEH_FLAGS)
        if nodPending then
            flags[0] = bit.bor(flags[0], FLAG_AUDIO_CHANGING_GEAR)
            nodPending = false
        end

        -- See the header: with a forward gear engaged the brake key must not
        -- become reverse thrust, and in R the throttle must not push forward.
        if Gearbox.RealisticReverse[0] and vel < 0.01 then
            if gear >= GEAR_NEUTRAL then
                pad.setKeyState(gkeys.vehicle.BRAKE, 0)
            else
                pad.setKeyState(gkeys.vehicle.ACCELERATE, 0)
            end
        end

        state.clutch, state.shifting = clutch, shifting
        state.rpm = state.rpm + (revTargetFor(hwGear, vel, gasPedal, disengaged) - state.rpm)
            * clamp(Gearbox.RevSmoothing[0], 0.01, 1.0)
        state.maxSpeedRaw = cloneTrans.m_MaxVelocity * UNITS_PER_MS
    else
        -- Stock automatic: read the game's gear and derive the needle from the
        -- live handling block, which we are not allowed to keep a copy of.
        local handlingPtr = tonumber(ffi.cast("uint32_t*", vehPtr + VEH_HANDLING)[0])
        hwGear = ffi.cast("uint8_t*", vehPtr + VEH_CURRENT_GEAR)[0]
        state.clutch, state.shifting = false, false
        if handlingPtr ~= 0 then
            local t = ffi.cast("ab_cTransmission*", handlingPtr + HANDLING_TRANS)
            numGears = t.m_nNumberOfGears
            hwGear = clamp(hwGear, 0, 5)
            -- Same road-speed-over-gear-ratio model as revTargetFor; that one
            -- reads the pristine snapshot, which only exists while we own the
            -- vehicle, so the stock path takes the ratio from the live block.
            local top  = hwGear == 0 and math.abs(t.m_aGears[0].MaxVelocity) or t.m_aGears[hwGear].MaxVelocity
            local idle = Gearbox.IdleRpm[0]
            local target = top > 1e-5
                and clamp(math.max(idle, vel / top), 0.0, 1.08)
                or idle
            state.rpm = state.rpm + (target - state.rpm) * clamp(Gearbox.RevSmoothing[0], 0.01, 1.0)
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
    -- Driving = a forward/reverse gear is actually connected. The shift lights
    -- and the upshift cue hang off this so neither can fire while the box is in
    -- neutral, the clutch is in, or the shift cut is still open.
    state.driving   = not (state.clutch or state.shifting) and gear ~= GEAR_NEUTRAL
    state.overRev   = state.driving and state.rpm >= 1.0
    state.shiftUpCue = state.driving and gear >= 1 and gear < numGears
        and state.rpm >= clamp(Gearbox.ShiftUpAt[0], 0.5, 1.0)
    state.speedRaw  = speedMs
    state.speedKmh  = speedMs * KMH_PER_MS
    -- The game publishes direction as the gear, not as a sign on the speed.
    state.reversing = hwGear == 0

    -- Last, so the patch decision reads this tick's freshly published state.
    -- On the stock automatic the game's own gear-change feel is correct and
    -- must be left exactly as it is.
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
    -- Money-shift guard. Dropping a gear at speed asks the engine to turn past
    -- its limiter; a real sequential box refuses the gate and so does this one.
    -- Checked for ANY change into a driving gear, not just downshifts: an
    -- upshift always lowers revs so it passes for free, but re-engaging out of
    -- neutral does not, and that path would otherwise slam first gear in at
    -- whatever speed the car happened to be coasting.
    if Gearbox.BlockOverRev[0] and target > GEAR_NEUTRAL then
        local top = gearTopSpeed(target)
        if top > 1e-5 and (state.velUnits / top) > Gearbox.OverRevLimit[0] then
            announce(("Too fast for gear %d."):format(target), clr_YELLOW)
            return false
        end
    end
    gear = target
    shiftAt = os.clock()
    -- One nod on the next tick, so a real gear change still kicks the body the
    -- way the stock game does - see applyShiftNod.
    nodPending = true
    return true
end

local function shiftUp()
    if not Gearbox.Enable[0] then
        formattedAddChatMessage("Manual transmission is off - enable it first.", clr_YELLOW)
        return
    end
    if not state.manual then return end
    -- Out of neutral, pick the gear that matches the road speed rather than
    -- stepping to first. A sequential box only ever moves one gate, so coasting
    -- in neutral at speed would otherwise leave the driver stuck: first is the
    -- only gear reachable and the over-rev guard correctly refuses it.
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

--- The clutch bind is a HOLD: its keybind type is KeyDown, which re-fires every
--- frame the key is down, so a timestamp is all the state needed. enforce()
--- treats the clutch as in while the stamp is fresh.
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

--- Put the vehicle's own handling block back. MUST run on script terminate /
--- reload: the game keeps our buffer address in CVehicle, and this Lua state
--- (and the buffer with it) is about to go away.
local function shutdown()
    restore()
    unpatchAll()
end

--- TEST SEAM. Not part of the module's API and not called anywhere in the mod.
---
--- Everything below is filled from a real vehicle's handling block by
--- takeOver(), which cannot run headless: all memory access is gated on
--- MOONDEV, so with no game process there is no gear table, no patched
--- pointer, and nothing for the host suite to assert against.
---
--- Exposing it as one accessor rather than a setter per field keeps the
--- module's surface to a single key, and keeps the arrangement explicit: the
--- suite says what state it is creating instead of reaching into closures.
--- Same intent as wanted.ui's `_setAvailableForTest`.
function M._internalsForTest()
    return {
        -- The gear table a vehicle would have supplied. `gears` is indexed
        -- [0..n] where 0 is reverse, each entry {max = <per-frame units>}.
        setGearTable = function(n, gears) numGears, pristineGears = n, gears end,

        getGear = function() return gear end,
        setGear = function(g) gear = g end,

        -- The handling-pointer bookkeeping restore() is responsible for
        -- clearing. Tests must be able to SET it: headless it is never
        -- populated, so asserting it ends up nil would otherwise be vacuous.
        getPatch = function() return patchedVehPtr, patchedVehHandle, originalHandling end,
        setPatch = function(p, h, o) patchedVehPtr, patchedVehHandle, originalHandling = p, h, o end,

        getNodPending = function() return nodPending end,
        setNodPending = function(v) nodPending = v end,

        getClutchAt = function() return clutchAt end,
        setClutchAt = function(v) clutchAt = v end,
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
