--[[
    akacross.pad - direct CPad access via FFI.

    WHY THIS EXISTS
    ---------------
    MoonLoader's setGameKeyState / getPadState / isButtonPressed go through the
    opcode layer for what are, in the game, plain int16 loads and stores inside
    CPad. For an input spammer that runs every frame the call overhead is real,
    but the bigger problem is that setGameKeyState can only touch NewState.

    Half of GTA's input API is edge based:

        BUTTON_IS_DOWN(b)    == NewState.b
        BUTTON_IS_PRESSED(b) == NewState.b && !OldState.b     <- the edge

    and CPad::Update (0x541C40) begins each frame with `OldState = NewState`.
    So if you hold a button by writing NewState every frame, the next frame's
    OldState copies your held value and the edge never fires again. That is why
    scripts that spam sprint have to write 255, wait a frame or ten, write 0,
    wait again: they are manufacturing the edge out of NewState alone, and they
    pay one or more frames per tap for it.

    Writing OldState directly removes that. Clear OldState[b] and set
    NewState[b] in the same tick and the button reads as "just pressed" on that
    frame, every frame, with no off-frame in between. That is the fastest tap
    rate the game can observe, and it costs one store extra.

    LAYOUT SOURCE
    -------------
    All offsets come from gta-reversed (source/game_sa/Pad.h,
    ControllerState.h, Scripts/RunningScript.cpp):

        CPad::Pads              0xB73458   (CPad[2], sizeof(CPad) == 0x134)
        CPad::NewState          +0x000     CControllerState, 0x30 bytes
        CPad::OldState          +0x030
        CPad::Mode              +0x10A
        CPad::DisablePlayerControls +0x10E
        CPad::JustOutOfFrontEnd +0x117

    CControllerState is 24 consecutive int16 fields, and eButtonId (the key
    argument of opcodes 00E1 / 00E2 and of setGameKeyState) indexes the first
    20 of them in order, so button id N is simply the Nth int16. That is
    literally what CRunningScript::GetPadState (0x485B10) does with a switch.

    A pressed button is 255 in vanilla (ControllerConfigManager writes 255);
    anything non zero works, since the game only tests for truth.

    MOVEMENT LOCK
    -------------
    lockMovement() is the other half: instead of injecting input, hold every
    movement field at zero. MoonLoader's lockPlayerControl sets
    CPad::DisablePlayerControls, which the game itself honours but which also
    kills the pause menu and is a single global flag several scripts fight
    over. Zeroing NewState leaves Mode, Start and the camera axes alone, so
    the player can still look around and pause while being unable to move,
    shoot or switch weapons.

    It must be re-applied every frame, because CPad::Update refills NewState
    from the real device. Mouse buttons live outside CPad entirely, in
    CMouseControllerState (0xB73418), and are cleared alongside; the x/y/z
    deltas are left alone so mouse look keeps working. Weapon cycling comes in
    through the wheel *before* NewState, via CControllerConfigManager, so it
    needs the game's own bDisablePlayerCycleWeapon flag - saved on the way in
    and restored on release, since it is not ours to own.

    CAMERA LOOK
    -----------
    Camera look is a separate input path with two branches, and only one of
    them is a button. CCam::Process_1rstPersonPedOnPC (0x50EB70),
    Process_Rocket (0x511B50) and the two the reversal has not reached yet,
    Process_FollowPedWithMouse (0x50F970) and Process_FollowCar_SA (0x5245B0),
    all do the same thing:

        amountMouseMoved = CPad::NewMouseControllerState.GetAmountMouseMoved()
        if (!amountMouseMoved.IsZero()) {
            m_fHorizontalAngle += -3.0f * moved.x * fov * m_fMouseAccelHorzntl
            m_fVerticalAngle   += +4.0f * moved.y * fov * m_fMouseAccelVertical
        } else {
            ... pad->LookAroundLeftRight(ped) / LookAroundUpDown(ped)
        }

    Note what the mouse branch does NOT check: DisablePlayerControls. The stick
    branch does - CPad::LookAroundLeftRight (0x540BD0) and LookAroundUpDown
    (0x540CC0) both open with `if (DisablePlayerControls) return 0`. So
    MoonLoader's lockPlayerControl, which is just that flag, stops gamepad and
    keyboard look and leaves mouse look running at full speed. There is no
    camera-side flag for it either; CCamera has no "look disabled" bool, only
    the m_fMouseAccel* sensitivity pair the options menu writes.

    lockCameraLook() therefore works on the input, zeroing the mouse delta and
    the right stick before the camera reads them. Frame order in CGame::Process
    (0x53BEE0) is what makes that safe:

        CPad::UpdatePads()      <- fills NewMouseControllerState
        CTheScripts::Process()  <- the script tick lands here
        CWorld::Process()       <- ped tasks read NewState (why sprint works)
        TheCamera.Process()     <- reads the mouse delta

    Both locks must therefore be driven from the script thread (main / wait(0)),
    not from a render callback like onDrawFrame, which runs after all of this
    and would write values the frame has already consumed.
]]

local ffi = require 'ffi'

local M = { _VERSION = '0.4.1' }

if not pcall(ffi.typeof, 'acp_Pad') then
    ffi.cdef[[
        typedef union {
            struct {
                int16_t LeftStickX;      // 0x00
                int16_t LeftStickY;      // 0x02
                int16_t RightStickX;     // 0x04
                int16_t RightStickY;     // 0x06
                int16_t LeftShoulder1;   // 0x08
                int16_t LeftShoulder2;   // 0x0A
                int16_t RightShoulder1;  // 0x0C
                int16_t RightShoulder2;  // 0x0E
                int16_t DPadUp;          // 0x10
                int16_t DPadDown;        // 0x12
                int16_t DPadLeft;        // 0x14
                int16_t DPadRight;       // 0x16
                int16_t Start;           // 0x18
                int16_t Select;          // 0x1A
                int16_t ButtonSquare;    // 0x1C
                int16_t ButtonTriangle;  // 0x1E
                int16_t ButtonCross;     // 0x20
                int16_t ButtonCircle;    // 0x22
                int16_t ShockButtonL;    // 0x24
                int16_t ShockButtonR;    // 0x26
                int16_t m_bChatIndicated;      // 0x28
                int16_t m_bPedWalk;            // 0x2A
                int16_t m_bVehicleMouseLook;   // 0x2C
                int16_t m_bRadioTrackSkip;     // 0x2E
            };
            int16_t btn[24];
        } acp_ControllerState;

        typedef struct {
            acp_ControllerState NewState;          // 0x000
            acp_ControllerState OldState;          // 0x030
            int16_t  SteeringLeftRightBuffer[10];  // 0x060
            int32_t  DrunkDrivingBufferUsed;       // 0x074
            acp_ControllerState PCTempKeyState;    // 0x078
            acp_ControllerState PCTempJoyState;    // 0x0A8
            acp_ControllerState PCTempMouseState;  // 0x0D8
            char     Phase;                        // 0x108
            int16_t  Mode;                         // 0x10A
            int16_t  ShakeDur;                     // 0x10C
            uint16_t DisablePlayerControls;        // 0x10E
            char     ShakeFreq;                    // 0x110
            char     bHornHistory[5];              // 0x111
            char     iCurrHornHistory;             // 0x116
            char     JustOutOfFrontEnd;            // 0x117
            char     bApplyBrakes;                 // 0x118
            char     bDisablePlayerEnterCar;       // 0x119
            char     bDisablePlayerDuck;           // 0x11A
            char     bDisablePlayerFireWeapon;     // 0x11B
            char     bDisablePlayerFireWeaponWithL1; // 0x11C
            char     bDisablePlayerCycleWeapon;    // 0x11D
            char     bDisablePlayerJump;           // 0x11E
            char     bDisablePlayerDisplayVitalStats; // 0x11F
            uint32_t LastTimeTouched;              // 0x120
            int32_t  AverageWeapon;                // 0x124
            int32_t  AverageEntries;               // 0x128
            float    NoShakeBeforeThis;            // 0x12C
            char     NoShakeFreq;                  // 0x130
            char     _pad131[3];
        } acp_Pad;                                 // 0x134

        typedef struct {
            uint8_t lmb;        // 0x00
            uint8_t rmb;        // 0x01
            uint8_t mmb;        // 0x02
            uint8_t wheelUp;    // 0x03
            uint8_t wheelDown;  // 0x04
            uint8_t bmx1;       // 0x05  side button 1
            uint8_t bmx2;       // 0x06  side button 2
            char    _pad07;
            float   z;          // 0x08  wheel delta
            float   x;          // 0x0C  horizontal delta
            float   y;          // 0x10  vertical delta
        } acp_MouseControllerState;                // 0x14
    ]]
end

assert(ffi.sizeof('acp_ControllerState') == 0x30, 'acp_ControllerState size mismatch')
assert(ffi.sizeof('acp_Pad') == 0x134, 'acp_Pad size mismatch')
assert(ffi.sizeof('acp_MouseControllerState') == 0x14, 'acp_MouseControllerState size mismatch')

-- CPad::Pads, 0xB73458
local pads = ffi.cast('acp_Pad*', 0xB73458)

-- CPad::NewMouseControllerState, 0xB73418. One global device, not per pad.
local mouseState = ffi.cast('acp_MouseControllerState*', 0xB73418)

-- The other two thirds of the rotation CPad::UpdateMouse (0x53F3C0) performs:
--
--     Temp  <- DirectInput, raw, this frame
--     Old   <- New
--     New   <- Temp
--
-- New is the one everything reads and therefore the one anything suppressing
-- input will have zeroed. Temp is the same frame's value before that happened,
-- which makes the pair a diagnostic: deltas in Temp with zeroes in New means
-- something downstream is eating the mouse, and deltas in both means the mouse
-- is fine and the camera is being driven from somewhere else entirely.
local mouseTemp = ffi.cast('acp_MouseControllerState*', 0xB73404)
local mouseOld  = ffi.cast('acp_MouseControllerState*', 0xB7342C)

-- CCamera::m_fMouseAccelVertical (0xB6EC18) and m_fMouseAccelHorzntl
-- (0xB6EC1C). Statics, not members of TheCamera.
--
-- The horizontal one is shared ground and this module is not its owner.
-- akacross.settings maps it as `mouseSensitivity`, because the Options
-- screen's Mouse Sensitivity slider is literally this float (0x5735EA) and it
-- is the one of the pair that CMenuManager saves to gta_sa.set. Reading it
-- here is free; writing it is what setMouseSensitivity below warns about, and
-- nothing in the suite does. sensitivity.lua scales the per-frame look delta
-- instead and never touches either address.
local mouseAccelV = ffi.cast('float*', 0xB6EC18)
local mouseAccelH = ffi.cast('float*', 0xB6EC1C)

M.MAX_PADS = 2
M.PRESSED  = 255

-- Direction reported by getSniperZoomMode.
M.ZOOM = { OUT = 0, IN = 1 }

-- eButtonId, from Scripts/RunningScript.h. These are the values the 00E1 /
-- 00E2 opcodes and setGameKeyState take.
M.BUTTON = {
    LEFT_STICK_X    = 0,
    LEFT_STICK_Y    = 1,
    RIGHT_STICK_X   = 2,
    RIGHT_STICK_Y   = 3,
    LEFT_SHOULDER1  = 4,
    LEFT_SHOULDER2  = 5,
    RIGHT_SHOULDER1 = 6,
    RIGHT_SHOULDER2 = 7,
    DPAD_UP         = 8,
    DPAD_DOWN       = 9,
    DPAD_LEFT       = 10,
    DPAD_RIGHT      = 11,
    START           = 12,
    SELECT          = 13,
    SQUARE          = 14,
    TRIANGLE        = 15,
    CROSS           = 16,
    CIRCLE          = 17,
    LEFTSHOCK       = 18,
    RIGHTSHOCK      = 19,
}

-- The four CControllerState fields past eButtonId. They sit in the same int16
-- array, but the 00E1 / 00E2 opcodes cannot address them, so they are kept out
-- of M.BUTTON - everything above RIGHTSHOCK is rejected by setKeyState and the
-- other button helpers on purpose. Reach them through getPad() or the raw
-- index, as lockMovement does.
M.FIELD = {
    CHAT_INDICATED     = 20,
    PED_WALK           = 21,
    VEHICLE_MOUSE_LOOK = 22,
    RADIO_TRACK_SKIP   = 23,
}

--- CPad::GetPad (0x53FB70). Returns the raw cdata pad, for callers that want
--- to poke fields this module does not wrap.
---@param index number|nil pad index, 0 or 1 (default 0)
---@return ffi.cdata* acp_Pad*
function M.getPad(index)
    index = index or 0
    if index < 0 or index >= M.MAX_PADS then index = 0 end
    return pads + index
end

--- CRunningScript::GetPadState (0x485B10), the 00E2 opcode.
--- Raw NewState read, no control-disable filtering, exactly like the game.
---@param player number player index (pad index)
---@param key number eButtonId
---@return number int16 state
function M.getPadState(player, key)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return 0 end
    return M.getPad(player).NewState.btn[key]
end

--- Previous frame's value of a button. CPad::Update opens each frame with
--- `OldState = NewState`, so this is what NewState held when the last pad
--- refresh happened, and it doubles as a way to tell whether a refresh has
--- happened since you last wrote NewState yourself.
---@param player number player index (pad index)
---@param key number eButtonId
---@return number int16 state
function M.getPadOldState(player, key)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return 0 end
    return M.getPad(player).OldState.btn[key]
end

--- COMMAND_IS_BUTTON_PRESSED (0x00E1). Despite the name this is "is button
--- down", not "just pressed": GetPadState(...) && !GetPad(0)->JustOutOfFrontEnd.
---@param player number player index (pad index)
---@param key number eButtonId
---@return boolean
function M.isButtonPressed(player, key)
    return M.getPadState(player, key) ~= 0 and pads[0].JustOutOfFrontEnd == 0
end

--- True edge test, BUTTON_IS_PRESSED: down now and up last frame. This is what
--- the sprint / accelerate tap counters actually consume.
---@param player number player index (pad index)
---@param key number eButtonId
---@return boolean
function M.isButtonJustPressed(player, key)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return false end
    local pad = M.getPad(player)
    return pad.NewState.btn[key] ~= 0 and pad.OldState.btn[key] == 0
end

--- setGameKeyState equivalent: writes NewState only. Same semantics as the
--- MoonLoader native, just without the opcode round trip.
---@param key number eButtonId
---@param state number int16 value, 255 for a normal press
---@param padIndex number|nil default 0
function M.setKeyState(key, state, padIndex)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return end
    M.getPad(padIndex).NewState.btn[key] = state
end

--- Force a "just pressed" edge for this frame: NewState set, OldState cleared.
--- One call per frame gives one tap per frame, the fastest rate the game can
--- see, with no released frame in between. This is the reason this module
--- exists; setGameKeyState cannot express it.
---@param key number eButtonId
---@param state number|nil int16 value, default 255
---@param padIndex number|nil default 0
function M.setKeyJustDown(key, state, padIndex)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return end
    local pad = M.getPad(padIndex)
    pad.OldState.btn[key] = 0
    pad.NewState.btn[key] = state or M.PRESSED
end

--- Release a button in both states so nothing reads it as down or as an edge.
---@param key number eButtonId
---@param padIndex number|nil default 0
function M.clearKey(key, padIndex)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return end
    local pad = M.getPad(padIndex)
    pad.NewState.btn[key] = 0
    pad.OldState.btn[key] = 0
end

--- CPad::Mode, the control setup the player picked in the options menu.
---@param padIndex number|nil default 0
---@return number
function M.getMode(padIndex)
    return M.getPad(padIndex).Mode
end

--- CPad::DisablePlayerControls (0x10E). Non zero means GetSprint, GetAccelerate
--- and friends all return 0 no matter what is in NewState, so spamming input
--- during a cutscene or a garage transition is wasted work.
---@param padIndex number|nil default 0
---@return boolean
function M.areControlsDisabled(padIndex)
    return M.getPad(padIndex).DisablePlayerControls ~= 0
end

--- Which button CPad::GetSprint (0x5407A0) reads under the current Mode.
--- Modes 0, 1 and 3 use Cross; mode 2 uses Circle.
--- NOTE: in SA the mode 2 branch is unreachable. CPad::Mode is written in
--- exactly one place in the whole game, `pad.Mode = 0` in CPad::Initialise
--- (0x541D90), and nothing ever changes it - the switch is III/VC leftovers
--- from when the Controller Setup menu offered four button configurations.
--- Keyboard vs gamepad is CMenuManager::m_ControlMethod, which is unrelated:
--- CControllerConfigManager funnels every input device into the same
--- CControllerState field. This is kept because reading Mode costs one load
--- and makes the mapping explicit, not because it can currently fire.
---@param padIndex number|nil default 0
---@return number eButtonId
function M.sprintButton(padIndex)
    return M.getMode(padIndex) == 2 and M.BUTTON.CIRCLE or M.BUTTON.CROSS
end

--- Which button CPad::GetAccelerate (0x5403F0) reads under the current Mode.
--- Modes 0, 1 and 2 use Cross; mode 3 uses the right stick Y axis instead, in
--- which case there is no button to tap and this returns nil.
---@param padIndex number|nil default 0
---@return number|nil eButtonId
function M.accelerateButton(padIndex)
    if M.getMode(padIndex) == 3 then return nil end
    return M.BUTTON.CROSS
end

-- Sniper zoom is not a CPad field, it is a pair of predicates over NewState,
-- and the pair does not agree with itself on which button means what:
--
--                          modes 0, 1, 3                mode 2
--     SniperZoomIn    LeftShoulder2  || Square       Triangle
--     SniperZoomOut   RightShoulder2 || Cross        Square
--
-- Square is zoom IN in the common modes and zoom OUT in mode 2, which is the
-- reason to read these through named helpers rather than testing the buttons
-- by hand. Both functions open with the same DisablePlayerControls guard as
-- the rest of CPad, and both return false for any Mode above 3.
--
-- Reimplemented rather than called. The originals are __thiscall bools, and
-- their mode 2 branch ends in `setne al` over an EAX that still holds Mode
-- from the `movzx` above it, so the return is 2 or 3 in the false case and
-- only AL is meaningful. Reading it back as an int32 through ffi.cast gets
-- that wrong; five int16 loads in Lua cannot.

--- CPad::SniperZoomIn (0x540B30).
---@param padIndex number|nil default 0
---@return boolean
function M.sniperZoomIn(padIndex)
    local pad = M.getPad(padIndex)
    if pad.DisablePlayerControls ~= 0 then return false end
    local mode = pad.Mode
    if mode == 2 then return pad.NewState.ButtonTriangle ~= 0 end
    if mode > 3 or mode < 0 then return false end
    return pad.NewState.LeftShoulder2 ~= 0 or pad.NewState.ButtonSquare ~= 0
end

--- CPad::SniperZoomOut (0x540B80).
---@param padIndex number|nil default 0
---@return boolean
function M.sniperZoomOut(padIndex)
    local pad = M.getPad(padIndex)
    if pad.DisablePlayerControls ~= 0 then return false end
    local mode = pad.Mode
    if mode == 2 then return pad.NewState.ButtonSquare ~= 0 end
    if mode > 3 or mode < 0 then return false end
    return pad.NewState.RightShoulder2 ~= 0 or pad.NewState.ButtonCross ~= 0
end

--- Which way the sniper scope is being zoomed this frame, if either.
--- Out wins a tie, which is reachable: in modes 0, 1 and 3 nothing stops
--- LeftShoulder2 and Cross being down together, and the game itself resolves
--- that the same way, by testing zoom out first.
---@param padIndex number|nil default 0
---@return boolean zooming
---@return number|nil direction M.ZOOM.OUT or M.ZOOM.IN
function M.getSniperZoomMode(padIndex)
    if M.sniperZoomOut(padIndex) then return true, M.ZOOM.OUT end
    if M.sniperZoomIn(padIndex) then return true, M.ZOOM.IN end
    return false
end

--- CPad::NewMouseControllerState (0xB73418), for callers that want the raw
--- buttons or the frame's x / y / z deltas.
---@return ffi.cdata* acp_MouseControllerState*
function M.getMouse()
    return mouseState
end

--- CPad::TempMouseControllerState (0xB73404), the raw DirectInput read for
--- this frame before it is copied into New. Compare it against getMouse() to
--- tell "the mouse is not being read" from "something zeroed the delta".
---@return ffi.cdata* acp_MouseControllerState*
function M.getMouseTemp()
    return mouseTemp
end

--- CPad::OldMouseControllerState (0xB7342C), last frame's New.
---@return ffi.cdata* acp_MouseControllerState*
function M.getMouseOld()
    return mouseOld
end

--- Zero the seven mouse buttons for this frame. The x / y / z deltas are left
--- alone, so camera look and the wheel's own movement still register.
function M.clearMouseButtons()
    mouseState.lmb = 0
    mouseState.rmb = 0
    mouseState.mmb = 0
    mouseState.wheelUp = 0
    mouseState.wheelDown = 0
    mouseState.bmx1 = 0
    mouseState.bmx2 = 0
end

-- Every field lockMovement zeroes. Deliberately absent: RIGHT_STICK_X/Y (the
-- camera), START (the pause menu), CHAT_INDICATED and VEHICLE_MOUSE_LOOK.
local B = M.BUTTON
local MOVEMENT_FIELDS = {
    B.LEFT_STICK_X, B.LEFT_STICK_Y,
    B.LEFT_SHOULDER1, B.LEFT_SHOULDER2, B.RIGHT_SHOULDER1, B.RIGHT_SHOULDER2,
    B.DPAD_UP, B.DPAD_DOWN, B.DPAD_LEFT, B.DPAD_RIGHT,
    B.SELECT, B.SQUARE, B.TRIANGLE, B.CROSS, B.CIRCLE,
    B.LEFTSHOCK, B.RIGHTSHOCK,
    M.FIELD.PED_WALK, M.FIELD.RADIO_TRACK_SKIP,
}

-- padIndex -> the pad's own bDisablePlayerCycleWeapon, saved on the frame the
-- lock went on. nil means that pad is not locked.
local savedCycleWeapon = {}

--- Hold the player still. Call every frame with `true` for as long as the lock
--- should hold - CPad::Update refills NewState from the real device, so a
--- single call locks a single frame - then once with `false` to release.
--- Releasing restores bDisablePlayerCycleWeapon to whatever it was when the
--- lock went on; calling with `false` while unlocked does nothing.
---@param state boolean lock (true) or release (false)
---@param padIndex number|nil default 0
---@return boolean locked whether the lock is on after this call
function M.lockMovement(state, padIndex)
    padIndex = padIndex or 0
    if padIndex < 0 or padIndex >= M.MAX_PADS then padIndex = 0 end
    local pad = pads + padIndex

    if not state then
        local saved = savedCycleWeapon[padIndex]
        if saved then
            pad.bDisablePlayerCycleWeapon = saved
            savedCycleWeapon[padIndex] = nil
        end
        return false
    end

    if savedCycleWeapon[padIndex] == nil then
        savedCycleWeapon[padIndex] = pad.bDisablePlayerCycleWeapon
    end
    -- the wheel reaches the weapon switch through CControllerConfigManager,
    -- ahead of NewState, so zeroing buttons alone would not stop it
    pad.bDisablePlayerCycleWeapon = 1

    local btn = pad.NewState.btn
    for i = 1, #MOVEMENT_FIELDS do
        btn[MOVEMENT_FIELDS[i]] = 0
    end

    -- one mouse for every pad, so this runs whichever pad asked for the lock
    M.clearMouseButtons()
    return true
end

--- Whether lockMovement is currently holding this pad.
---@param padIndex number|nil default 0
---@return boolean
function M.isMovementLocked(padIndex)
    return savedCycleWeapon[padIndex or 0] ~= nil
end

local cameraLookLocked = false

--- Hold the camera still. Like lockMovement, call every frame with `true` and
--- once with `false` to release; CPad::UpdateMouse refills the delta each
--- frame, so one call locks one frame.
---
--- Zeroes the mouse delta and wheel (the branch the camera actually takes on
--- keyboard and mouse, and the one DisablePlayerControls does not touch) plus
--- the right stick (the branch it falls back to when the mouse has not moved).
--- Nothing here persists, so releasing is just bookkeeping - stop calling it
--- and the next CPad::UpdateMouse hands the camera the real delta again.
---
--- The left stick can feed LookAround too, when the game swaps the axes for a
--- non-mouse control method. lockMovement already zeroes it, so run both if
--- you want the camera pinned on a gamepad.
---@param state boolean lock (true) or release (false)
---@param padIndex number|nil default 0
---@return boolean locked whether the lock is on after this call
function M.lockCameraLook(state, padIndex)
    if not state then
        cameraLookLocked = false
        return false
    end
    cameraLookLocked = true

    -- CMouseControllerState::m_AmountMoved, what Cam.cpp multiplies by
    -- m_fMouseAccelHorzntl / Vertical
    mouseState.x = 0
    mouseState.y = 0

    -- m_fWheelMoved and the two wheel flags: camera zoom, not look, but the
    -- player is not meant to be driving the camera at all while this is on
    mouseState.z = 0
    mouseState.wheelUp = 0
    mouseState.wheelDown = 0

    local btn = M.getPad(padIndex).NewState.btn
    btn[M.BUTTON.RIGHT_STICK_X] = 0
    btn[M.BUTTON.RIGHT_STICK_Y] = 0
    return true
end

--- Whether lockCameraLook was last called with true.
---@return boolean
function M.isCameraLookLocked()
    return cameraLookLocked
end

--- CCamera::m_fMouseAccelHorzntl / m_fMouseAccelVertical, the options-menu
--- mouse sensitivity. Vanilla horizontal is 0.0025 and the menu clamps it to
--- 1/3200 .. 1/200.
---@return number horizontal, number vertical
function M.getMouseSensitivity()
    return mouseAccelH[0], mouseAccelV[0]
end

--- Write the sensitivity pair. Setting both to 0 is the other way to stop
--- mouse look, and it does not care when in the frame you call it, but
--- CMenuManager saves m_fMouseAccelHorzntl to gta_sa.set: if the player opens
--- the options menu or the game writes settings while you are holding it at 0,
--- their real sensitivity is gone. lockCameraLook does not have that problem,
--- so prefer it and treat this as a settings accessor.
---@param horizontal number
---@param vertical number|nil defaults to horizontal * 0.6, the game's own ratio
function M.setMouseSensitivity(horizontal, vertical)
    mouseAccelH[0] = horizontal
    mouseAccelV[0] = vertical or (horizontal * 0.6)
end

--[[
    Per-frame look multiplier.

    Cam.cpp multiplies this frame's mouse delta by m_fMouseAccelHorzntl /
    Vertical. A script that wants "half speed while ADS" therefore has two
    knobs, and only one of them is safe to turn every frame:

        setMouseSensitivity(orig * mul)   writes the options-menu pair.
                                          CMenuManager can save it to
                                          gta_sa.set. Also fights the user if
                                          they change Mouse Sensitivity while
                                          the script is running.
        scaleMouseDelta(mul)              writes NewMouseControllerState.x/y,
                                          which TheCamera.Process consumes
                                          later in the same tick and which
                                          CPad::UpdateMouse overwrites next
                                          frame. Nothing persists.

    Call from the script thread (main / wait(0)), not a render callback: the
    frame order in CGame::Process is UpdatePads -> Scripts -> World ->
    TheCamera.Process, so a write here is what the camera actually sees. mul
    of 1 is a no-op so the identity case does not touch memory; NaN is ignored
    so a bad config cannot freeze look at 0*nan.
]]
---@param mul number
function M.scaleMouseDelta(mul)
    if type(mul) ~= 'number' or mul ~= mul or mul == 1 then return end
    if mouseState.x ~= 0 then mouseState.x = mouseState.x * mul end
    if mouseState.y ~= 0 then mouseState.y = mouseState.y * mul end
end

--- Release every lock this module took. Wired to script teardown below so a
--- reload or an error cannot leave bDisablePlayerCycleWeapon stuck on.
function M.shutdown()
    for padIndex in pairs(savedCycleWeapon) do
        M.lockMovement(false, padIndex)
    end
    cameraLookLocked = false
end

-- pcall because the module has to stay loadable outside MoonLoader, where
-- addEventHandler does not exist. Same shape as akacross.cursor.
pcall(addEventHandler, 'onScriptTerminate', function(scr)
    if scr == script.this then M.shutdown() end
end)
pcall(addEventHandler, 'onExitScript', function() M.shutdown() end)

return M
