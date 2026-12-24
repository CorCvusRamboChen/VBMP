-- Enemy sync v1 (Phase 3.1): the host owns every enemy; clients show mirrors.
--
-- Facts (build 23764881):
--   Enemies are spawned at runtime by scenarios/spawners (none are placed in levels: a census
--   of all 56 CH_AI_* classes found 0 placed instances), and every spawn registers itself with
--   GM_LimaGameMode_C:AddEnemyPool(AActor*) (VBTrace probe, 2026-11-04). RemoveFromEnemyPool
--   is the matching removal. ACH_AI_Base_C : ACharacter, possessed by AI_Controller_C.
--
-- Host: AddEnemyPool hook -> NetID -> ENEMY_SPAWN (reliable); ENEMY_STATE at 20 Hz;
--   ENEMY_DESPAWN when the actor is gone. A joining client gets the whole pool.
-- Client: spawns the same class, destroys its AI controller (no local brain) and moves it to
--   the host's interpolated transform. Enemies the client's own game spawns are destroyed.
-- Animation (2026-12-24, build 26948067, real Boss 04 fight; research/phase5-01-maturity.md):
--   * Every attack goes through CH_AI_Base_C:PerformAttack(AttackNumber), which plays its montage
--     with the native PlayMontageCallbackProxy.CreateProxyObjectForPlayMontage (both hookable).
--   * ENEMY_ANIM 38: ordinary enemies replay the montage on the mirror (picture only, their
--     bullets are routed separately); bosses replay PerformAttack itself on the brainless mirror,
--     so clients get the telegraphs, shockwaves and grenades too, aimed at their own player.
--   * Walking: the mirror's CharacterMovement.Velocity is set from the host's movement (with
--     MOVE_None the engine leaves it alone), which is what animation blueprints read.
-- A boss has several stages: its Health drops to 0 or below at the end of EACH, then it is stunned
--   until the wave of enemies that comes with it is dead, and refills. Stage counts DOWN (2, 1, 0 of
--   NumberOfBossStages 3), Alive? stays true until the end of the last one (whole fight traced
--   2026-12-24). A CH_AI_Tick that blows itself up is dead with its Health untouched. So: dead is
--   Alive? false, for everything.
-- Spawning/destroying never happens inside a hook callback (that deadlocked the game thread):
--   hooks only queue work, the network loop (a game-thread delayed action) does it.

local loading = require("loading")

local M = {}
local aggroLib = require("aggro")
local localPlayer = aggroLib.localPlayer   -- pc.Pawn: FindFirstOf may return an aggro stand-in

local GM_ADD = "/Game/ProjectLima/Blueprints/Modes/GM_LimaGameMode.GM_LimaGameMode_C:AddEnemyPool"
-- Player projectiles and hitscan end in these engine calls (VBTrace 2026-11-04:
-- ApplyPointDamage(target, 123.4, dir, HitResult, PC_LimaPlayerController_C, BP_Projectile_Shotgun_C /
-- BP_Weapon_SMG_C, DamageType_Normal_C)).
local POINT_DAMAGE = "/Script/Engine.GameplayStatics:ApplyPointDamage"
local ANY_DAMAGE = "/Script/Engine.GameplayStatics:ApplyDamage"
-- Only against garbage. It was 100000, and a client's stronger hits did nothing at all: late builds
-- reach that, a boss of the fifth zone has 100000 health per stage (four-player test 2026-12-24).
local MAX_HIT = 1e12
-- Every basic enemy bullet goes through the player controller's pool (VBTrace 2026-11-04:
-- FireProjectileFromPool(Transform, Enum_EnemyProjectileType 0, AI_Controller_C)). A scripted call
-- with ActorResponsible = nil spawns a real bullet that hurts the local player through
-- DealDamageToPlayer (15 per hit; the enemy's own shots did 18.75 - its multiplier is not replayed).
local PC_FIRE = "/Game/ProjectLima/Blueprints/Modes/PC_LimaPlayerController.PC_LimaPlayerController_C:FireProjectileFromPool"
local MAX_SHOTS_QUEUED = 64
local DROPS_ON_CLIENTS = true

-- UE rotator <-> quaternion (roll 0), degrees.
local function quatToPY(q)
    local fx = 1 - 2 * (q.Y * q.Y + q.Z * q.Z)
    local fy = 2 * (q.X * q.Y + q.W * q.Z)
    local fz = 2 * (q.X * q.Z - q.W * q.Y)
    return math.deg(math.atan(fz, math.sqrt(fx * fx + fy * fy))), math.deg(math.atan(fy, fx))
end
local function pyToQuat(pitch, yaw)
    local hp, hy = math.rad(pitch) / 2, math.rad(yaw) / 2
    local sp, cp, sy, cy = math.sin(hp), math.cos(hp), math.sin(hy), math.cos(hy)
    return { X = sp * sy, Y = -sp * cy, Z = cp * sy, W = cp * cy }
end
local function lookAt(from, to)
    local dx, dy, dz = to.X - from.X, to.Y - from.Y, to.Z - from.Z
    return math.deg(math.atan(dz, math.sqrt(dx * dx + dy * dy))), math.deg(math.atan(dy, dx))
end
local function wrap(a) return (a + 540) % 360 - 180 end
local function dist2(a, b) local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z; return dx * dx + dy * dy + dz * dz end
local STATE_EVERY = 0.05
local JUMP = 1500               -- units between two states (50 ms): a teleport
local STATE_KEEPALIVE = 0.5     -- an enemy that has not moved or lost health is sent this often
local MITE = "/Game/ProjectLima/Blueprints/Characters/Enemies/CH_AI_Mite.CH_AI_Mite_C"
local ENEMY_BASE = "/Game/ProjectLima/Blueprints/Characters/Enemies/CH_AI_Base.CH_AI_Base_C"
local BOSS_BASE = "/Game/ProjectLima/Blueprints/Characters/Enemies/Boss/CH_AI_Boss.CH_AI_Boss_C"
local MONTAGE_PROXY = "/Script/AnimGraphRuntime.PlayMontageCallbackProxy:CreateProxyObjectForPlayMontage"
local ANIM_MONTAGE, ANIM_ATTACK, ANIM_STAGE = 1, 2, 3     -- 3: a boss stage ended (a = Stage), its loot drops
local BOSS_REPLAY_FOR = 8       -- s after a replayed boss attack in which its bullets/blasts are not forwarded
local RESPAWN_TRIES = 5         -- a mirror whose actor vanished is made again at most this often
local PROP_LIFE = 30            -- s a client keeps a boss of the intro sequence that the sequence did not remove
local INTERP_DELAY = 0.12
local KEEP = 1.0

local function valid(o) return type(o) == "userdata" and o:IsValid() end
local function lerp(a, b, t) return a + (b - a) * t end
local function lerpYaw(a, b, t) return a + ((b - a + 540) % 360 - 180) * t end

-- ACH_AI_Base_C::GetHealth(out double CurrentHealth, out double MaxHealth) (CXX dump);
-- UE4SS writes scalar out params into the table under the parameter names.
local function health(actor)
    local o = {}
    local ok = pcall(function() actor:GetHealth(o, o) end)
    if ok and type(o.CurrentHealth) == "number" then return o.CurrentHealth, o.MaxHealth end
    return nil, nil
end

local function objectPath(obj)
    local full = obj:GetFullName()                        -- "BlueprintGeneratedClass /Game/....X_C"
    return full:match("%s(%S+)$") or full
end
local function classPath(actor) return objectPath(actor:GetClass()) end
-- Object names are unique for the life of the process (..._C_2147477073); addresses are reused.
local function nameOf(actor) return actor:GetFName():ToString() end
local function num(actor, prop)
    local ok, v = pcall(function() return actor[prop] end)
    return ok and type(v) == "number" and v or nil
end
-- Boss stages: Stage, NumberOfBossStages (nil, nil for everything that is not a CH_AI_Boss_C).
local function stages(actor)
    local n = num(actor, "NumberOfBossStages")
    if not n or n < 1 then return nil, nil end
    return num(actor, "Stage"), n
end

local function findClass(path)
    local c = StaticFindObject(path)
    if valid(c) then return c end
    pcall(LoadAsset, path)
    c = StaticFindObject(path)
    if valid(c) then return c end
    return nil
end

-- hud (optional): hud.applyEnemyHealth(enemy, { hp, maxHp }) redraws the game's own health bar.
function M.new(log, hud)
    local E = {
        role = nil,              -- "host" | "client" | nil
        byId = {},               -- id -> { actor, path, samples }
        idOf = {},               -- actor address -> id (host)
        nextId = 1,
        pendingAdds = {},        -- actors seen by the AddEnemyPool hook, not yet handled
        props = {},              -- { actor, ticks left }: a boss of the intro sequence, or one still in it
        pendingSpawns = {},      -- client: { id, path, x, y, z, yaw }
        mirrors = {},            -- client: actor address -> net id (ours, keep them)
        pendingHits = {},        -- client: hit intents caught by the damage hooks, not yet sent
        hostHits = {},           -- host: hit intents received, applied in hostTick
        hostShots = {},          -- host: enemy bullets seen by the fire hook, routed in hostTick
        clientShots = {},        -- client: bullets aimed at us, replayed in clientTick
        noDrops = {},            -- host: actor address -> true: it died without dropping anything
        hostAnims = {},          -- host: montages / boss attacks seen by the hooks, sent in hostTick
        clientAnims = {},        -- client: the same, to replay in clientTick
        unknown = {},            -- client: id -> states received for an enemy we have no mirror of
        stats = { spawned = 0, removed = 0, killedLocal = 0, hitsSent = 0, hitsApplied = 0, hitsRejected = 0,
                  shotsSent = 0, shotsReplayed = 0 },
    }
    local timer = 0
    local hooked, hitHooked, fireHooked, hostHitHooked = false, false, false, false

    -- Co-op scaling (coop-rules.md, user decision 2026-11-05: health x1.5 and count x1.5 for two
    -- players; VBMP.ini enemy_health= / enemy_count=). Factor for N players: 1 + (f - 1) * (N - 1).
    --   * health: MaxHealth/Health written directly (self-test 2026-11-05: a grunt written 70 -> 105
    --     kept 105 and took damage from it normally; HealthMultiplier + SpawnHealth() changed
    --     nothing). Clients follow through ENEMY_STATE.
    --   * count: for each new non-boss enemy, extra copies of its class spawn next to it
    --     (expected extras = factor - 1), capped. Extras never spawn extras.
    E.scaling = { health = 1.5, count = 1.5 }
    local extraNames = {}            -- object name -> true for enemies we spawned as extras
    local extraTimes = {}            -- os.clock() of recent extra spawns (rate cap)
    local EXTRA_MAX_PER_10S, POOL_CAP = 8, 45
    E.stats.extras, E.stats.scaled, E.stats.anims, E.stats.respawned = 0, 0, 0, 0
    E.now = 0                        -- s of session time (host)
    -- Host: who each enemy is after (Phase 3.4b, aggro.lua).
    E.aggro = aggroLib.new(log, E)

    -- Host: an enemy fired a pooled bullet. Only read plain numbers here (hook callback).
    local function onFire(t, kind, resp)
        local c = resp:get()
        if not valid(c) then return end
        local pawn = c.Pawn
        if not valid(pawn) then return end
        local id = E.idOf[pawn:GetAddress()]
        E.aggro.onFire(id)                       -- marks the bullet this call activates
        if not id or #E.hostShots >= MAX_SHOTS_QUEUED then return end
        local tr = t:get()
        local l, q = tr.Translation, tr.Rotation
        table.insert(E.hostShots, { id = id, X = l.X, Y = l.Y, Z = l.Z,
            q = { X = q.X, Y = q.Y, Z = q.Z, W = q.W }, kind = kind:get() })
    end

    -- Client: a local shot/blow landed on a mirror. Only queue here (hook callback).
    local function onDamage(actor, dmg, dir, hit, dtype)
        if E.role ~= "client" then return end
        local a = actor:get()
        if not valid(a) then return end
        local id = E.mirrors[a:GetAddress()]
        if not id then return end
        local e = E.byId[id]
        if not e or e.dead or e.dieQueued then return end   -- shots into a corpse are not hits
        local amount = dmg:get()
        if type(amount) ~= "number" or amount <= 0 then return end
        local h = { id = id, dmg = amount, dtype = "", x = 0, y = 0, z = 0, bone = "" }
        pcall(function() local c = dtype:get(); if valid(c) then h.dtype = objectPath(c) end end)
        if dir then pcall(function() local v = dir:get(); h.x, h.y, h.z = v.X, v.Y, v.Z end) end
        if hit then pcall(function() h.bone = hit:get().BoneName:ToString() end) end
        table.insert(E.pendingHits, h)
    end

    -- Host: an enemy plays a montage / starts an attack. Hook callbacks: queue only.
    local function onMontage(mesh, montage, rate, pos, section)
        if E.role ~= "host" or #E.hostAnims >= 64 then return end
        local c, m = mesh:get(), montage:get()
        if not valid(c) or not valid(m) then return end
        local owner = c:GetOuter()
        if not valid(owner) then return end
        local id = E.idOf[owner:GetAddress()]
        local e = id and E.byId[id]
        if not e then return end
        local ev = { op = ANIM_MONTAGE, id = id, path = objectPath(m), rate = 1, pos = 0, section = "" }
        pcall(function() ev.rate = rate:get() end)
        pcall(function() ev.pos = pos:get() end)
        pcall(function() ev.section = section:get():ToString() end)
        table.insert(E.hostAnims, ev)
    end
    local function onAttack(self, n)
        if E.role ~= "host" or #E.hostAnims >= 64 then return end
        local a = self:get()
        if not valid(a) then return end
        local id = E.idOf[a:GetAddress()]
        local e = id and E.byId[id]
        if not e or not e.boss then return end
        table.insert(E.hostAnims, { op = ANIM_ATTACK, id = id, n = n:get() })
    end

    local function onStageLoot(self)
        if E.role ~= "host" then return end
        local a = self:get()
        if not valid(a) then return end
        local id = E.idOf[a:GetAddress()]
        if id and E.byId[id] then table.insert(E.hostAnims, { op = ANIM_STAGE, id = id, n = num(a, "Stage") or 0 }) end
    end

    -- Host: the host's own shots/blows on an enemy (for "it attacks whoever hit it last").
    -- applyHit's own ApplyPointDamage calls are skipped through E.applying.
    local function onHostDamage(actor)
        if E.role ~= "host" or E.applying then return end
        local a = actor:get()
        if not valid(a) then return end
        local id = E.idOf[a:GetAddress()]
        if id then E.aggro.noteHit(id, "host") end
    end

    local function tryHook()
        if not hooked then
            local ok = pcall(function()
                RegisterHook(GM_ADD, function(_, actor)
                    if not E.role then return end            -- no session: nothing to queue
                    local a = actor:get()
                    if valid(a) then table.insert(E.pendingAdds, a) end
                end)
            end)
            if ok then hooked = true; log("enemies: hooked AddEnemyPool") end
        end
        if not hitHooked and E.role == "client" then
            local ok1, e1 = pcall(RegisterHook, POINT_DAMAGE, function(_, actor, dmg, dir, hit, _inst, _causer, dtype)
                pcall(onDamage, actor, dmg, dir, hit, dtype)
            end)
            local ok2, e2 = pcall(RegisterHook, ANY_DAMAGE, function(_, actor, dmg, _inst, _causer, dtype)
                pcall(onDamage, actor, dmg, nil, nil, dtype)
            end)
            hitHooked = true
            log("enemies: hit hooks " .. (ok1 and "point ok" or ("point FAILED " .. tostring(e1))) ..
                ", " .. (ok2 and "any ok" or ("any FAILED " .. tostring(e2))))
        end
        if not hostHitHooked and E.role == "host" then
            local ok1 = pcall(RegisterHook, POINT_DAMAGE, function(_, actor) pcall(onHostDamage, actor) end)
            local ok2 = pcall(RegisterHook, ANY_DAMAGE, function(_, actor) pcall(onHostDamage, actor) end)
            hostHitHooked = true
            log("enemies: host hit hooks " .. tostring(ok1) .. "/" .. tostring(ok2))
        end
        if not E.animHooked and E.role == "host" then
            pcall(LoadAsset, ENEMY_BASE)
            local ok1 = pcall(RegisterHook, MONTAGE_PROXY, function(_, mesh, m, rate, pos, sec) pcall(onMontage, mesh, m, rate, pos, sec) end)
            local ok2 = pcall(RegisterHook, ENEMY_BASE .. ":PerformAttack", function(self, n) pcall(onAttack, self, n) end)
            pcall(LoadAsset, BOSS_BASE)
            local ok3 = pcall(RegisterHook, BOSS_BASE .. ":SpawnBossStageLoot", function(self) pcall(onStageLoot, self) end)
            -- what a dying enemy drops: one that blew itself up drops nothing, for nobody
            -- (the mite has its own copy of the function)
            for _, c in ipairs({ ENEMY_BASE, MITE }) do
                pcall(LoadAsset, c)
                pcall(RegisterHook, c .. ":InitiateDeathEvent", function(self, bypass)
                    if E.role ~= "host" then return end
                    pcall(function() local a = self:get(); if valid(a) then E.noDrops[a:GetAddress()] = bypass:get() == true or nil end end)
                end)
            end
            E.animHooked = true
            log("enemies: animation hooks montage " .. tostring(ok1) .. ", attack " .. tostring(ok2) .. ", boss stage " .. tostring(ok3))
        end
        if not fireHooked and E.role == "host" then
            local ok, err = pcall(RegisterHook, PC_FIRE, function(_, t, kind, resp)
                if E.role == "host" then pcall(onFire, t, kind, resp) end
            end)
            fireHooked = true
            log("enemies: fire hook " .. (ok and "ok" or ("FAILED " .. tostring(err))))
        end
    end

    function E.setRole(role)
        pcall(E.aggro.clear)
        E.role = role
        extraNames, extraTimes = {}, {}
        E.byId, E.idOf, E.pendingAdds, E.pendingSpawns, E.mirrors = {}, {}, {}, {}, {}
        E.pendingHits, E.hostHits, E.hostShots, E.clientShots = {}, {}, {}, {}
        E.hostAnims, E.clientAnims, E.unknown, E.props = {}, {}, {}, {}
        tryHook()
    end

    ---------------------------------------------------------------------------------------
    -- host

    -- The engine gives a dead enemy's address to a new one: an address alone made the newcomer
    -- look already tracked, and clients never saw it. The object name tells them apart.
    local function forget(id)
        local e = E.byId[id]
        if e and e.addr and E.idOf[e.addr] == id then E.idOf[e.addr] = nil end
        E.byId[id] = nil
    end

    local function tracked(actor)
        local id = E.idOf[actor:GetAddress()]
        local e = id and E.byId[id]
        if not e then return nil end
        return e.name == nameOf(actor) and id or nil
    end

    local function track(actor, send)
        local addr = actor:GetAddress()
        if tracked(actor) then return end
        local stale = E.idOf[addr]
        if stale and E.byId[stale] then send("ENEMY_DESPAWN", true, stale); forget(stale) end
        local id = E.nextId
        E.nextId = id + 1
        local path = classPath(actor)
        local _, nStages = stages(actor)
        E.idOf[addr] = id
        E.byId[id] = { actor = actor, path = path, addr = addr, name = nameOf(actor), boss = nStages ~= nil }
        local l, r = actor:K2_GetActorLocation(), actor:K2_GetActorRotation()
        send("ENEMY_SPAWN", true, id, path, l.X, l.Y, l.Z, r.Yaw)
        E.stats.spawned = E.stats.spawned + 1
        log(string.format("enemies: host tracks #%d %s", id, path:match("([^.]+)$") or path))
    end

    -- The intro sequence spawns its own boss into the level and into the enemy pool (at the origin,
    -- no controller, no collision, never moves; Boss_04, 2026-12-24). Clients got a second boss of it.
    local PROP_TICKS = 1200
    local function inSequence(actor)
        return actor:GetFullName():lower():find("boss", 1, true) ~= nil and not valid(actor.Controller)
            and actor:GetActorEnableCollision() == false
    end
    local function trackOrWait(actor, send)
        if tracked(actor) then return false end
        if inSequence(actor) then table.insert(E.props, { actor, PROP_TICKS }); return false end
        track(actor, send)
        return true
    end

    local function factor(f, players)
        f = tonumber(f) or 1
        if f <= 1 or players <= 1 then return 1 end
        return 1 + (f - 1) * (players - 1)
    end
    local function isBoss(path) return path:lower():find("boss", 1, true) ~= nil end

    -- Host, every tick while someone is connected: raise each tracked enemy's health once.
    -- Enemies alive before the first player joined are raised then (keeping their health ratio).
    function E.scaleHealth(players)
        local f = factor(E.scaling.health, players)
        if f <= 1 then return end
        for _, e in pairs(E.byId) do
            -- A boss gets its real health only after its intro (1800 -> 24258, 2026-12-24), which
            -- overwrote ours: it is raised again when its maximum is not the one we wrote.
            local again = e.boss and e.scaled and e.scaledMax and (e.scalings or 0) < 3 and not e.dead and valid(e.actor)
                and math.abs((num(e.actor, "MaxHealth") or e.scaledMax) - e.scaledMax) > 1
            if (not e.scaled or again) and not e.dead and valid(e.actor) then
                e.scaled = true
                local hp, maxHp = health(e.actor)
                if type(hp) == "number" and type(maxHp) == "number" and hp > 0 and maxHp > 0 then
                    e.actor.MaxHealth = maxHp * f
                    e.actor.Health = hp * f
                    e.scaledMax, e.scalings = maxHp * f, (e.scalings or 0) + 1
                    E.stats.scaled = E.stats.scaled + 1
                    if E.stats.scaled <= 3 then
                        log(string.format("enemies: health x%.2f %s %.0f -> %.0f", f, e.path:match("([^.]+)$") or e.path, maxHp, maxHp * f))
                    end
                end
            end
        end
    end

    -- Host: a new enemy entered the pool; maybe spawn extra copies of it next to it.
    function E.spawnExtras(actor, players)
        local addr = actor:GetAddress()
        if extraNames[nameOf(actor)] then return end
        local f = factor(E.scaling.count, players)
        if f <= 1 then return end
        local e = E.byId[E.idOf[addr]]
        if not e or isBoss(e.path) then return end
        local n = math.floor(f - 1)
        if math.random() < (f - 1) - n then n = n + 1 end
        if n <= 0 then return end
        local now = os.clock()
        local recent = {}
        for _, t in ipairs(extraTimes) do if now - t < 10 then table.insert(recent, t) end end
        extraTimes = recent
        local alive = 0
        for _, x in pairs(E.byId) do if not x.dead then alive = alive + 1 end end
        local cls = actor:GetClass()
        local world = actor:GetWorld()
        local l = actor:K2_GetActorLocation()
        local r = actor:K2_GetActorRotation()
        for _ = 1, n do
            if #extraTimes >= EXTRA_MAX_PER_10S or alive >= POOL_CAP then return end
            local ang = math.random() * 2 * math.pi
            local d = 140 + math.random() * 120
            local x = world:SpawnActor(cls, { X = l.X + math.cos(ang) * d, Y = l.Y + math.sin(ang) * d, Z = l.Z + 40 },
                { Pitch = 0, Yaw = r.Yaw, Roll = 0 })
            if valid(x) then
                extraNames[nameOf(x)] = true
                pcall(function() x:SpawnEnemyImmediate(false) end)
                table.insert(extraTimes, now)
                alive = alive + 1
                E.stats.extras = E.stats.extras + 1
                if E.stats.extras <= 3 then log("enemies: extra " .. (e.path:match("([^.]+)$") or e.path) .. " for #" .. E.idOf[addr]) end
            end
        end
    end

    -- Everything already tracked, to one client that joins mid-fight (sendTo is bound to it).
    function E.hostSendAll(sendTo)
        for id, e in pairs(E.byId) do
            -- not the dying ones: their ENEMY_DEATH is already out, the mirror would never go away
            if valid(e.actor) and not e.dead then
                local l, r = e.actor:K2_GetActorLocation(), e.actor:K2_GetActorRotation()
                sendTo("ENEMY_SPAWN", true, id, e.path, l.X, l.Y, l.Z, r.Yaw)
                e.sentAt = nil                              -- its state follows with the next batch
            end
        end
    end

    function E.hostAdoptPool(send)
        local gm = FindFirstOf("GM_LimaGameMode_C")
        if not valid(gm) then return end
        local pool = gm.EnemyPool
        for i = 1, pool:GetArrayNum() do
            local a = pool[i]
            if valid(a) then trackOrWait(a, send) end
        end
    end

    -- New world: our enemies went with the old one, and actors of it may still look valid. Those the
    -- hook has already queued (pendingAdds) belong to the new one.
    function E.hostWorldChanged()
        E.byId, E.idOf, E.props = {}, {}, {}
        E.hostHits, E.hostShots, E.hostAnims, E.noDrops = {}, {}, {}, {}
        E.hostAdoptPool(function() end)          -- nobody is in this world yet (session.lua, RESYNC)
    end

    -- Client hit intent (session.lua, already checked to come from a known peer).
    function E.hostOnHit(sender, id, dmg, dtype, x, y, z, bone)
        table.insert(E.hostHits, { sender = sender, id = id, dmg = dmg, dtype = dtype, x = x, y = y, z = z, bone = bone })
    end

    local damageTypes = {}
    local function applyHit(h)
        local e = E.byId[h.id]
        if not e or e.dead or not valid(e.actor) then return false, "no such enemy" end
        if type(h.dmg) ~= "number" or h.dmg ~= h.dmg or h.dmg <= 0 or h.dmg > MAX_HIT then return false, "bad damage" end
        local dtc = nil
        if h.dtype ~= "" then
            if damageTypes[h.dtype] == nil then damageTypes[h.dtype] = findClass(h.dtype) or false end
            dtc = damageTypes[h.dtype] or nil
        end
        if not dtc then return false, "unknown damage type " .. tostring(h.dtype) end
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local pc = FindFirstOf("PC_LimaPlayerController_C")
        local me = localPlayer()
        local hit = {}
        if h.bone ~= "" and h.bone ~= "None" then hit = { BoneName = FName(h.bone) } end
        -- The game's own path: TakeDamage -> ReceivePointDamage -> SetHealth (armour, crits) -> DeathEvent.
        E.applying = true
        local ok, err = pcall(function()
            gs:ApplyPointDamage(e.actor, h.dmg, { X = h.x, Y = h.y, Z = h.z }, hit,
                valid(pc) and pc or nil, valid(me) and me or nil, dtc)
        end)
        E.applying = false
        if not ok then return false, tostring(err) end
        E.aggro.noteHit(h.id, h.sender)
        return true
    end

    -- Each enemy bullet goes to the player the enemy is after (aggro.lua); without a choice, to
    -- the player nearest its muzzle. The enemy blueprint always aims at the host
    -- (GetPlayerCharacter(0)); when the target is a remote player, that client fires the same
    -- bullet at itself, keeping the shot's offset from "dead on", and aggro.lua re-aims the
    -- host's copy at the stand-in.
    local function routeShots(ctx)
        local shots = E.hostShots
        E.hostShots = {}
        if #shots == 0 or not ctx or not ctx.remote or #ctx.remote == 0 then return end
        local me = localPlayer()
        local hostPos = valid(me) and me:K2_GetActorLocation() or nil
        for _, s in ipairs(shots) do
            local best = nil
            local who = E.aggro.targetOf(s.id)
            local se = E.byId[s.id]
            -- a boss attack that clients replay fires its own bullets there
            if se and se.replayUntil and E.now < se.replayUntil then who = "host" end
            if who then
                if who ~= "host" then
                    for _, r in ipairs(ctx.remote) do if r.id == who then best = r end end
                end
            else
                local bestD = hostPos and dist2(s, hostPos) or math.huge
                for _, r in ipairs(ctx.remote) do
                    local d = dist2(s, r.pos)
                    if d < bestD then best, bestD = r, d end
                end
            end
            if best then
                local dp, dy = 0, 0
                if hostPos then
                    local sp, sy = quatToPY(s.q)
                    local ap, ay = lookAt(s, hostPos)
                    dp, dy = sp - ap, wrap(sy - ay)
                end
                ctx.sendTo(best.id, "ENEMY_SHOT", false, s.id, s.X, s.Y, s.Z, dp, dy, s.kind or 0)
                E.stats.shotsSent = E.stats.shotsSent + 1
                if E.stats.shotsSent <= 3 then
                    log(string.format("enemies: shot of #%d routed to %s (offset %.1f/%.1f)", s.id, tostring(best.id), dp, dy))
                end
            end
        end
    end

    function E.hostTick(dt, send, ctx)
        E.now = E.now + dt
        tryHook()
        local okA, errA = pcall(E.aggro.tick, dt, ctx and ctx.remote or {})
        if not okA then log("enemies: aggro tick failed: " .. tostring(errA)) end
        -- damage that landed on a stand-in goes to its player (PLAYER_HIT)
        local hits = E.aggro.hits
        E.aggro.hits = {}
        for _, h in ipairs(hits) do
            if ctx and ctx.sendTo then
                ctx.sendTo(h.peer, "PLAYER_HIT", true, h.amount)
                log(string.format("enemies: %.1f damage on %s's stand-in sent to them", h.amount, tostring(h.peer)))
            end
        end
        if ctx and ctx.peers == 0 then return end     -- nobody to send to; aggro still tidies up
        local okR, errR = pcall(routeShots, ctx)
        if not okR then log("enemies: shot routing failed: " .. tostring(errR)) end
        local adds = E.pendingAdds
        E.pendingAdds = {}
        local players = 1 + ((ctx and ctx.peers) or 0)
        for _, a in ipairs(adds) do
            if valid(a) then
                if trackOrWait(a, send) then
                    local ok, err = pcall(E.spawnExtras, a, players)
                    if not ok then log("enemies: extra spawn failed: " .. tostring(err)) end
                end
            end
        end
        for i = #E.props, 1, -1 do
            local p = E.props[i]
            p[2] = p[2] - 1
            if p[2] <= 0 or not valid(p[1]) then table.remove(E.props, i)
            elseif not inSequence(p[1]) then table.remove(E.props, i); if not tracked(p[1]) then track(p[1], send) end end
        end
        local okS, errS = pcall(E.scaleHealth, players)
        if not okS then log("enemies: health scaling failed: " .. tostring(errS)) end

        local hits = E.hostHits
        E.hostHits = {}
        for _, h in ipairs(hits) do
            local ok, applied, why = pcall(applyHit, h)
            if ok and applied then
                E.stats.hitsApplied = E.stats.hitsApplied + 1
                if E.stats.hitsApplied <= 3 then
                    log(string.format("enemies: applied client hit #%d %.1f %s", h.id, h.dmg, h.dtype:match("([^.]+)$") or h.dtype))
                end
            else
                E.stats.hitsRejected = E.stats.hitsRejected + 1
                if E.stats.hitsRejected <= 5 then
                    log("enemies: client hit #" .. tostring(h.id) .. " not applied: " .. tostring(ok and why or applied))
                end
            end
        end

        local anims = E.hostAnims
        E.hostAnims = {}
        for _, ev in ipairs(anims) do
            local e = E.byId[ev.id]
            if e and not e.dead then
                if ev.op == ANIM_ATTACK then
                    e.replayUntil = E.now + BOSS_REPLAY_FOR
                    e.attackAt = E.now
                    send("ENEMY_ANIM", true, ev.id, ANIM_ATTACK, ev.n or 0, 0, "", "")
                    E.stats.anims = E.stats.anims + 1
                elseif ev.op == ANIM_STAGE then
                    send("ENEMY_ANIM", true, ev.id, ANIM_STAGE, ev.n, 0, "", "")
                elseif not (e.boss and ev.path:find("Attack", 1, true)) then
                    -- a boss's attack montages come with the replayed attack
                    send("ENEMY_ANIM", true, ev.id, ANIM_MONTAGE, ev.rate, ev.pos, ev.path, ev.section)
                    E.stats.anims = E.stats.anims + 1
                end
            end
        end

        timer = timer + dt
        if timer < STATE_EVERY then return end
        timer = 0
        for id, e in pairs(E.byId) do
            local at = valid(e.actor) and e.dead and e.actor:K2_GetActorLocation()
            if at and (at.X ~= 0 or at.Y ~= 0 or at.Z ~= 0) then
                -- nothing more to say until the game removes the body (then ENEMY_DESPAWN). A removed
                -- actor stays "valid", at the origin, until the next garbage collection: the clients
                -- kept the body for up to a minute longer than the host.
            elseif valid(e.actor) and not e.dead then
                local l, r = e.actor:K2_GetActorLocation(), e.actor:K2_GetActorRotation()
                local hp, maxHp = health(e.actor)
                hp, maxHp = hp or -1, maxHp or -1
                local moved = not e.sentAt or E.now - e.sentAt >= STATE_KEEPALIVE or hp ~= e.sHp or maxHp ~= e.sMax
                    or math.abs(l.X - e.sX) > 1 or math.abs(l.Y - e.sY) > 1 or math.abs(l.Z - e.sZ) > 1 or math.abs(wrap(r.Yaw - e.sYaw)) > 1
                if moved then
                    e.sentAt, e.sX, e.sY, e.sZ, e.sYaw, e.sHp, e.sMax = E.now, l.X, l.Y, l.Z, r.Yaw, hp, maxHp
                    send("ENEMY_STATE", false, id, l.X, l.Y, l.Z, r.Yaw, hp, maxHp)
                end
                local empty = hp <= 0 and hp ~= -1 or (hp == -1 and (num(e.actor, "Health") or 1) <= 0)
                local okL, alive = pcall(function() return e.actor["Alive?"] end)
                if okL and alive == true then e.wasAlive = true end
                if (okL and alive == false and e.wasAlive) or (empty and not e.boss) then
                    e.dead = true
                    send("ENEMY_DEATH", true, id, E.noDrops[e.actor:GetAddress()] and 1 or 0)
                    log("enemies: host #" .. id .. " died" .. (e.boss and " (boss)" or ""))
                elseif empty and e.boss then
                    -- the end of a boss stage is not its death
                    local stage, of = stages(e.actor)
                    if e.stageSeen ~= stage then
                        e.stageSeen = stage
                        log(string.format("enemies: boss #%d finished a stage, %s of %s left", id, tostring((stage or 0) + 1), tostring(of)))
                    end
                end
            else
                send("ENEMY_DESPAWN", true, id)
                forget(id)
                E.stats.removed = E.stats.removed + 1
            end
        end
    end

    -- Host: is this actor a boss whose current attack clients replay by themselves? (damagesync.lua:
    -- its blasts are not forwarded then, they happen there anyway)
    function E.isReplayedBoss(actor)
        if E.role ~= "host" or not valid(actor) then return false end
        local e = E.byId[E.idOf[actor:GetAddress()] or -1]
        return e ~= nil and e.replayUntil ~= nil and E.now < e.replayUntil
    end

    ---------------------------------------------------------------------------------------
    -- client

    function E.clientOnSpawn(id, path, x, y, z, yaw)
        E.unknown[id] = nil
        if E.byId[id] then return end
        for _, p in ipairs(E.pendingSpawns) do if p.id == id then return end end
        table.insert(E.pendingSpawns, { id = id, path = path, x = x, y = y, z = z, yaw = yaw })
    end

    -- An enemy that died or vanished while its mirror was still waiting to be made.
    local function dropPending(id)
        for i = #E.pendingSpawns, 1, -1 do
            if E.pendingSpawns[i].id == id then table.remove(E.pendingSpawns, i) end
        end
    end

    -- Our world was (re)loaded: every mirror went with the old one. session.lua asks the host for
    -- the enemies again once we are in its level (RESYNC).
    -- sameWorld: only our copies are out of date (reconnected), so take them down.
    function E.clientWorldChanged(sameWorld)
        if sameWorld then
            for _, e in pairs(E.byId) do
                if valid(e.actor) then pcall(function() e.actor:K2_DestroyActor() end) end
            end
        end
        E.byId, E.mirrors, E.pendingSpawns, E.pendingAdds = {}, {}, {}, {}
        E.pendingHits, E.clientShots, E.clientAnims, E.unknown = {}, {}, {}, {}
    end

    -- True once when the host keeps talking about enemies we have no mirror of (a lost spawn).
    function E.clientMissing()
        for id, n in pairs(E.unknown) do
            if n >= 40 then E.unknown = {}; return id end
        end
        return nil
    end

    function E.clientOnState(now, id, x, y, z, yaw, hp, maxHp)
        local e = E.byId[id]
        if not e then
            for _, p in ipairs(E.pendingSpawns) do
                if p.id == id then p.x, p.y, p.z, p.yaw = x, y, z, yaw; return end
            end
            E.unknown[id] = (E.unknown[id] or 0) + 1
            return
        end
        local s = e.samples
        local l = s[#s]
        if l and (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2 > JUMP * JUMP then
            for i = #s, 1, -1 do s[i] = nil end          -- it teleported: no gliding through the map
        end
        table.insert(s, { t = now, X = x, Y = y, Z = z, Yaw = yaw })
        while #s > 2 and s[2].t < now - KEEP do table.remove(s, 1) end
        if hp and hp >= 0 then e.hostHp, e.hostMaxHp = hp, maxHp end
    end

    function E.clientOnAnim(id, op, a, b, path, section)
        if #E.clientAnims < 64 then table.insert(E.clientAnims, { id = id, op = op, a = a, b = b, path = path, section = section }) end
    end

    -- Network loop: the montage / boss attack on our mirror. The local copy of a boss attack aims at
    -- and hurts our own player, as the game's code does for player 0.
    local function replayAnims()
        local list = E.clientAnims
        E.clientAnims = {}
        for _, ev in ipairs(list) do
            local e = E.byId[ev.id]
            if e and valid(e.actor) and not e.dead and not e.dieQueued then
                local ok, err = pcall(function()
                    if ev.op == ANIM_ATTACK then
                        e.actor:PerformAttack(math.floor(ev.a + 0.5))
                    elseif ev.op == ANIM_STAGE then
                        -- everyone gets a copy of the stage's loot too
                        e.actor.Stage = math.floor(ev.a + 0.5)
                        e.actor:SpawnBossStageLoot()
                        log(string.format("enemies: boss mirror #%d, stage %d, loot dropped", ev.id, e.actor.Stage))
                    else
                        local m = loading.get(ev.path)
                        if valid(m) then
                            local sec = ev.section ~= "" and ev.section ~= "None" and FName(ev.section) or FName("None")
                            e.actor:PlayAnimMontage(m, ev.a > 0 and ev.a or 1, sec)
                        end
                    end
                end)
                E.stats.anims = E.stats.anims + 1
                if E.stats.anims <= 5 or not ok and E.stats.anims <= 50 then
                    log(string.format("enemies: mirror #%d plays %s%s", ev.id, ev.op == ANIM_ATTACK and ("attack " .. math.floor(ev.a + 0.5)) or (ev.path:match("([^.]+)$") or ev.path),
                        ok and "" or (" FAILED " .. tostring(err))))
                end
            end
        end
    end

    function E.clientOnShot(id, x, y, z, dp, dy, kind)
        if #E.clientShots >= MAX_SHOTS_QUEUED then return end
        table.insert(E.clientShots, { id = id, X = x, Y = y, Z = z, dp = dp, dy = dy, kind = kind })
    end

    -- Network loop: fire the routed bullets at our own player from the host muzzle position.
    local function replayShots()
        local shots = E.clientShots
        E.clientShots = {}
        if #shots == 0 then return end
        local me = localPlayer()
        local pc = FindFirstOf("PC_LimaPlayerController_C")
        if not valid(me) or not valid(pc) then return end
        local target = me:K2_GetActorLocation()
        for _, s in ipairs(shots) do
            local e = E.byId[s.id]
            if e and not e.dead and not e.dieQueued then
                local ap, ay = lookAt(s, target)
                local q = pyToQuat(ap + s.dp, ay + s.dy)
                local ok, err = pcall(function()
                    pc:FireProjectileFromPool({ Translation = { X = s.X, Y = s.Y, Z = s.Z }, Rotation = q,
                        Scale3D = { X = 1, Y = 1, Z = 1 } }, s.kind, nil)
                end)
                E.stats.shotsReplayed = E.stats.shotsReplayed + 1
                if E.stats.shotsReplayed <= 3 or not ok then
                    log("enemies: replayed shot of #" .. s.id .. (ok and "" or (" FAILED " .. tostring(err))))
                end
            end
        end
    end

    function E.clientOnDeath(id, noDrops)
        local e = E.byId[id]
        if e then e.dieQueued, e.noDrops = true, noDrops == 1 else dropPending(id) end
    end

    function E.clientOnDespawn(id)
        local e = E.byId[id]
        E.unknown[id] = nil
        if not e then dropPending(id); return end
        E.byId[id] = nil
        if e.addr then E.mirrors[e.addr] = nil end
        if valid(e.actor) then
            E.mirrors[e.actor:GetAddress()] = nil
            pcall(function() e.actor:K2_DestroyActor() end)
        end
        E.stats.removed = E.stats.removed + 1
    end

    -- Network loop: send the hit intents the damage hooks queued (reliable: a lost hit is a
    -- lost kill).
    function E.clientFlushHits(send)
        if #E.pendingHits == 0 then return end
        local hits = E.pendingHits
        E.pendingHits = {}
        for _, h in ipairs(hits) do
            send("ENEMY_HIT", true, h.id, h.dmg, h.dtype, h.x, h.y, h.z, h.bone)
            E.stats.hitsSent = E.stats.hitsSent + 1
            if E.stats.hitsSent <= 3 then
                log(string.format("enemies: hit intent #%d %.1f %s", h.id, h.dmg, h.dtype:match("([^.]+)$") or h.dtype))
            end
        end
    end

    -- A mirror must never lose health or die from local damage: the host decides. With
    -- bCanBeDamaged off, APawn::TakeDamage ignores the hit (no ReceivePointDamage, no local
    -- SetHealth/DeathEvent/drops), while our ApplyPointDamage hook still sees it first.
    local function guard(actor)
        pcall(function() if actor.bCanBeDamaged ~= false then actor.bCanBeDamaged = false end end)
    end

    -- The arena and its boss know each other; the boss of a client's arena is our mirror.
    local function linkArena(actor)
        local l = actor:K2_GetActorLocation()
        local best, bestD = nil, 20000 * 20000
        for _, a in ipairs(FindAllOf("BP_BossFightArena_Master_C") or {}) do
            if valid(a) and not a:GetFullName():find("Default__", 1, true) then
                local m = a:K2_GetActorLocation()
                local d = (l.X - m.X) ^ 2 + (l.Y - m.Y) ^ 2
                if d < bestD then best, bestD = a, d end
            end
        end
        if not best then return end
        local ok, err = pcall(function() actor.ArenaOwner = best; best.BossActor = actor end)
        log("enemies: boss mirror linked to " .. best:GetClass():GetFName():ToString() .. " " .. (ok and "ok" or tostring(err)))
    end

    local function spawnMirror(world, p)
        local cls, why = loading.get(p.path)
        if why == "loading" then                     -- spawning it now would crash the game (loading.lua)
            if not p.waiting then
                p.waiting = os.clock()
                E.stats.waited = (E.stats.waited or 0) + 1
                if E.stats.waited <= 10 then log(string.format("enemies: mirror #%d waits, %s is still being loaded", p.id, p.path:match("([^.]+)$") or p.path)) end
            end
            table.insert(E.pendingSpawns, p)
            return
        end
        if not cls then log("enemies: class not loadable " .. p.path); return end
        if p.waiting and E.stats.waited <= 10 then log(string.format("enemies: mirror #%d waited %.2f s", p.id, os.clock() - p.waiting)) end
        local actor = world:SpawnActor(cls, { X = p.x, Y = p.y, Z = p.z }, { Pitch = 0, Yaw = p.yaw, Roll = 0 })
        if not valid(actor) then log("enemies: spawn failed for #" .. p.id); return end
        E.mirrors[actor:GetAddress()] = p.id         -- before anything can call AddEnemyPool
        guard(actor)
        -- No local brain: the host's AI drives this enemy. Destroying the controller leaves a
        -- plain character we move ourselves; movement mode None stops gravity/walking fighting
        -- the teleports (EMovementMode::MOVE_None = 0).
        pcall(function()
            local c = actor.Controller
            if valid(c) then c:K2_DestroyActor() end
        end)
        pcall(function() actor.CharacterMovement:SetMovementMode(0, 0) end)
        local _, nStages = stages(actor)
        E.byId[p.id] = { actor = actor, path = p.path, samples = p.samples or {}, addr = actor:GetAddress(), name = nameOf(actor),
            boss = nStages ~= nil, tries = p.tries or 0, madeAt = os.clock() }
        if nStages then linkArena(actor) end
        E.stats.spawned = E.stats.spawned + 1
        log(string.format("enemies: client mirror #%d %s", p.id, p.path:match("([^.]+)$") or p.path))
    end

    -- Network loop (game-thread task): spawn queued mirrors, remove the client's own enemies.
    function E.clientTick(world)
        tryHook()
        if valid(world) then
            local spawns = E.pendingSpawns
            E.pendingSpawns = {}
            for _, p in ipairs(spawns) do
                local ok, err = pcall(spawnMirror, world, p)
                if not ok then log("enemies: mirror #" .. p.id .. " failed: " .. tostring(err)) end
            end
        end
        for i = #E.props, 1, -1 do
            local p = E.props[i]
            if os.clock() > p[2] then
                table.remove(E.props, i)
                if valid(p[1]) and nameOf(p[1]) == p[3] and inSequence(p[1]) then pcall(function() p[1]:K2_DestroyActor() end) end
            end
        end
        -- The AI controller is attached after SpawnActor returns, so destroying it at spawn
        -- time did nothing (self-test 2026-11-04). Strip it whenever it shows up; UnPossess +
        -- K2_DestroyActor keeps it gone.
        for id, e in pairs(E.byId) do
            if valid(e.actor) then
                guard(e.actor)
                local c = nil
                pcall(function() c = e.actor.Controller end)
                if valid(c) then
                    pcall(function() c:UnPossess() end)
                    pcall(function() c:K2_DestroyActor() end)
                    pcall(function() e.actor.CharacterMovement:SetMovementMode(0, 0) end)
                    if not e.brainless then log("enemies: mirror #" .. id .. " AI controller removed") end
                    e.brainless = true
                end
                -- Host health -> mirror (and its bar); keep the mirror alive until the host
                -- says it died, so local damage alone never kills it.
                -- An enemy works out its own health again some time after it was made (a boss after its
                -- intro): 64172 here, 53022 on the host, until its next hit. So look once a second.
                if e.shownHp and (e.hostMaxHp or 0) > 0 and os.clock() >= (e.hpCheck or 0) then
                    e.hpCheck = os.clock() + 1
                    local own = num(e.actor, "MaxHealth")
                    if own and math.abs(own - e.hostMaxHp) > 1 then e.shownHp = nil end
                end
                if e.hostHp and e.hostHp ~= e.shownHp and not e.dead then
                    e.shownHp = e.hostHp
                    local hp = math.max(e.hostHp, 1)
                    if hud and hud.applyEnemyHealth then
                        pcall(hud.applyEnemyHealth, e.actor, { hp = hp, maxHp = e.hostMaxHp })
                    end
                end
                if e.dieQueued and not e.dead then
                    e.dead = true
                    -- Co-op rule "everyone gets a copy" (user, 2026-11-05): the mirror drops loot in
                    -- this client's own world (BypassDrops? = false), so every player picks up their
                    -- own money/ammo/health. The host's enemy drops on the host.
                    -- InitiateDeathEvent is what the game itself calls. DeathEvent (0.15.0 and earlier) is
                    -- only the last part of it: loot and effects, but the enemy stayed "alive" and
                    -- on its feet until the host's body was gone (traced 2026-12-24).
                    -- A boss copy still thinks it is in its first stage: DeathEvent would only move it on.
                    local ok, err = pcall(function()
                        if e.boss then
                            -- the boss's own way to die: FinalDeathEvent -> arena BossDefeated -> rewards, hatch
                            e.actor.Stage = 0
                            linkArena(e.actor)
                        end
                        e.actor:InitiateDeathEvent(e.noDrops or not DROPS_ON_CLIENTS, false)
                    end)
                    log("enemies: mirror #" .. id .. " death " .. (ok and "played" or ("FAILED: " .. tostring(err))))
                end
            end
        end

        -- A mirror the game removed (streaming, a kill volume) is made again where the host has it.
        for id, e in pairs(E.byId) do
            if not valid(e.actor) and not e.dead and not e.dieQueued then
                E.byId[id] = nil
                if e.addr then E.mirrors[e.addr] = nil end
                local s = e.samples and e.samples[#e.samples]
                if s and (e.tries or 0) < RESPAWN_TRIES then
                    table.insert(E.pendingSpawns, { id = id, path = e.path, x = s.X, y = s.Y, z = s.Z, yaw = s.Yaw, tries = (e.tries or 0) + 1 })
                    E.stats.respawned = E.stats.respawned + 1
                    if E.stats.respawned <= 5 then log("enemies: mirror #" .. id .. " was gone, making it again") end
                end
            end
        end

        local okA, errA = pcall(replayAnims)
        if not okA then log("enemies: animation replay failed: " .. tostring(errA)) end
        local okS, errS = pcall(replayShots)
        if not okS then log("enemies: shot replay failed: " .. tostring(errS)) end

        local adds = E.pendingAdds
        E.pendingAdds = {}
        for _, a in ipairs(adds) do
            local mid = valid(a) and E.mirrors[a:GetAddress()] or nil
            local me = mid and E.byId[mid]
            local ours = mid ~= nil and (me == nil or me.name == nil or me.name == nameOf(a))
            if valid(a) and not ours and inSequence(a) then
                -- The boss of our intro sequence: the sequence removes it, but not always (two were
                -- left after joining in the middle of a fight, 2026-12-24).
                table.insert(E.props, { a, os.clock() + PROP_LIFE, nameOf(a) })
            elseif valid(a) and not ours then
                pcall(function() a:K2_DestroyActor() end)
                E.stats.killedLocal = E.stats.killedLocal + 1
                log("enemies: removed a locally spawned enemy (host owns enemies)")
            end
        end
    end

    -- Per frame (ReceiveTick hook): transforms only, no spawning.
    function E.clientRender(now)
        local rt = now - INTERP_DELAY
        for _, e in pairs(E.byId) do
            local s = e.samples
            if valid(e.actor) and s and #s > 0 then
                local a, b = s[1], s[#s]
                if rt >= b.t then a = b
                else
                    for i = #s, 2, -1 do
                        if s[i - 1].t <= rt then a, b = s[i - 1], s[i]; break end
                    end
                end
                local x, y, z, yaw = a.X, a.Y, a.Z, a.Yaw
                if b ~= a and b.t > a.t then
                    local t = math.max(0, math.min(1, (rt - a.t) / (b.t - a.t)))
                    x, y, z, yaw = lerp(a.X, b.X, t), lerp(a.Y, b.Y, t), lerp(a.Z, b.Z, t), lerpYaw(a.Yaw, b.Yaw, t)
                end
                e.actor:K2_SetActorLocationAndRotation({ X = x, Y = y, Z = z }, { Pitch = 0, Yaw = yaw, Roll = 0 }, false, {}, true)
                -- speed for the walk/run animations (see the header)
                local dt = b.t - a.t
                local v = { X = 0, Y = 0, Z = 0 }
                if b ~= a and dt > 0.01 and rt < b.t then
                    v = { X = (b.X - a.X) / dt, Y = (b.Y - a.Y) / dt, Z = (b.Z - a.Z) / dt }
                end
                if v.X ~= 0 or v.Y ~= 0 or v.Z ~= 0 or e.moving then
                    e.moving = v.X ~= 0 or v.Y ~= 0 or v.Z ~= 0
                    e.actor.CharacterMovement.Velocity = v
                end
            end
        end
    end

    function E.clear()
        pcall(E.aggro.clear)
        if E.role == "client" then
            for _, e in pairs(E.byId) do
                if valid(e.actor) then pcall(function() e.actor:K2_DestroyActor() end) end
            end
        end
        E.byId, E.idOf, E.pendingAdds, E.pendingSpawns, E.mirrors = {}, {}, {}, {}, {}
        E.pendingHits, E.hostHits, E.hostShots, E.clientShots = {}, {}, {}, {}
        E.hostAnims, E.clientAnims, E.unknown = {}, {}, {}
        E.role = nil
    end

    function E.count()
        local n = 0
        for _ in pairs(E.byId) do n = n + 1 end
        return n
    end

    return E
end

return M
