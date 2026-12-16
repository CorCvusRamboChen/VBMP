-- Teammates' grenades and ability actors (user report 2026-11-13: "看不到队友投射物 ... 手雷 / 技能").
--
-- Research (2026-12-16, build 26948067; research/phase4-10-abilities.md):
--   * Grenades and body-mod abilities spawn actors from /Game/ProjectLima/Blueprints/Mods/
--     AbilityActors/BP_ABL_*. A thrown grenade (IA_Grenade) is a BP_ABL_ImpactGrenade_C whose
--     ProjectileMovement.Velocity is already set when its ReceiveBeginPlay hook runs.
--   * Spawned from script at the same place with the same velocity, a copy flies and explodes like
--     the real one (CauseExplosion) - but its damage call is ApplyRadialDamageWithFalloff with the
--     LOCAL player as causer and instigator, whoever threw it. So a copy is told apart by where
--     the damage happens: at a copy's position.
--   * BP_ABL_EntropyBot_Helper follows the local player: not copied.
--
-- The thrower's side sends ABILITY 36 (class short name, location, rotation, velocity); the other
-- side spawns the same class there. The copy's own damage is set to 0 in damagesync's native
-- hooks (native parameter edits stick) and never forwarded: the real damage already travels as
-- the thrower's own radial / hit forwarding (damagesync.lua, enemies.lua).

local M = {}

local DIR = "/Game/ProjectLima/Blueprints/Mods/AbilityActors/"
local KINDS = { "ImpactGrenade", "SwordGrenade", "ThrowingKnife", "ClusterScatter", "MineFabricator",
    "MissileStrike", "EntropyBot_Projectile", "BunnyHopMine", "DeployableCover" }
local BLAST_RADIUS = 700       -- a radial damage this close to a copy is the copy's
local HIT_RADIUS = 300         -- a point hit this close to a copy in flight is the copy's
local SAFETY_LIFE = 60         -- copies without a lifespan of their own go after this long
local MAX_QUEUE = 32

local function valid(o) return type(o) == "userdata" and o:IsValid() end
local function pathOf(kind) return DIR .. "BP_ABL_" .. kind .. ".BP_ABL_" .. kind .. "_C" end

function M.new(log)
    local A = { role = nil, out = {}, inbox = {}, copies = {}, stats = { sent = 0, shown = 0, zeroed = 0 } }
    local hooked = false
    local spawning = false
    local seen = {}            -- addresses already handled (polled kinds, our copies)
    local known = {}
    for _, k in ipairs(KINDS) do known[k] = true end

    local function tryHooks()
        if hooked then return end
        local n = 0
        for _, kind in ipairs(KINDS) do
            local p = pathOf(kind)
            if not valid(StaticFindObject(p)) then pcall(LoadAsset, p) end
            local ok = pcall(RegisterHook, p .. ":ReceiveBeginPlay", function(self)
                if spawning or not A.role or #A.out >= MAX_QUEUE then return end
                local a = self:get()
                if valid(a) then table.insert(A.out, { kind = kind, actor = a }) end
            end)
            if ok then n = n + 1 end
        end
        hooked = true
        log("abilities: hooked " .. n .. "/" .. #KINDS .. " ability actors")
    end

    function A.setRole(role) A.role = role; A.out, A.inbox = {}, {}; if role then tryHooks() end end

    function A.onRemote(kind, x, y, z, pitch, yaw, roll, vx, vy, vz)
        if known[kind] and #A.inbox < MAX_QUEUE then
            table.insert(A.inbox, { kind = kind, x = x, y = y, z = z, pitch = pitch, yaw = yaw, roll = roll, vx = vx, vy = vy, vz = vz })
        end
    end

    -- damagesync asks: is a damage at (x, y, z) a copy's? point = true for a single hit.
    function A.isCopyDamage(x, y, z, point)
        if not next(A.copies) then return false end
        local r = point and HIT_RADIUS or BLAST_RADIUS
        for addr, c in pairs(A.copies) do
            if not valid(c.actor) then
                A.copies[addr] = nil
            else
                local ok, hit = pcall(function()
                    local l = c.actor:K2_GetActorLocation()
                    if (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2 > r * r then return false end
                    if not point then return true end
                    local v = c.actor.ProjectileMovement.Velocity
                    return v.X * v.X + v.Y * v.Y + v.Z * v.Z > 100 * 100      -- still flying
                end)
                if ok and hit then A.stats.zeroed = A.stats.zeroed + 1; return true end
            end
        end
        return false
    end

    local function spawnCopy(world, ev)
        local cls = StaticFindObject(pathOf(ev.kind))
        if not valid(cls) then pcall(LoadAsset, pathOf(ev.kind)); cls = StaticFindObject(pathOf(ev.kind)) end
        if not valid(cls) then return false, "no class" end
        spawning = true
        local ok, a = pcall(function()
            return world:SpawnActor(cls, { X = ev.x, Y = ev.y, Z = ev.z }, { Pitch = ev.pitch, Yaw = ev.yaw, Roll = ev.roll })
        end)
        spawning = false
        if not ok or not valid(a) then return false, tostring(a) end
        pcall(function() a.ProjectileMovement.Velocity = { X = ev.vx, Y = ev.vy, Z = ev.vz } end)
        pcall(function() if a:GetLifeSpan() <= 0 then a:SetLifeSpan(SAFETY_LIFE) end end)
        A.copies[a:GetAddress()] = { actor = a }
        seen[a:GetAddress()] = true
        return true
    end

    -- Some ability actors spawn more of them (cluster bomblets, fabricated mines). Those are not
    -- sent: one next to a copy is that copy's (it becomes a copy too), one next to an actor of ours
    -- we already sent comes out of that one on the other side by itself.
    local own = {}
    local CHILD_RADIUS = 400
    local function nearAny(set, a)
        local ok, near = pcall(function()
            local l = a:K2_GetActorLocation()
            for addr, c in pairs(set) do
                if not valid(c.actor) then set[addr] = nil
                elseif addr ~= a:GetAddress() then
                    local m = c.actor:K2_GetActorLocation()
                    if (l.X - m.X) ^ 2 + (l.Y - m.Y) ^ 2 + (l.Z - m.Z) ^ 2 < CHILD_RADIUS * CHILD_RADIUS then return true end
                end
            end
            return false
        end)
        return ok and near
    end

    -- Kinds without a ReceiveBeginPlay of their own (MissileStrike declares only its projectile-stop
    -- event and TryDestroyActor - reflection 2026-12-16) are found by looking for new instances.
    local POLLED = { "MissileStrike" }
    local function pollNew()
        for _, kind in ipairs(POLLED) do
            for _, a in ipairs(FindAllOf("BP_ABL_" .. kind .. "_C") or {}) do
                if valid(a) and not a:GetFullName():find("Default__", 1, true) then
                    local addr = a:GetAddress()
                    if not seen[addr] and not A.copies[addr] and #A.out < MAX_QUEUE then
                        seen[addr] = true
                        table.insert(A.out, { kind = kind, actor = a })
                    end
                end
            end
        end
    end

    -- Network loop (actors are spawned here, not in a hook). send(kind, x, y, z, p, yw, r, vx, vy, vz)
    local ticks = 0
    function A.tick(world, send)
        if not A.role then return end
        tryHooks()
        ticks = ticks + 1
        if ticks % 8 == 0 then pcall(pollNew) end      -- every 8th network tick (~4 Hz) is plenty
        local out = A.out
        A.out = {}
        for _, ev in ipairs(out) do
            local a = ev.actor
            if valid(a) and nearAny(A.copies, a) then
                A.copies[a:GetAddress()] = { actor = a }
                a = nil
            elseif valid(a) and nearAny(own, a) then
                own[a:GetAddress()] = { actor = a }
                a = nil
            end
            if valid(a) then
                own[a:GetAddress()] = { actor = a }
                local ok = pcall(function()
                    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
                    local v = { X = 0, Y = 0, Z = 0 }
                    pcall(function() local pv = a.ProjectileMovement.Velocity; v = { X = pv.X, Y = pv.Y, Z = pv.Z } end)
                    send(ev.kind, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z)
                end)
                if ok then
                    A.stats.sent = A.stats.sent + 1
                    if A.stats.sent <= 20 then log("abilities: our " .. ev.kind .. " sent") end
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
            elseif A.stats.shown + 1 <= 5 then
                log("abilities: " .. ev.kind .. " failed: " .. tostring(err))
            end
        end
    end

    function A.clear()
        for _, c in pairs(A.copies) do if valid(c.actor) then pcall(function() c.actor:K2_DestroyActor() end) end end
        A.role, A.out, A.inbox, A.copies = nil, {}, {}, {}
        own, seen = {}, {}
    end

    return A
end

return M
