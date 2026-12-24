-- CI: host and client sessions (session.lua, codec.lua) talking over an in-memory link, with the
-- game-side modules replaced by recorders. Covers what can go wrong without a game: joining while
-- the host world loads, world changes on either side, dropped connections, stale players.
-- Run with lua5.4 from the repo root.
package.path = "src/lua/VBMP/Scripts/?.lua;" .. package.path
FindFirstOf = function() return nil end
FindAllOf = function() return nil end
StaticFindObject = function() return nil end
local sessionLib = require("session")

local bad, checks = 0, 0
local function check(name, ok, extra)
    checks = checks + 1
    if not ok then bad = bad + 1; print("FAIL " .. name .. (extra and (": " .. tostring(extra)) or "")) end
end

-- link: messages queued by send, delivered at the other end's next poll after flush
local function link()
    local q = { [1] = {}, [2] = {} }
    local L = { cut = false }
    function L.end_(id)
        local peer = 3 - id
        local pending = {}
        local T = { kind = "localfile", selfId = id, peerId = peer, stats = { sent = 0, recv = 0, sendFail = 0 } }
        function T.accept() return true end
        function T.send(_, bytes) pending[#pending + 1] = bytes end
        function T.flush()
            if not L.cut then for _, b in ipairs(pending) do table.insert(q[peer], b) end end
            pending = {}
        end
        function T.poll(h)
            local list = q[id]
            q[id] = {}
            for _, b in ipairs(list) do h(b) end
        end
        return T
    end
    return L
end

local function recorder(names)
    local r = { calls = {}, args = {} }
    function r.count(n) return r.calls[n] or 0 end
    for _, n in ipairs(names) do r[n] = function(...) r.calls[n] = (r.calls[n] or 0) + 1; r.args[n] = { ... } end end
    return r
end

local function side(mode, tr)
    local m = { mode = mode }
    m.puppets = recorder({ "setName", "setLevel", "push", "remove", "setDowned", "worldChanged" })
    m.enemies = recorder({ "setRole", "clear", "hostAdoptPool", "hostWorldChanged", "clientWorldChanged", "clientOnSpawn",
        "clientOnState", "clientOnAnim", "hostOnHit", "clientFlushHits" })
    m.enemies.stats = {}
    m.enemies.remote = {}
    m.enemies.hostTick = function(_, send, ctx)
        m.enemies.remote = ctx.remote
        send("ENEMY_STATE", false, 7, 1, 2, 3, 4, 5, 6)
    end
    m.enemies.hostSendAll = function(sendTo) sendTo("ENEMY_SPAWN", true, 7, "/Game/X.X_C", 1, 2, 3, 4) end
    m.enemies.clientMissing = function() local v = m.missing; m.missing = nil; return v end
    m.destruction = recorder({ "setRole", "clear", "tick", "onRemote", "worldChanged" })
    m.destruction.hostSendAll = function(sendTo) sendTo("BP_DST_X_C_UAID_1", 1, 2, 3) end
    m.mission = recorder({ "setRole", "clear", "tick", "onRemote", "worldChanged" })
    m.mission.hostSendAll = function(sendTo) sendTo("BP_Stronghold_X_C", 1, 2, 3, 7) end
    m.bossbar = recorder({ "setRole", "clear", "tick", "onRemote", "worldChanged" })
    m.bossbar.hostSendAll = function(sendTo) sendTo(1, 100, 100, 0, 0, "Boss", 0, 3) end
    m.regionsync = recorder({ "setRole", "clear", "tick", "onRemote", "worldChanged" })
    m.regionsync.HOST_AT = "@host"
    m.worldsync = recorder({ "setRole", "clear" })
    m.worldsync.stats = { loads = 0 }
    m.worldsync.isBusy = false
    m.worldsync.busy = function() return m.worldsync.isBusy end
    m.worldsync.sent = 0
    m.worldsync.hostSendTo = function(sendTo) m.worldsync.sent = m.worldsync.sent + 1; sendTo(m.worldsync.sent, 4, 0, "GVAS") end
    m.worldsync.got = 0
    m.worldsync.onChunk = function() m.worldsync.got = m.worldsync.got + 1; m.worldsync.isBusy = true end
    m.log = {}
    m.state = { x = 0, y = 0, z = 0, yaw = 0, pitch = 0, level = "Own", world = "Own#0", hp = 100, maxHp = 100 }
    m.info = { "100", "0.14.0" }
    m.s = sessionLib.new({ log = function(l) table.insert(m.log, l) end, transport = tr, puppets = m.puppets, mode = mode,
        enemies = m.enemies, destruction = m.destruction, mission = m.mission, bossbar = m.bossbar,
        regionsync = m.regionsync, worldsync = m.worldsync, name = mode, hostId = mode == "client" and 1 or nil,
        gameInfo = function() return m.info[1], m.info[2] end })
    function m.logged(text) for _, l in ipairs(m.log) do if l:find(text, 1, true) then return true end end return false end
    return m
end

local L = link()
local A, B = side("host", L.end_(1)), side("client", L.end_(2))
local now = 0
local function run(seconds, only)
    for _ = 1, math.floor(seconds / 0.05 + 0.5) do
        now = now + 0.05
        if only ~= B then A.s.update(now, 0.05, A.state) end
        if only ~= A then B.s.update(now, 0.05, B.state) end
    end
end
local function enter(m, level, gen)       -- a new world: what main.lua's localState reports then
    m.state.level, m.state.world = level, level .. "#" .. gen
end

A.state.level, A.state.world, A.state.x = "B04", "B04#1", 500
A.s.start(0); B.s.start(0)

-- join: connected, save sent once, no world state while B is still in its own world
run(2.5)
check("connected", B.s.state == "connected", B.s.state)
check("save sent once", A.worldsync.sent == 1, A.worldsync.sent)
check("no world state before the load", B.enemies.count("clientOnState") == 0 and B.destruction.count("onRemote") == 0)
check("host does not count B as present", #A.enemies.remote == 0)
check("same builds, no warning", A.logged("game build 100"))

-- B's own world must not touch the host's, even with the same level name
enter(B, "B04", 5); run(1.5)
check("not synced while loading", not B.s.synced)
B.s.broadcast("ABILITY", true, "ImpactGrenade", 1, 2, 3, 0, 0, 0, 0, 0, 0)

-- B arrives in the host's world
B.worldsync.isBusy, B.worldsync.stats.loads = false, 1
enter(B, "B04", 6); run(2)
check("synced after the load", B.s.synced)
check("enemies sent on arrival", B.enemies.count("clientOnSpawn") == 1, B.enemies.count("clientOnSpawn"))
check("breaks sent on arrival", B.destruction.count("onRemote") == 1)
check("missions sent on arrival", B.mission.count("onRemote") == 1)
check("boss bar sent on arrival", B.bossbar.count("onRemote") == 1)
check("host position sent on arrival", B.regionsync.count("onRemote") == 1 and B.regionsync.args.onRemote[1] == "@host")
check("states arrive now", B.enemies.count("clientOnState") > 10)
check("host counts B as present", #A.enemies.remote == 1)
check("modules cleared for the new world", B.destruction.count("worldChanged") == 2 and B.puppets.count("worldChanged") == 2)

-- an enemy B has no copy of: asks again, at most every 10 s
B.missing = 9; run(1); B.missing = 9; run(1)
check("one more state after a missing enemy", B.enemies.count("clientOnSpawn") == 2, B.enemies.count("clientOnSpawn"))
B.missing = nil

-- the host starts a new run in a level of the same name: B gets the new save, state after its load
enter(A, "B04", 2); run(1)
check("host cleared its records", A.enemies.count("hostWorldChanged") == 1 and A.destruction.count("worldChanged") == 1)
local states = B.enemies.count("clientOnState")
run(1.5)
check("no states into the old world", B.enemies.count("clientOnState") - states <= 1)
run(2)
check("save sent again", A.worldsync.sent == 2, A.worldsync.sent)
B.worldsync.isBusy, B.worldsync.stats.loads = false, 2
enter(B, "B04", 7); run(2)
check("state after the reload", B.enemies.count("clientOnSpawn") == 3, B.enemies.count("clientOnSpawn"))

-- B's game stalls (no positions): enemies stop aiming at it, then it is back
run(7, A)
check("stalled player not present", #A.enemies.remote == 0)
run(1)
check("present again", #A.enemies.remote == 1)

-- the line is cut for 60 s: B reconnects, keeps its world, gets a fresh state
L.cut = true; run(60)
check("client is reconnecting", B.s.state == "connecting", B.s.state)
L.cut = false
local sentBefore = B.worldsync.got
run(3)
check("reconnected", B.s.state == "connected", B.s.state)
check("host save not loaded again", B.worldsync.got == sentBefore)
check("mirrors rebuilt after the reconnect", B.enemies.count("clientOnSpawn") == 4, B.enemies.count("clientOnSpawn"))

-- B's game stands still for longer than the timeout: the host drops it; once it goes on it is told
-- and joins again at once instead of playing on alone for another 45 s
run(50, A)
check("host dropped the frozen client", next(A.s.peers) == nil)
check("the frozen client does not know", B.s.state == "connected")
run(3)
check("rejoined at once", B.s.state == "connected" and next(A.s.peers) ~= nil and B.logged("the host dropped us"))
check("mirrors rebuilt after the freeze", B.enemies.count("clientOnSpawn") == 5, B.enemies.count("clientOnSpawn"))

-- leaving
B.s.stop(); A.s.update(now, 0.05, A.state)
check("bye removes the player", next(A.s.peers) == nil)

-- another game version: said so on both sides
local L2 = link()
A, B = side("host", L2.end_(1)), side("client", L2.end_(2))
B.info[1] = "101"
A.s.start(now); B.s.start(now); run(2.5)
check("game versions exchanged", A.logged("game build 101") and B.logged("game build 100"))

print(string.format("session: %d/%d ok", checks - bad, checks))
if bad > 0 then for _, l in ipairs(B.log) do print("  B " .. l) end; for _, l in ipairs(A.log) do print("  A " .. l) end end
os.exit(bad == 0 and 0 or 1)
