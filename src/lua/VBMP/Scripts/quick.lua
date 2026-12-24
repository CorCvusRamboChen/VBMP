-- Quick signals without typing. The middle mouse button, or down on the gamepad's d-pad:
--   a tap (gamepad: two)  "look there": a mark where the player looks; the teammates see it on their
--                         screen with the sender's name and the distance (hud.lua) for a few seconds
--   held down             a wheel of phrases (M.PHRASES): point at one with the mouse or the right
--                         stick, let go to say it; let go in the middle for nothing
-- Keys (read in the game, 2026-12-24): the middle mouse button is used by none of the game's
-- mappings. On the gamepad every button is; d-pad down only shows the current mission
-- (IA_ShowMission), so pressing it twice or holding it does no harm.

local M = {}

local MOUSE, PAD = "MiddleMouseButton", "Gamepad_DPad_Down"
local HOLD = 0.28                 -- s until the wheel opens
local TWICE = 0.4                 -- s between two taps on the gamepad
local POINT = 18                  -- mouse units from the middle until a phrase is chosen ...
local EDGE = 60                   -- ... and where the pointer stops, so turning back is quick
local STICK = 0.5
local REACH = 30000               -- units; nothing hit within that: the point at the end counts
local EVERY = 0.3                 -- s between two marks
local SAY_EVERY = 1.0
local ENEMY = "/Game/ProjectLima/Blueprints/Characters/Enemies/CH_AI_Base.CH_AI_Base_C"
local NO_COLOR = { R = 0, G = 0, B = 0, A = 0 }

M.PLACE, M.ENEMY = 0, 1
-- Clockwise from the top. The number goes over the network: both sides have the same version.
M.PHRASES = { "跟我来", "好的", "等一下", "谢谢", "需要帮助", "不行", "小心！", "这里有东西" }

local function valid(o) return type(o) == "userdata" and o:IsValid() end

-- The phrase in that direction (right, up), or nil near the middle.
function M.pick(x, y, least)
    if x * x + y * y < least * least then return nil end
    local step = 2 * math.pi / #M.PHRASES
    return math.floor(math.atan(x, y) / step + 0.5) % #M.PHRASES + 1
end

function M.new(log)
    local K = { stats = { sent = 0, said = 0 } }
    local asked, say = false, nil
    local wait, sayWait = 0, 0
    local keys = nil
    local downAt, padDown, tapAt = nil, false, -1
    local wheel = nil                 -- { x, y, pick } while it is open
    local ignoring = nil              -- the controller that was told not to turn the camera

    local function release(now)
        if wheel then
            say = wheel.pick
            wheel = nil
        elseif padDown then
            if now - tapAt < TWICE then asked, tapAt = true, -1 else tapAt = now end
        else
            asked = true
        end
        downAt = nil
    end

    -- Every frame (ReceiveTick hook): keys and pointer only, a tap can be shorter than a poll.
    -- now = seconds that never run backwards (main.lua)
    function K.frame(pc, now)
        keys = keys or { mouse = { KeyName = FName(MOUSE) }, pad = { KeyName = FName(PAD) } }
        local ok, mouse, pad = pcall(function()
            if pc.bShowMouseCursor then return false, false end
            return pc:IsInputKeyDown(keys.mouse), pc:IsInputKeyDown(keys.pad)
        end)
        mouse, pad = ok and mouse == true, ok and pad == true
        if not mouse and not pad then
            if downAt then release(now) end
            return
        end
        if not downAt then downAt, padDown = now, pad end
        if not wheel then
            if now - downAt < HOLD then return end
            wheel = { x = 0, y = 0 }
        end
        pcall(function()
            local d = {}
            if padDown then
                pc:GetInputAnalogStickState(1, d, d)              -- 1 = the right stick
                local p = M.pick(d.StickX, d.StickY, STICK)
                if p then wheel.pick = p end                      -- stays when the stick springs back
            else
                pc:GetInputMouseDelta(d, d)
                local x, y = wheel.x + d.DeltaX, wheel.y + d.DeltaY
                local far = math.sqrt(x * x + y * y)
                if far > EDGE then x, y = x * EDGE / far, y * EDGE / far end
                wheel.x, wheel.y = x, y
                wheel.pick = M.pick(x, y, POINT)
            end
        end)
    end

    function K.press() asked = true end                            -- test commands
    function K.speak(n) say = M.PHRASES[n] and n or nil end
    function K.wheel() return wheel end
    function K.show(n)                                             -- open at phrase n; 0 lets go
        if n == 0 then release(0) else wheel = { x = 0, y = 0, pick = M.PHRASES[n] and n or nil } end
    end

    local function look(pc, me)
        local cam = pc.PlayerCameraManager
        local l, r = cam:GetCameraLocation(), cam:GetCameraRotation()
        local yaw, pitch = math.rad(r.Yaw), math.rad(r.Pitch)
        local from = { X = l.X, Y = l.Y, Z = l.Z }
        local to = { X = l.X + math.cos(yaw) * math.cos(pitch) * REACH, Y = l.Y + math.sin(yaw) * math.cos(pitch) * REACH,
            Z = l.Z + math.sin(pitch) * REACH }
        local hit = {}
        local ks = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        -- 0 = the visibility channel; the hit is written into the table (dual test 2026-12-24)
        local blocked = ks:LineTraceSingle(me, from, to, 0, false, {}, 0, hit, true, NO_COLOR, NO_COLOR, 0)
        if not blocked or not hit.ImpactPoint then return to.X, to.Y, to.Z, M.PLACE end
        local kind = M.PLACE
        pcall(function()
            local comp = hit.Component:Get()
            local owner = valid(comp) and comp:GetOwner() or nil
            local enemy = StaticFindObject(ENEMY)
            if valid(owner) and valid(enemy) and owner:IsA(enemy) then kind = M.ENEMY end
        end)
        local p = hit.ImpactPoint
        return p.X, p.Y, p.Z, kind
    end

    -- The camera stands still while the wheel is open.
    local function holdCamera(pc)
        if wheel and not ignoring and valid(pc) then
            ignoring = pc
            pcall(function() pc:SetIgnoreLookInput(true) end)
        elseif not wheel and ignoring then
            if valid(ignoring) then pcall(function() ignoring:SetIgnoreLookInput(false) end) end
            ignoring = nil
        end
    end

    -- Network loop. out.mark(x, y, z, kind), out.say(number): to the teammates and our own screen.
    function K.tick(dt, pc, me, out)
        wait, sayWait = math.max(0, wait - dt), math.max(0, sayWait - dt)
        if wheel and (not valid(me) or not valid(pc) or pc.bShowMouseCursor) then wheel, downAt = nil, nil end   -- a menu opened over it
        holdCamera(pc)
        if say then
            local n = say
            say = nil
            if sayWait == 0 then
                sayWait = SAY_EVERY
                K.stats.said = K.stats.said + 1
                out.say(n)
            end
        end
        if not asked then return end
        asked = false
        if wait > 0 or not valid(pc) or not valid(me) then return end
        wait = EVERY
        local ok, x, y, z, kind = pcall(look, pc, me)
        if not ok then
            if not K.failed then K.failed = true; log("mark: " .. tostring(x)) end
            return
        end
        K.stats.sent = K.stats.sent + 1
        out.mark(x, y, z, kind)
    end

    -- Session over.
    function K.clear()
        wheel, downAt, asked, say = nil, nil, false, nil
        holdCamera(nil)
    end

    return K
end

return M
