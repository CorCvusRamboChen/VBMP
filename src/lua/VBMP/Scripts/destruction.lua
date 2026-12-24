-- Destruction sync v1 (Phase 3.5): "object X broke" events, both directions, host relays.
-- Evidence: research/phase3-06-destruction.md (build 23764881, single-instance trace 2026-11-05).
--
--   * Placed destructibles derive from BP_PreDestructibleItem_Master_C (StaticMeshActor) with
--     CurrentHealth (500 for a building tile). Bullets/explosions damage them through the normal
--     damage path (ReceiveAnyDamage); at 0 the object swaps itself for a fracturing Geometry
--     Collection. Chaos force fields (ChaosFromPool) do NOT break an intact object.
--   * "It broke" shows up as one of: Master.Swap / Master.CALL_InitialDestroyEffects (props and
--     building pieces), Building.BatchDestroyEvent (building pieces and glass),
--     Glass.DestroyGlassManual (glass never calls Swap and keeps its CurrentHealth).
--   * Reproducing a break: lethal ApplyPointDamage (DamageType_Normal_C) works for tiles and glass;
--     calling DestroyObject() directly did nothing.
--   * Objects live in runtime level instances (/_Generated_/<id>_LevelInstance_N), so the full
--     path is not a cross-machine id. Key = actor name (contains the UAID) + location (rounded);
--     the same sublevel placed twice has equal names but different locations.
--
-- Both sides send their own breaks (any cause: bullets, dash, explosions, enemies, replayed
-- shots); the host validates, applies and relays. A break is never sent back to where it came
-- from (known set). Hooks only queue; damage is applied in tick() (network loop).

local M = {}

local D = "/Game/ProjectLima/Blueprints/Chaos/DestructibleItems/"
local MASTER = D .. "BP_PreDestructibleItem_Master.BP_PreDestructibleItem_Master_C"
local BUILDING = D .. "BP_PreDestructibleItem_Master_Building.BP_PreDestructibleItem_Master_Building_C"
local GLASS = D .. "BP_PreDestructibleItem_Master_Building_Glass.BP_PreDestructibleItem_Master_Building_Glass_C"
local BREAK_HOOKS = {
    MASTER .. ":Swap",
    MASTER .. ":CALL_InitialDestroyEffects",
    BUILDING .. ":BatchDestroyEvent",
    GLASS .. ":DestroyGlassManual",
}
local DAMAGE_TYPE = "/Game/ProjectLima/Blueprints/Damage/DamageType_Normal.DamageType_Normal_C"

local GRID = 50             -- location rounding for keys (static actors: identical on every machine)
local MATCH_DIST = 150      -- receiver: same name within this distance is the same object
-- Waiting breaks are looked up together in one index (name -> actors) of every breakable that is
-- loaded. Not by the class in the name: a piece whose class was swapped in the editor keeps its old
-- name (BP_DST_DBK_Wall_Tile_A_C_UAID_... of class BP_DST_DBK_Wall_End_A_C, 2026-12-24), and up to
-- 0.13.0 those never broke on the other side. Objects not streamed in yet stay queued.
local BASE_CLASS = "BP_PreDestructibleItem_Master_C"
local SCAN_EVERY = 0.1      -- s between two look-ups at most
local RETRY_NEW = 2.0       -- s until the next one while a waiting break is younger than NEW_FOR
local RETRY_OLD = 15.0      -- ... and afterwards
local NEW_FOR = 20.0
local MAX_PER_TICK = 16     -- breaks applied per tick (a collapsing building is dozens at once)
local HOOK_EVERY = 1.0

local function valid(o) return type(o) == "userdata" and o:IsValid() end
local function r(v) return math.floor(v / GRID + 0.5) end
local function keyOf(name, x, y, z) return string.format("%s@%d,%d,%d", name, r(x), r(y), r(z)) end

function M.new(log)
    local S = {
        role = nil,
        known = {},       -- key -> true: broken here or already applied (never re-sent)
        outbox = {},      -- our own breaks to send: { name, x, y, z }
        inbox = {},       -- breaks to apply: { name, x, y, z, from, at }
        broken = {},      -- name -> { { x, y, z } } of what broke here, whoever did it
        history = {},     -- host: every break this level, for players who join later
        stats = { sent = 0, received = 0, applied = 0, already = 0, relayed = 0, scans = 0, scanMs = 0 },
    }
    local now, hookT = 0, HOOK_EVERY
    local hooked = {}
    local scanAt = 0

    -- A broken piece loses its root component, and with it its location (0, 0, 0).
    local function nowhere(x, y, z) return math.abs(x) + math.abs(y) + math.abs(z) < 1 end
    local function near(ax, ay, az, bx, by, bz)
        return (ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2 <= MATCH_DIST * MATCH_DIST
    end
    local function noteBroken(name, x, y, z)
        local l = S.broken[name]
        if not l then l = {}; S.broken[name] = l end
        l[#l + 1] = { x, y, z }
    end
    local function brokenHere(ev)
        for _, b in ipairs(S.broken[ev.name] or {}) do
            if nowhere(b[1], b[2], b[3]) or nowhere(ev.x, ev.y, ev.z) or near(b[1], b[2], b[3], ev.x, ev.y, ev.z) then return true end
        end
        return false
    end
    local applying = false
    -- Names that are the same in both worlds: placed in the level, or the doors of a placed car
    -- (Door_L_GEN_VARIABLE_..._CAT_0; the same on every car of that kind, so only with its place).
    -- A door that came off is renamed DESTROYED_..._CHILDACTOR_n, different on each side.
    local function shared(name) return name:find("_UAID_", 1, true) ~= nil or name:find("^Door_.*_GEN_VARIABLE_") ~= nil end

    local function onBreak(self, path)
        if not S.role then return end
        local a = self:get()
        if not valid(a) then return end
        -- A wall that breaks also calls BatchDestroyEvent on its whole neighbours (Swapped? false,
        -- health 500, 2026-12-24). Counting those as broken kept their real break from being sent.
        if path == BUILDING .. ":BatchDestroyEvent" and a["Swapped?"] ~= true then return end
        local name = a:GetFName():ToString()
        if not shared(name) then return end
        local l = a:K2_GetActorLocation()
        local key = keyOf(name, l.X, l.Y, l.Z)
        if S.known[key] then return end         -- already sent, or it is a break we are applying
        S.known[key] = true
        noteBroken(name, l.X, l.Y, l.Z)
        if applying then return end             -- knock-on of a remote break: theirs, not ours
        table.insert(S.outbox, { name = name, x = l.X, y = l.Y, z = l.Z })
    end

    local function tryHooks()
        for _, path in ipairs(BREAK_HOOKS) do
            if not hooked[path] then
                local ok = pcall(RegisterHook, path, function(self) pcall(onBreak, self, path) end)
                if ok then hooked[path] = true; log("destruction: hooked " .. path:match("([%w_]+:[%w_]+)$")) end
            end
        end
    end

    function S.setRole(role)
        S.role = role
        S.known, S.broken, S.outbox, S.inbox, S.history = {}, {}, {}, {}, {}
        tryHooks()
    end

    -- The world was (re)loaded: everything in it is whole again (session.lua calls this).
    function S.worldChanged()
        if #S.history > 0 then log("destruction: new world, forgetting " .. #S.history .. " breaks") end
        S.known, S.broken, S.outbox, S.inbox, S.history = {}, {}, {}, {}, {}
    end

    function S.waiting() return #S.inbox end

    -- A break from the network (host: from a client, `from` = its id; client: from the host).
    function S.onRemote(name, x, y, z, from)
        if type(name) ~= "string" or not shared(name) then return end
        S.stats.received = S.stats.received + 1
        table.insert(S.inbox, { name = name, x = x, y = y, z = z, from = from, at = now })
        scanAt = math.min(scanAt, now + SCAN_EVERY)
    end

    -- name -> { actors } of everything breakable that is loaded
    local function index()
        local t0 = os.clock()
        local byName = {}
        for _, a in ipairs(FindAllOf(BASE_CLASS) or {}) do
            if valid(a) then
                local n = a:GetFName():ToString()
                local l = byName[n]
                if l then l[#l + 1] = a else byName[n] = { a } end
            end
        end
        S.stats.scans = S.stats.scans + 1
        S.stats.scanMs = math.max(S.stats.scanMs, (os.clock() - t0) * 1000)
        return byName
    end

    -- The actor a break is about: the same name (level instances repeat names) at the same place, or
    -- the only whole one of that name when the sender could not tell where it was.
    local function pick(byName, ev)
        local whole, n = nil, 0
        for _, a in ipairs(byName[ev.name] or {}) do
            if a["Swapped?"] ~= true then
                local l = a:K2_GetActorLocation()
                if near(l.X, l.Y, l.Z, ev.x, ev.y, ev.z) then return a end
                whole, n = a, n + 1
            end
        end
        if n == 1 and nowhere(ev.x, ev.y, ev.z) then return whole end
        return nil
    end

    -- "broken" = swapped for its fracture geometry, or (glass) the break already ran here.
    local function apply(ev, obj)
        local l = obj:K2_GetActorLocation()
        local key = keyOf(ev.name, l.X, l.Y, l.Z)
        if S.known[key] or obj["Swapped?"] == true then
            S.known[key] = true
            S.stats.already = S.stats.already + 1
            return "already"
        end
        S.known[key] = true                      -- before the damage: our break hooks must not echo it
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local dt = StaticFindObject(DAMAGE_TYPE)
        if not valid(dt) then pcall(LoadAsset, DAMAGE_TYPE); dt = StaticFindObject(DAMAGE_TYPE) end
        local pc = FindFirstOf("PC_LimaPlayerController_C")
        local me = valid(pc) and pc.Pawn or nil
        local hp = obj.CurrentHealth
        if type(hp) ~= "number" or hp < 0 then hp = 0 end
        applying = true
        require("aggro").busy = true
        local ok, err = pcall(function()
            gs:ApplyPointDamage(obj, hp + 1, { X = 0, Y = 0, Z = -1 }, {}, valid(pc) and pc or nil, valid(me) and me or nil, dt)
        end)
        applying = false
        require("aggro").busy = false
        if not ok then log("destruction: applying " .. ev.name .. " failed: " .. tostring(err)) end
        S.stats.applied = S.stats.applied + 1
        if S.stats.applied <= 5 then log("destruction: applied " .. ev.name) end
        return "applied"
    end

    -- Network loop. send(name, x, y, z, exceptPeer) = host: to every client but exceptPeer;
    -- client: to the host.
    function S.tick(dt, send)
        now = now + dt
        hookT = hookT + dt
        if hookT >= HOOK_EVERY then hookT = 0; tryHooks() end
        local out = S.outbox
        S.outbox = {}
        for _, b in ipairs(out) do
            send(b.name, b.x, b.y, b.z, nil)
            S.stats.sent = S.stats.sent + 1
            if S.role == "host" then table.insert(S.history, b) end
            if S.stats.sent <= 5 then log("destruction: broke " .. b.name) end
        end

        if now < scanAt then return end
        if #S.inbox == 0 then return end
        local byName = index()
        local keep, done, young = {}, 0, false
        for _, ev in ipairs(S.inbox) do
            local obj = done < MAX_PER_TICK and pick(byName, ev) or nil
            if obj then
                done = done + 1
                local ok, res = pcall(apply, ev, obj)
                if not ok then log("destruction: apply error " .. tostring(res))
                elseif S.role == "host" and res == "applied" then
                    send(ev.name, ev.x, ev.y, ev.z, ev.from)            -- to the other clients
                    S.stats.relayed = S.stats.relayed + 1
                    table.insert(S.history, ev)
                end
            elseif done < MAX_PER_TICK and brokenHere(ev) then
                S.stats.already = S.stats.already + 1
            else
                table.insert(keep, ev)
                if now - ev.at < NEW_FOR then young = true end
            end
        end
        S.inbox = keep
        scanAt = now + (done >= MAX_PER_TICK and SCAN_EVERY or (young and RETRY_NEW or RETRY_OLD))
    end

    -- Host: everything broken on this level so far, to one client that just joined.
    function S.hostSendAll(sendTo)
        for _, b in ipairs(S.history) do sendTo(b.name, b.x, b.y, b.z) end
        if #S.history > 0 then log("destruction: sent " .. #S.history .. " earlier breaks to a new player") end
    end

    function S.clear()
        S.role = nil
        S.known, S.broken, S.outbox, S.inbox, S.history = {}, {}, {}, {}, {}
    end

    return S
end

return M
