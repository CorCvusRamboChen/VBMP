-- "Look there": middle mouse button puts a mark where the player looks; the teammates see it on
-- their screen with the sender's name and the distance (hud.lua) for a few seconds.
-- The middle mouse button is free: IMC_Default and IMC_Weapons use none of it (read in the game,
-- 2026-12-24). Every gamepad button is taken by the game, so there is no gamepad key.

local M = {}

local KEY = "MiddleMouseButton"
local REACH = 30000               -- units; nothing hit within that: the point at the end counts
local EVERY = 0.3                 -- s between two marks
local ENEMY = "/Game/ProjectLima/Blueprints/Characters/Enemies/CH_AI_Base.CH_AI_Base_C"
local NO_COLOR = { R = 0, G = 0, B = 0, A = 0 }

M.PLACE, M.ENEMY = 0, 1

local function valid(o) return type(o) == "userdata" and o:IsValid() end

function M.new(log)
    local K = { stats = { sent = 0, got = 0 } }
    local held, asked = false, false
    local wait = 0
    local key = nil

    -- Every frame (ReceiveTick hook): only notes the key, a click can be shorter than a poll.
    function K.frame(pc)
        key = key or { KeyName = FName(KEY) }
        local ok, down = pcall(function() return pc:IsInputKeyDown(key) and not pc.bShowMouseCursor end)
        down = ok and down == true
        if down and not held then asked = true end
        held = down
    end

    function K.press() asked = true end                            -- test command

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

    -- Network loop. send(x, y, z, kind) goes to the teammates; show(...) draws our own.
    function K.tick(dt, pc, me, send, show)
        wait = math.max(0, wait - dt)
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
        send(x, y, z, kind)
        show(x, y, z, kind)
    end

    return K
end

return M
