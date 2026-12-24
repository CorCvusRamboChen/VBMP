-- CI: a full room (host and three clients) over the real link files (transport.lua, session.lua,
-- give.lua): who is told what, who can act for whom, items that must never exist twice.
-- Run with lua5.4 from the repo root.
package.path = "src/lua/VBMP/Scripts/?.lua;" .. package.path
FindFirstOf = function() return nil end
FindAllOf = function() return nil end
local objects = {}
StaticFindObject = function(p) return objects[p] end
LoadAsset = function() end
local sessionLib, transport, codec = require("session"), require("transport"), require("codec")

local bad, checks = 0, 0
local function check(name, ok, extra)
    checks = checks + 1
    if not ok then bad = bad + 1; print("FAIL " .. name .. (extra ~= nil and (": " .. tostring(extra)) or "")) end
end
local dir = os.tmpname()
os.remove(dir)
dir = dir .. "_"

-- a character with a backpack, as give.lua sees it
local function obj(t) return debug.setmetatable(io.tmpfile(), { __index = t, __newindex = function(_, k, v) t[k] = v end }) end
local ITEMS = "/Game/ProjectLima/Blueprints/Data/Mods/"
local function item(name)
    local path = ITEMS .. "Weapons/" .. name .. "." .. name
    local cls = obj({ IsValid = function() return true end, GetFName = function() return { ToString = function() return "PDA_MasterDetails_C" end } end })
    objects[path] = objects[path] or obj({ IsValid = function() return true end, ModName = { ToString = function() return name end },
        GetFullName = function() return "PDA_MasterDetails_C " .. path end, GetClass = function() return cls end })
    return path
end
local F, FILLED = "MasterDetails_20_02C613244058148ADEB15795ACD96292", "Filled?_33_5C891A614487B4DFADEDEC96D8EB932C"
local function character(names)
    local slots = {}
    local me = { VoidCoins = 500, IsValid = function() return true end }
    me.InventorySlots = { GetArrayNum = function() return #slots end,
        ForEach = function(_, fn) for i, s in ipairs(slots) do fn(i, { get = function() return s end }) end end }
    me.AddToInventory = function(_, d) if not me.full then slots[#slots + 1] = { [F] = d, [FILLED] = true } end end
    me.DestroyTile = function(_, _, i) slots[i + 1] = { [FILLED] = false } end
    me.AddCurrency = function(_, n) me.VoidCoins = me.VoidCoins + n end
    for _, n in ipairs(names) do me:AddToInventory(objects[item(n)]) end
    me.count = function(n)
        local c = 0
        for _, s in ipairs(slots) do if s[FILLED] and s[F] == objects[item(n)] then c = c + 1 end end
        return c
    end
    return obj(me), me
end

local function side(slot, name)
    local m = { log = {}, notes = {}, said = {}, revived = 0 }
    m.tr = transport.localfile(function() end, slot, dir)
    assert(m.tr.init())
    m.char, m.me = character({ "DA_A", "DA_B" })
    m.hud = { notify = function(t) table.insert(m.notes, t) end, say = function(id, n) table.insert(m.said, id .. ":" .. n) end }
    local nop = function() end
    m.pushed = {}
    m.give = require("give").new(function(l) table.insert(m.log, l) end, m.hud, { localPlayer = function() return m.char end })
    m.s = sessionLib.new({ log = function(l) table.insert(m.log, l) end, transport = m.tr, name = name, hud = m.hud, give = m.give,
        mode = slot == "A" and "host" or "client", hostId = m.tr.peerId,
        puppets = { setName = nop, setLevel = nop, push = function(id) m.pushed[id] = (m.pushed[id] or 0) + 1 end, remove = nop, setDowned = nop, worldChanged = nop },
        downed = { isDown = function() return false end, clear = nop, tick = function(_, ctx) m.mates = ctx.teammates; m.ctx = ctx end,
            onRevived = function(who) m.revived = m.revived + 1; m.revivedBy = who end, onReviving = nop } })
    m.state = { x = 0, y = 0, z = 0, yaw = 0, pitch = 0, level = "B04", world = "B04#1", hp = 100, maxHp = 100 }
    function m.names()
        local t = {}
        for id, p in pairs(m.s.peers) do t[#t + 1] = id .. "=" .. tostring(p.name) end
        table.sort(t)
        return table.concat(t, " ")
    end
    function m.noted(text) for _, n in ipairs(m.notes) do if n:find(text, 1, true) then return true end end return false end
    return m
end

local now, all = 0, {}
local function run(seconds)
    for _ = 1, math.floor(seconds / 0.05 + 0.5) do
        now = now + 0.05
        for _, m in ipairs(all) do if not m.stopped then m.s.update(now, 0.05, m.state) end end
    end
end
local A, B, C, D = side("A", "Ann"), side("B", "Bob"), side("C", "Cat"), side("D", "Dan")
all = { A, B }
A.s.start(0); B.s.start(0)
run(3)
check("two players", A.names() == "2=Bob" and B.names() == "1=Ann", A.names() .. " | " .. B.names())
C.tr.selfId = 2                                      -- on its own PC every client starts as the second player
all[3], all[4] = C, D
C.s.start(now); D.s.start(now)
run(3)
check("the host knows all", A.names() == "2=Bob 3=Cat 4=Dan", A.names())
check("each client knows the others", B.names() == "1=Ann 3=Cat 4=Dan" and C.names() == "1=Ann 2=Bob 4=Dan" and D.names() == "1=Ann 2=Bob 3=Cat",
    B.names() .. " | " .. C.names() .. " | " .. D.names())
check("a client learns its number", C.tr.selfId == 3, C.tr.selfId)
local before = { D.pushed[1], D.pushed[2], D.pushed[3] }
run(1)
check("positions of everyone, once each", math.abs((D.pushed[2] - before[2]) - (D.pushed[1] - before[1])) <= 2
    and math.abs((D.pushed[3] - before[3]) - (D.pushed[1] - before[1])) <= 2, D.pushed[1] .. "/" .. D.pushed[2] .. "/" .. D.pushed[3])
check("teammates for the revive", B.mates[3] and B.mates[3].name == "Cat" and B.mates[4] ~= nil)
check("four in the room", #A.s.team().members == 4 and #C.s.team().members == 4)

-- one client acts on another through the host
B.ctx.sendRevive(4); run(0.3)
check("a client revives a client", D.revived == 1 and D.revivedBy == "Bob" and C.revived == 0 and A.revived == 0)
B.s.broadcast("SAY", true, 3); run(0.3)
check("a phrase reaches everyone once", A.said[1] == "2:3" and C.said[1] == "2:3" and D.said[1] == "2:3" and #D.said == 1 and #B.said == 0)

-- items: taken out here, arrive there, exist once
for _, m in ipairs(all) do m.s.synced = true end
check("what can be given", #B.give.items() == 2 and B.give.items()[1].name == "DA_A")
check("given", B.give.give(4, "Dan", item("DA_A")) == true)
check("out of the backpack at once", B.me.count("DA_A") == 0)
run(0.5)
check("arrives at that player only", D.me.count("DA_A") == 2 and C.me.count("DA_A") == 1 and A.me.count("DA_A") == 1)
check("both are told", D.noted("Bob 给了你") and B.noted("Dan 收下了"))
check("nothing given twice", (select(1, B.give.give(4, "Dan", item("DA_A")))) == false)
check("credits", C.give.giveCredits(1, "Ann", 200) == true)
run(0.5)
check("credits arrive", A.me.VoidCoins == 700 and C.me.VoidCoins == 300)
check("not more than one has", C.give.giveCredits(1, "Ann", 301) == false)

-- the other side cannot take it: it comes back
D.me.full = true
B.give.give(4, "Dan", item("DA_B")); run(0.5)
check("a refused item comes back", B.me.count("DA_B") == 1 and D.me.count("DA_B") == 1 and B.noted("放回你的背包"))
D.me.full = false
A.give.onGive(2, "Bob", 99, 0, 1, "/Game/Other/X.X"); run(0.2)
check("only the game's items", A.give.stats.got == 1, A.give.stats.got)

-- a player who is still loading keeps it waiting; if they leave, it comes back
D.char = nil                                         -- between two levels there is no character
B.give.give(4, "Dan", item("DA_B")); run(1)
check("waits for a loading player", D.me.count("DA_B") == 1 and B.me.count("DA_B") == 0)
D.s.stop(); D.stopped = true
run(1)
check("the others see it go", A.names() == "2=Bob 3=Cat" and B.names() == "1=Ann 3=Cat" and C.names() == "1=Ann 2=Bob", B.names())
check("the item is back", B.me.count("DA_B") == 1)
check("no English in the message", B.noted("Dan 离开了") and not B.noted("left"))

-- somebody else gets that place
D = side("D", "Eve")
all[4] = D
D.s.start(now); run(3)
check("the place is used again", A.names() == "2=Bob 3=Cat 4=Eve" and B.names() == "1=Ann 3=Cat 4=Eve", B.names())
C.stopped = true                                     -- Cat's game is gone without a word
D.stopped = true; D = side("D", "Fay"); all[4] = D   -- and so is Eve's; Fay takes her place at once
D.s.start(now); run(3)
check("another player in a place not given up", A.names():find("4=Fay", 1, true) ~= nil and B.names():find("4=Fay", 1, true) ~= nil, B.names())
run(50)
check("a lost player is dropped everywhere", A.names() == "2=Bob 4=Fay" and B.names() == "1=Ann 4=Fay", B.names())

-- the host ends it: held items come back
D.char = nil
B.give.give(4, "Fay", item("DA_B")); run(0.5)
A.s.stop(); A.stopped = true
run(0.5)
check("the clients notice", B.s.hostGone ~= nil)
B.s.stop()
check("the item is back at the end", B.me.count("DA_B") == 1, B.me.count("DA_B"))

for _, l in ipairs({ "B", "C", "D" }) do os.remove(dir .. "VBMP_link_A2" .. l .. ".bin"); os.remove(dir .. "VBMP_link_" .. l .. "2A.bin") end
print(string.format("players: %d/%d ok", checks - bad, checks))
if bad > 0 then for _, m in ipairs({ { "A", A }, { "B", B } }) do for _, l in ipairs(m[2].log) do print("  " .. m[1] .. " " .. l) end end end
os.exit(bad == 0 and 0 or 1)
