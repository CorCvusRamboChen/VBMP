-- Items and credits from one player to another (0.16.0): GIVE 45, GIVE_REPLY 46.
--
-- Checked in the game on 2026-12-24 (build 26948067), CH_LimaCharacter_C:
--   * the backpack is InventorySlots, an array of STR_StackInformation; mods, body mods, sword mods
--     and projectiles all sit in it, one per slot;
--   * DestroyTile(0, index from 0) empties a slot, AddToInventory(data asset, 0) adds one at the end
--     (no limit was met: the screen scrolls); AddCurrency(+-n, 0) changes the credits, the save's
--     copy and the number on the screen;
--   * while the backpack screen is open it holds its own copy and writes that back when it closes:
--     what was added meanwhile is gone. So nothing is added or taken while it is open.
--
-- Who owns what: each player owns their own backpack (coop-rules.md). The giver takes the item out
-- first and keeps it here until the other one answers; a "no", or a player who leaves before
-- answering, puts it back. So nothing is ever there twice.

local M = {}

local F_DETAILS = "MasterDetails_20_02C613244058148ADEB15795ACD96292"
local F_FILLED = "Filled?_33_5C891A614487B4DFADEDEC96D8EB932C"
local INVENTORY_CLASS = "WBP_PlayerInventoryMain_C"
local ITEM, CREDITS = 0, 1
local MAX_CREDITS = 100000
local ITEMS_AT = "/Game/ProjectLima/Blueprints/Data/Mods/"      -- where every item's data asset is

local function valid(o) return type(o) == "userdata" and o:IsValid() end

-- opts.localPlayer()
function M.new(log, hud, opts)
    local G = { stats = { given = 0, got = 0, returned = 0 } }
    local nextId = 0
    local out, held, inbox = {}, {}, {}      -- to send; id -> what we gave and wait for; to take in

    local function notify(text) pcall(hud.notify, text, nil, 6) end

    local function backpackOpen()
        for _, w in ipairs(FindAllOf(INVENTORY_CLASS) or {}) do
            if valid(w) and w:IsActivated() then return true end
        end
        return false
    end

    local function eachItem(me, fn)
        me.InventorySlots:ForEach(function(i, e)
            local s = e:get()
            local d = s[F_DETAILS]
            if valid(d) and s[F_FILLED] then fn(i, d, d:GetFullName():match("^%S+%s+(.+)$")) end
        end)
    end

    -- What can be given: { { path, name, count } }, in the order of the backpack.
    function G.items()
        local me = opts.localPlayer()
        local list, byPath = {}, {}
        if not valid(me) then return list end
        eachItem(me, function(_, d, path)
            local it = byPath[path]
            if not it then
                it = { path = path, name = d.ModName:ToString(), count = 0 }
                byPath[path] = it
                list[#list + 1] = it
            end
            it.count = it.count + 1
        end)
        return list
    end

    function G.credits()
        local me = opts.localPlayer()
        local n = valid(me) and me.VoidCoins or 0
        return type(n) == "number" and n or 0
    end

    local function add(kind, amount, path)
        local me = opts.localPlayer()
        if not valid(me) then return false, "no character" end
        if kind == CREDITS then
            if amount < 1 or amount > MAX_CREDITS then return false, "bad amount" end
            me:AddCurrency(amount, 0)
            return true, " " .. amount .. " 信用币"
        end
        -- only the game's own item data, whatever the other side sends
        if type(path) ~= "string" or path:sub(1, #ITEMS_AT) ~= ITEMS_AT or path:find("[%s:]") then return false, "not an item: " .. tostring(path) end
        local d = StaticFindObject(path)
        if not valid(d) then pcall(LoadAsset, path); d = StaticFindObject(path) end
        if not valid(d) or not d:GetClass():GetFName():ToString():find("MasterDetails") then return false, "no such item: " .. path end
        local before = me.InventorySlots:GetArrayNum()
        me:AddToInventory(d, 0)
        if me.InventorySlots:GetArrayNum() <= before then return false, "the backpack did not take it" end
        return true, "「" .. d.ModName:ToString() .. "」"
    end

    local function hold(to, toName, kind, amount, path, label)
        nextId = nextId + 1
        held[nextId] = { to = to, name = toName, kind = kind, amount = amount, path = path, label = label }
        out[#out + 1] = { to, "GIVE", nextId, kind, amount, path or "" }
        G.stats.given = G.stats.given + 1
        log(string.format("give: %s to %s", path or (amount .. " credits"), tostring(toName)))
    end

    -- Both return true, or false and what to tell the player. Not before both play in the same world:
    -- a client's own backpack is replaced by the host's then, and what it gave away would be there twice.
    function G.give(to, toName, path)
        local me = opts.localPlayer()
        if not G.ready or not valid(me) then return false, "现在不能给东西" end
        if backpackOpen() then return false, "先关上背包" end
        local slot, label = nil, nil
        eachItem(me, function(i, d, p)
            if not slot and p == path then slot, label = i, "「" .. d.ModName:ToString() .. "」" end
        end)
        if not slot then return false, "背包里没有这个了" end
        me:DestroyTile(0, slot - 1)
        local still = false
        eachItem(me, function(i) if i == slot then still = true end end)
        if still then return false, "这个拿不出来" end
        hold(to, toName, ITEM, 1, path, label)
        return true
    end

    function G.giveCredits(to, toName, amount)
        local me = opts.localPlayer()
        if not G.ready or not valid(me) then return false, "现在不能给东西" end
        if amount < 1 or G.credits() < amount then return false, "信用币不够" end
        me:AddCurrency(-amount, 0)
        hold(to, toName, CREDITS, amount, nil, " " .. amount .. " 信用币")
        return true
    end

    function G.onGive(from, name, id, kind, amount, path)
        if #inbox < 64 then inbox[#inbox + 1] = { from = from, name = name, id = id, kind = kind, amount = amount, path = path } end
    end

    local function takeBack(id, why)
        local h = held[id]
        held[id] = nil
        inbox[#inbox + 1] = { own = true, kind = h.kind, amount = h.amount, path = h.path, name = h.name }
        log("give: " .. h.label .. " comes back (" .. why .. ")")
    end

    function G.onReply(from, name, id, ok)
        local h = held[id]
        if not h or h.to ~= from then return end
        if ok == 1 then
            held[id] = nil
            notify(tostring(name) .. " 收下了" .. h.label)
        else
            takeBack(id, "refused")
        end
    end

    -- ready: our world is the one we play in. send(to, kind, ...)
    function G.tick(_, ready, send)
        G.ready = ready
        for _, m in ipairs(out) do send(table.unpack(m)) end
        out = {}
        if #inbox == 0 or not ready or not valid(opts.localPlayer()) then return end
        if backpackOpen() then
            if not G.told then G.told = true; notify("队友给了你东西，关上背包就会收到") end
            return
        end
        G.told = nil
        local list = inbox
        inbox = {}
        for _, it in ipairs(list) do
            local ok, done, what = pcall(add, it.kind, it.amount, it.path)
            if not ok then done, what = false, done end
            if not done then log("give: could not take it: " .. tostring(what)) end
            if it.own then
                if done then
                    G.stats.returned = G.stats.returned + 1
                    notify(tostring(it.name) .. " 没有收到" .. what .. "，已放回你的背包")
                end
            else
                if done then
                    G.stats.got = G.stats.got + 1
                    log("give: got " .. (it.kind == ITEM and it.path or (it.amount .. " credits")) .. " from " .. tostring(it.name))
                    notify(tostring(it.name) .. " 给了你" .. what)
                end
                send(it.from, "GIVE_REPLY", it.id, done and 1 or 0)
            end
        end
    end

    function G.peerGone(id)
        for i = #inbox, 1, -1 do if inbox[i].from == id then table.remove(inbox, i) end end
        for hid, h in pairs(held) do if h.to == id then takeBack(hid, "they left") end end
    end

    -- Session over: S.stop drops every peer first, so what we still held is in the inbox.
    function G.clear()
        for hid in pairs(held) do takeBack(hid, "session over") end
        for _, it in ipairs(inbox) do if it.own then pcall(add, it.kind, it.amount, it.path) end end
        out, held, inbox = {}, {}, {}
        G.told, G.ready = nil, false
    end

    return G
end

return M
