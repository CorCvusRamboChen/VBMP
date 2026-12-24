-- Co-op rule "downed + teammate revive" (docs/coop-rules.md), Phase 4.1.
--
-- Evidence (self-test 2026-11-05, build 23764881): damage to the player ends in
-- CH_LimaCharacter_C.DealDamageToPlayer(double); with Debug_GodMode = true the player's health
-- does not drop (also DEBUG_TempGodMode? and bCanBeDamaged = false). Hits closer together than
-- ~1 s are ignored by the game anyway (invulnerability window).
--
-- The game's own way to die (self-test 2026-12-24, build 26948067, research/phase5-01-maturity.md):
--   1. a killing hit from any health only takes it to 0 and sets IsOneHit?: the player lives on
--      ("last stand"); healing clears the flag;
--   2. the next hit with IsOneHit? kills whatever the health is, without DealDamageToPlayer:
--      ReceivePointDamage -> Save_PlayerDeath -> Death_DropArms -> WBP_DeathScreen;
--   3. unless VAR_HasEntropyToken? is set: then that hit uses the token up and heals to 70.
--
-- While at least one teammate is connected, 1 and 3 stay as they are. In the last stand we clear
-- IsOneHit? and put the health at LAST_STAND, so that the next hit that counts goes through
-- DealDamageToPlayer again, and answer that one with Debug_GodMode: the player is downed (slow, still able to shoot) and is
-- revived when a teammate holds interact within REVIVE_DIST for REVIVE_TIME seconds (REVIVE
-- message). The run fails only when the whole team is down: the host then sends WIPE and everyone's
-- normal death runs (docs/coop-rules.md) - hit after hit until the game says so, because hits
-- within its ~1 s of invulnerability do nothing.

local M = {}

local CHAR = "/Game/FirstPerson/Blueprints/CH_LimaCharacter.CH_LimaCharacter_C"
local ENEMY_DAMAGE = "/Game/ProjectLima/Blueprints/Damage/DamageType_Enemy.DamageType_Enemy_C"
local REVIVE_DIST = 250
local REVIVE_TIME = 3
local REVIVE_HEAL = 0.3        -- of max health
local DOWNED_SPEED = 150
local LAST_STAND = 1           -- health in the last stand
local HEALED = 5               -- above this the last stand is over
local DIE_EVERY, DIE_TRIES = 0.5, 20
-- Down on the ground, as we see it ourselves (2026-12-24): CameraLagRoot carries the camera and is
-- the only one the game does not set again every tick; CameraAdditionalRoll tilts the view.
local EYES, TILT = 60, 14      -- units above the ground, degrees
local FALL_TIME, RISE_TIME = 0.6, 0.8
local STANDING = 90            -- a smaller half height than this: crouched (45 instead of 96)
-- What a player on the ground cannot do; shooting, aiming and crawling stay (docs/coop-rules.md).
local OFF = { "MASTER_CanJump?", "MASTER_CanSprint?", "MASTER_CanDash?", "MASTER_CanGrapple?", "MASTER_CanCrouch?",
    "MASTER_CanMelee?", "MASTER_CanUseAbility?", "MASTER_CanUseGrenade?", "MASTER_CanThrow?" }
local TELL_EVERY = 0.2         -- s between two REVIVING messages

local function valid(o) return type(o) == "userdata" and o:IsValid() end

function M.new(log, hud)
    local D = { downed = false, bleed = 0, active = false, stats = { downs = 0, revivedBy = 0, revives = 0, bleedOuts = 0 } }
    local aggro = require("aggro")
    local hooked = false
    local pending = false
    local lastStand = false     -- the killing hit has been taken once (see above)
    local dying = nil           -- { next = s until the next hit, tries } while our own death is made to run
    local dead = false          -- the game's death ran for this pawn
    local wiped = false         -- host: WIPE sent for this defeat
    local savedSpeed = nil
    local reviving = {}         -- teammate id -> seconds spent next to them
    local myPawn = nil          -- object name of the pawn the state above belongs to
    local view = 0              -- 0 standing .. 1 on the ground
    local off = nil             -- { switch = its value before } while down
    local offIn = 0
    local helper = nil          -- { name, progress, left } the teammate reviving us
    local telling, tellIn = nil, 0      -- the one we are reviving has been told so
    local function H(fn, ...) if hud and hud[fn] then pcall(hud[fn], ...) end end

    local function health(p)
        local o = {}
        local ok = pcall(function() p:GetPlayerHealth(o, o) end)
        if ok and type(o.CurrentHealth) == "number" then return o.CurrentHealth, o.MaxHealth end
        return nil, nil
    end

    local function hasToken(p)
        local ok, v = pcall(function() return p["VAR_HasEntropyToken?"] end)
        return ok and v == true
    end

    -- Down, on the way out or dead: teammates cannot count on us (PLAYER_HP flag, session.lua).
    function D.isDown() return D.downed or dying ~= nil or dead end
    function D.isDead() return dead end

    -- Runs after the health was taken: at 0 the hit counted.
    local function onDamage(self)
        if not D.active or D.isDown() or pending or not lastStand then return end
        local p = self:get()
        local me = aggro.localPlayer()
        if not valid(p) or not valid(me) or p:GetAddress() ~= me:GetAddress() then return end
        local hp = health(p)
        if hp and hp <= 0.05 and not hasToken(p) then
            p.Debug_GodMode = true            -- later hits do nothing ...
            p["IsOneHit?"] = false            -- ... unless this is set (see D.tick)
            pending = true
        end
    end

    function D.install()
        if hooked then return end
        local ok, err = pcall(RegisterHook, CHAR .. ":DealDamageToPlayer", function(self) pcall(onDamage, self) end)
        local ok2, err2 = pcall(RegisterHook, CHAR .. ":Save_PlayerDeath", function(self)
            pcall(function()
                local me = aggro.localPlayer()
                if valid(me) and self:get():GetAddress() == me:GetAddress() then dead = true end
            end)
        end)
        hooked = true
        log("downed: hooks " .. (ok and "ok" or ("FAILED " .. tostring(err))) .. ", " .. (ok2 and "ok" or ("FAILED " .. tostring(err2))))
    end

    local function setSpeed(p, speed)
        pcall(function()
            local cm = p.CharacterMovement
            if speed then
                if not savedSpeed then savedSpeed = cm.MaxWalkSpeed end
                cm.MaxWalkSpeed = speed
            elseif savedSpeed then
                cm.MaxWalkSpeed = savedSpeed
                savedSpeed = nil
            end
        end)
    end

    local function setSwitches(p, down)
        if down then
            off = off or {}
            for _, k in ipairs(OFF) do
                pcall(function()
                    if p[k] == true then
                        off[k] = true
                        p[k] = false
                    end
                end)
            end
        elseif off then
            for k in pairs(off) do pcall(function() p[k] = true end) end
            off = nil
        end
    end

    -- The camera goes down to the ground and comes back up. Runs until it is all the way up again.
    local function viewTick(p, dt)
        local goal = D.downed and 1 or 0
        if view == goal and goal == 0 then return end
        if view < goal then view = math.min(goal, view + dt / FALL_TIME)
        elseif view > goal then view = math.max(goal, view - dt / RISE_TIME) end
        local e = view * view * (3 - 2 * view)
        local ok, err = pcall(function()
            local up = p.StandingCameraZOffset
            local low = EYES - p.CapsuleComponent:GetScaledCapsuleHalfHeight()
            p.CameraLagRoot:K2_SetRelativeLocation({ X = 0, Y = 0, Z = up + (low - up) * e }, false, {}, true)
            p.CameraAdditionalRoll = TILT * e
        end)
        if not ok and not D.viewFailed then D.viewFailed = true; log("downed: view: " .. tostring(err)) end
    end

    local function getUp(p, heal)
        D.downed, pending = false, false
        helper = nil
        if valid(p) then
            p.Debug_GodMode = false
            p.bCanBeDamaged = true
            setSpeed(p, nil)
            setSwitches(p, false)
            if heal then
                lastStand = false
                p["IsOneHit?"] = false                  -- or the next scratch would kill for real
                local _, maxHp = health(p)
                pcall(function() p:AddHealth((maxHp or 100) * REVIVE_HEAL) end)
            end
        end
        H("setLocalDown", nil)
    end

    -- A teammate revived us.
    function D.onRevived(byName)
        if not D.downed then return end
        D.stats.revivedBy = D.stats.revivedBy + 1
        getUp(aggro.localPlayer(), true)
        log("downed: revived by " .. tostring(byName))
        H("notify", "被 " .. tostring(byName) .. " 救起")
    end

    -- A teammate holds the revive key next to us: percent done, 0 = let go.
    function D.onReviving(byName, percent)
        helper = D.downed and percent > 0 and { name = tostring(byName), progress = percent / 100, left = 1 } or nil
    end

    local function die(me, why)
        D.stats.bleedOuts = D.stats.bleedOuts + 1
        log("downed: " .. why .. " - the game's own death runs")
        getUp(me, false)
        dying = { next = 0, tries = 0 }
    end

    local function dieTick(me, dt)
        if dead then
            log(string.format("downed: died after %d hits", dying.tries))
            dying = nil
            return
        end
        dying.next = dying.next - dt
        if dying.next > 0 then return end
        if dying.tries >= DIE_TRIES then
            log("downed: the game did not let us die, playing on")
            dying = nil
            return
        end
        dying.next, dying.tries = DIE_EVERY, dying.tries + 1
        me.Debug_GodMode = false
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local dmgType = StaticFindObject(ENEMY_DAMAGE)
        local hp = health(me) or 1
        pcall(function() gs:ApplyPointDamage(me, hp + 1000, { X = 1, Y = 0, Z = 0 }, {}, nil, nil, dmgType) end)
    end

    -- Everyone is down (the host decided): the run fails for all.
    function D.onWipe()
        local me = aggro.localPlayer()
        if valid(me) and not dying and not dead and (D.downed or pending) then die(me, "whole team down") end
    end

    -- Revive key held: the game's interact key E or gamepad X (IsInputKeyDown on the controller,
    -- self-test 2026-11-05), or the "revivehold" test command.
    D.forceHold = false
    local KEYS = { "E", "Gamepad_FaceButton_Left" }
    local function holding()
        if D.forceHold then return true end
        local pc = aggro.localController()
        if not valid(pc) then return false end
        for _, k in ipairs(KEYS) do
            local ok, down = pcall(function() return pc:IsInputKeyDown({ KeyName = FName(k) }) end)
            if ok and down then return true end
        end
        return false
    end

    -- A new world means a new character, whatever its name.
    function D.worldChanged()
        myPawn = nil
        lastStand, dying, dead, wiped = false, nil, false, false
        view, off, helper = 0, nil, nil
    end

    -- Network loop. ctx.teammates = { [id] = { name, pos, downed } } (same level),
    -- ctx.sendRevive(id), ctx.isHost, ctx.sendWipe().
    function D.tick(dt, ctx)
        local nTeam, allDown = 0, true
        for _, t in pairs(ctx.teammates) do
            nTeam = nTeam + 1
            if not t.downed then allDown = false end
        end
        D.active = nTeam > 0
        if D.active then D.install() end
        local me = aggro.localPlayer()
        if not valid(me) then return end

        -- A level change or respawn gives us a new character: the downed state (and the walking
        -- speed we saved) belonged to the old one. It used to carry over: the new character started
        -- downed and invulnerable.
        local pawn = me:GetFName():ToString()
        if pawn ~= myPawn then
            if D.downed or pending then
                D.downed, pending = false, false
                H("setLocalDown", nil)
                log("downed: new character, no longer down")
            end
            myPawn, savedSpeed = pawn, nil
            view, off, helper = 0, nil, nil
            lastStand, dying, dead = false, nil, false
        end
        if dying then dieTick(me, dt) end

        if D.active and not D.isDown() and not pending then
            local hp = health(me)
            if hp and hp > HEALED then lastStand = false
            elseif hp and hp <= 0.05 and not hasToken(me) then
                if lastStand then
                    me.Debug_GodMode = true
                    pending = true
                else
                    lastStand = true
                    me.Health = LAST_STAND
                    me["IsOneHit?"] = false
                    log("downed: last stand")
                    H("notify", "撑住！再挨一下就会倒地")
                end
            end
        end

        if pending and not D.downed then
            D.downed = true
            D.stats.downs = D.stats.downs + 1
            pcall(aggro.closeBackpack)
            setSpeed(me, DOWNED_SPEED)
            pcall(function() if me.CapsuleComponent:GetScaledCapsuleHalfHeight() < STANDING then me:EndCrouch() end end)
            offIn = 0
            H("setLocalDown", {})
            log("downed: down, waiting for a teammate")
        end

        if D.downed then
            me.Debug_GodMode = true
            -- The hit that downed us set IsOneHit? again, and Debug_GodMode does not stop step 2: the
            -- next hit killed a downed player for real while the teammate was still up (dual test
            -- 2026-12-24, 0.13.0 too).
            me["IsOneHit?"] = false
            me.bCanBeDamaged = false          -- the engine's own switch: hits do not even arrive
            local hp = health(me)
            if hp and hp <= 0.05 then me.Health = LAST_STAND end
            offIn = offIn - dt                -- again and again: the game sets them for its own reasons too
            if offIn <= 0 then offIn = 0.25; setSwitches(me, true) end
            if helper then
                helper.left = helper.left - dt
                helper.progress = math.min(1, helper.progress + dt / REVIVE_TIME)     -- between two messages
                if helper.left <= 0 then helper = nil end
            end
            H("setLocalDown", helper and { reviver = helper.name, progress = helper.progress } or {})
            -- Rule (docs/coop-rules.md): the run only fails when the whole team is down. The host
            -- sees everyone's flag; nobody left in the session also means death.
            if not D.active then die(me, "no teammate left") end
        end
        viewTick(me, dt)
        -- Also when one of us is already dead (fell out of the world): the other must not wait forever.
        if ctx.isHost and D.active and allDown and D.isDown() then
            if not wiped then
                wiped = true
                ctx.sendWipe()
                D.onWipe()
            end
        else
            wiped = false
        end

        -- Reviving teammates: hold interact next to a downed one for REVIVE_TIME seconds.
        local action, hint, helping = nil, nil, nil
        if not D.isDown() then
            local l = me:K2_GetActorLocation()
            local held = holding()
            for id, t in pairs(ctx.teammates) do
                if t.downed and t.pos and (t.pos.X - l.X) ^ 2 + (t.pos.Y - l.Y) ^ 2 + (t.pos.Z - l.Z) ^ 2 <= REVIVE_DIST * REVIVE_DIST then
                    if held then
                        reviving[id] = (reviving[id] or 0) + dt
                        action = { name = t.name, progress = math.min(1, reviving[id] / REVIVE_TIME) }
                        helping = id
                        if reviving[id] >= REVIVE_TIME then
                            ctx.sendRevive(id)
                            D.stats.revives = D.stats.revives + 1
                            log("downed: revived " .. tostring(t.name))
                            reviving[id] = nil
                        end
                    else
                        reviving[id] = nil
                        hint = t.name
                    end
                else
                    reviving[id] = nil
                end
            end
        end
        -- They see who is helping and how far it is.
        tellIn = tellIn - dt
        if telling and telling ~= helping then ctx.sendReviving(telling, 0); telling = nil end
        if helping and tellIn <= 0 then
            tellIn, telling = TELL_EVERY, helping
            ctx.sendReviving(helping, math.max(1, math.floor(action.progress * 100)))
        end
        if action then H("setReviveAction", action.name, action.progress) else H("setReviveAction", nil) end
        H("setReviveHint", (not action) and hint or nil)
    end

    -- Session over: never leave the player invulnerable.
    function D.clear()
        local me = aggro.localPlayer()
        if D.downed or pending then getUp(me, false) end
        if view > 0 and valid(me) then viewTick(me, 10) end        -- nobody calls D.tick any more: up at once
        D.active = false
        reviving, telling = {}, nil
    end

    return D
end

return M
