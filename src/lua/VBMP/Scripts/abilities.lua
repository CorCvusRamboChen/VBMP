-- Teammates' grenades and ability actors (user report 2026-11-13: "看不到队友投射物 ... 手雷 / 技能").
--
-- Research (2026-12-16, build 26948067; research/phase4-10-abilities.md):
--   * Grenades and body-mod abilities spawn actors from /Game/ProjectLima/Blueprints/Mods/
--     AbilityActors/BP_ABL_*. A thrown grenade (IA_Grenade) is a BP_ABL_ImpactGrenade_C whose
--     ProjectileMovement.Velocity is set by the time the network loop looks at it.
--   * Everything the game spawns passes the native GameplayStatics.FinishSpawningActor (so does
--     UE4SS's SpawnActor). One hook there replaced a ReceiveBeginPlay hook per class (2026-12-24):
--     it needs no class loaded and also sees MissileStrike, which has no ReceiveBeginPlay.
--   * Spawned from script at the same place with the same velocity, a copy flies and explodes like
--     the real one (CauseExplosion) - but its damage call is ApplyRadialDamageWithFalloff with the
--     LOCAL player as causer and instigator, whoever threw it. So a copy is told apart by where
--     the damage happens: at a copy's position.
--   * BP_ABL_EntropyBot_Helper follows the local player: not copied. ImpactGrenade_Dummy comes with a
--     thrown grenade in the hand: not copied.
--   * None of the nine makes another ability actor (watched 2.5-11 s, 2026-12-24): MineFabricator and
--     ClusterScatter are the thrown mine and scatter themselves, so each spawn is sent as it is.
--
-- The thrower's side sends ABILITY 36 (class short name, location, rotation, velocity); the other
-- side spawns the same class there. The copy's own damage is set to 0 in damagesync's native
-- hooks (native parameter edits stick) and never forwarded: the real damage already travels as
-- the thrower's own radial / hit forwarding (damagesync.lua, enemies.lua).

local loading = require("loading")

local M = {}
local LOAD_TRIES = 30       -- network ticks to wait for a class that is still being loaded

local DIR = "/Game/ProjectLima/Blueprints/Mods/AbilityActors/"
local KINDS = { "ImpactGrenade", "SwordGrenade", "ThrowingKnife", "ClusterScatter", "MineFabricator",
    "MissileStrike", "EntropyBot_Projectile", "BunnyHopMine", "DeployableCover" }
-- A copy's blast is centred on the copy itself; at 2700 u/s it moves 45 units a frame. (700, the
-- first value, also swallowed the player's own explosions next to a teammate's mine or cover.)
local BLAST_RADIUS = 200       -- a radial damage this close to a copy is the copy's
local HIT_RADIUS = 300         -- a point hit this close to a copy in flight is the copy's
local SAFETY_LIFE = 60         -- copies without a lifespan of their own go after this long
local MAX_QUEUE = 32

local function valid(o) return type(o) == "userdata" and o:IsValid() end
local function nameOf(o) return o:GetFName():ToString() end     -- unique, unlike addresses, which are reused
local function pathOf(kind) return DIR .. "BP_ABL_" .. kind .. ".BP_ABL_" .. kind .. "_C" end

function M.new(log)
    local A = { role = nil, out = {}, inbox = {}, copies = {}, stats = { sent = 0, shown = 0, zeroed = 0 } }
    local hooked = false
    local spawning = false
    local own = {}             -- address -> { actor, name } of our own ability actors
    -- still the actor we stored? (its address may belong to something else by now)
    local function alive(c) return valid(c.actor) and nameOf(c.actor) == c.name end
    local known = {}
    for _, k in ipairs(KINDS) do known[k] = true end

    local function tryHooks()
        if hooked then return end
        hooked = true
        local ok, err = pcall(RegisterHook, "/Script/Engine.GameplayStatics:FinishSpawningActor", function(_, actor)
            if spawning or not A.role or #A.out >= MAX_QUEUE then return end
            pcall(function()
                -- The game passes an empty object when a spawn failed. GetClass / GetFName on an empty
                -- object crash the game, pcall or not (dual test 2026-12-24, in a boss fight).
                local a = actor:get()
                if not valid(a) then return end
                local kind = a:GetClass():GetFName():ToString():match("^BP_ABL_(.+)_C$")
                if kind and known[kind] then table.insert(A.out, { kind = kind, actor = a }) end
            end)
        end)
        log("abilities: spawn hook " .. (ok and "ok" or ("FAILED " .. tostring(err))))
    end

    function A.setRole(role) A.role = role; A.out, A.inbox = {}, {}; if role then tryHooks() end end

    function A.onRemote(kind, x, y, z, pitch, yaw, roll, vx, vy, vz)
        if known[kind] and #A.inbox < MAX_QUEUE then
            table.insert(A.inbox, { kind = kind, x = x, y = y, z = z, pitch = pitch, yaw = yaw, roll = roll, vx = vx, vy = vy, vz = vz })
        end
    end

    -- squared distance of the nearest live actor in `set` to (x, y, z), and that entry
    local function nearest(set, x, y, z)
        local best, bestD = nil, math.huge
        for addr, c in pairs(set) do
            if not alive(c) then set[addr] = nil
            else
                local l = c.actor:K2_GetActorLocation()
                local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
                if d < bestD then best, bestD = c, d end
            end
        end
        return best, bestD
    end

    -- damagesync asks: is a damage at (x, y, z) a copy's? point = true for a single hit. Damage a
    -- gun or its projectile caused, or one that is nearer to an ability actor of our own, is not.
    function A.isCopyDamage(x, y, z, point, causer)
        if not next(A.copies) then return false end
        local ok, hit = pcall(function()
            if causer then
                local cn = causer:GetClass():GetFName():ToString()
                if cn:find("^BP_Weapon") or cn:find("^BP_Projectile") then return false end
            end
            local c, d = nearest(A.copies, x, y, z)
            local r = point and HIT_RADIUS or BLAST_RADIUS
            if not c or d > r * r then return false end
            local _, od = nearest(own, x, y, z)
            if od < d then return false end
            if not point then return true end
            local v = c.actor.ProjectileMovement.Velocity
            return v.X * v.X + v.Y * v.Y + v.Z * v.Z > 100 * 100      -- still flying
        end)
        if ok and hit then A.stats.zeroed = A.stats.zeroed + 1; return true end
        return false
    end

    local function spawnCopy(world, ev)
        local cls, why = loading.get(pathOf(ev.kind))
        if not cls then return false, why end
        spawning = true
        local ok, a = pcall(function()
            return world:SpawnActor(cls, { X = ev.x, Y = ev.y, Z = ev.z }, { Pitch = ev.pitch, Yaw = ev.yaw, Roll = ev.roll })
        end)
        spawning = false
        if not ok or not valid(a) then return false, tostring(a) end
        pcall(function() a.ProjectileMovement.Velocity = { X = ev.vx, Y = ev.vy, Z = ev.vz } end)
        pcall(function() if a:GetLifeSpan() <= 0 then a:SetLifeSpan(SAFETY_LIFE) end end)
        A.copies[a:GetAddress()] = { actor = a, name = nameOf(a), kind = ev.kind }
        return true
    end

    -- Network loop (actors are spawned here, not in a hook). send(kind, x, y, z, p, yw, r, vx, vy, vz)
    function A.tick(world, send)
        if not A.role then return end
        tryHooks()
        local out = A.out
        A.out = {}
        for _, ev in ipairs(out) do
            local a = ev.actor
            if valid(a) then
                own[a:GetAddress()] = { actor = a, name = nameOf(a), kind = ev.kind }
                local ok, err = pcall(function()
                    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
                    local v = { X = 0, Y = 0, Z = 0 }
                    -- BunnyHopMine and DeployableCover have no ProjectileMovement; reading through the
                    -- missing property gives placeholder objects instead of an error
                    pcall(function()
                        local pv = a.ProjectileMovement.Velocity
                        if type(pv.X) == "number" then v = { X = pv.X, Y = pv.Y, Z = pv.Z } end
                    end)
                    send(ev.kind, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z)
                end)
                if ok then
                    A.stats.sent = A.stats.sent + 1
                    if A.stats.sent <= 20 then log("abilities: our " .. ev.kind .. " sent") end
                else
                    A.stats.failed = (A.stats.failed or 0) + 1
                    if A.stats.failed <= 5 then log("abilities: our " .. ev.kind .. " NOT sent: " .. tostring(err)) end
                end
            end
        end
        local inbox = A.inbox
        A.inbox = {}
        if not valid(world) then return end
        for _, ev in ipairs(inbox) do
            local ok, err = spawnCopy(world, ev)
            if ok then
                A.stats.shown = A.stats.shown + 1
                if A.stats.shown <= 20 then log("abilities: teammate's " .. ev.kind .. " shown") end
            elseif err == "loading" and (ev.tries or 0) < LOAD_TRIES then
                ev.tries = (ev.tries or 0) + 1
                table.insert(A.inbox, ev)
            elseif A.stats.shown + 1 <= 5 then
                log("abilities: " .. ev.kind .. " failed: " .. tostring(err))
            end
        end
    end

    function A.worldChanged() A.out, A.inbox, A.copies, own = {}, {}, {}, {} end

    function A.clear()
        for _, c in pairs(A.copies) do if valid(c.actor) then pcall(function() c.actor:K2_DestroyActor() end) end end
        A.role, A.out, A.inbox, A.copies = nil, {}, {}, {}
        own = {}
    end

    return A
end

return M
