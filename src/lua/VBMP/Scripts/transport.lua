-- VBMP transports. Both expose: init() -> ok, err; selfId; send(toId, bytes, reliable);
-- poll(handler) where handler(bytes) gets each received packet.
--
-- steam: NOT USABLE FROM LUA (self-test 2026-11-05, build 26439385): FSteamID is an 8-byte
--   struct with no reflected fields, so UE4SS turns it into an empty Lua table and passes it
--   back as zeros: GetSteamID -> BreakSteamID gave "0", MakeSteamID(s) -> BreakSteamID gave
--   "0", a friend's id gave an empty name, SendP2PPacket returned false. Kept for reference;
--   the two-PC game uses localfile + TCP bridge instead.
-- steam: SteamCore plugin (shipped with the game), old ISteamNetworking P2P via Blueprint
--   UFunctions (build 23764881, SteamCore.hpp):
--   UNetworking  SendP2PPacket(FSteamID, TArray<uint8>, ESteamP2PSend, int32 Channel),
--                IsP2PPacketAvailable(out int32 MessageSize, int32 Channel) -> bool,
--                ReadP2PPacket(out TArray<uint8>, out FSteamID, int32 MessageSize, int32 Channel) -> bool,
--                AcceptP2PSessionWithUser(FSteamID), AllowP2PPacketRelay(bool)
--   UUser        GetSteamID() -> FSteamID
--   USteamUtilities MakeSteamID(FString) -> FSteamID, BreakSteamID(FSteamID) -> FString
--   UE4SS out params: pass a table; scalars come back as t[ParamName], arrays fill the table.
-- loopback: packets come straight back to this process after a fixed delay, from a fake peer.
--   Exercises codec + session + puppets on one machine (the old "ghost" test).

local M = {}

local CHANNEL = 0
local SEND_UNRELIABLE_NODELAY = 1   -- ESteamP2PSend
local SEND_RELIABLE = 2

local function valid(o) return o ~= nil and o:IsValid() end

local function toLuaString(v)
    if type(v) == "string" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    if ok then return s end
    return tostring(v)
end

local function bytesToTable(s)
    local t = {}
    for i = 1, #s do t[i] = s:byte(i) end
    return t
end

local function tableToBytes(t)
    local ok, len = pcall(function() return t:GetArrayNum() end)   -- TArray userdata
    if ok then
        local parts = {}
        for i = 1, len do parts[i] = string.char(t[i]) end
        return table.concat(parts)
    end
    local parts = {}
    for i = 1, #t do parts[i] = string.char(t[i]) end
    return table.concat(parts)
end

---------------------------------------------------------------------------------------------

function M.steam(log)
    local T = { kind = "steam" }
    local net, user, utils
    local ids = {}                         -- int64 -> FSteamID userdata
    local stats = { sent = 0, recv = 0, sendFail = 0 }
    T.stats = stats

    function T.init()
        net = FindFirstOf("Networking")
        user = FindFirstOf("User")
        utils = StaticFindObject("/Script/SteamCore.Default__SteamUtilities")
        if not valid(net) then return false, "SteamCore Networking subsystem not found" end
        if not valid(user) then return false, "SteamCore User subsystem not found" end
        if not valid(utils) then return false, "SteamUtilities not found" end
        local me = user:GetSteamID()
        local s = toLuaString(utils:BreakSteamID(me))
        T.selfId = math.tointeger(tonumber(s))
        if not T.selfId or T.selfId == 0 then return false, "bad own SteamID '" .. tostring(s) .. "'" end
        ids[T.selfId] = me
        pcall(function() net:AllowP2PPacketRelay(true) end)
        return true
    end

    function T.steamId(id)
        local sid = ids[id]
        if sid == nil then
            sid = utils:MakeSteamID(tostring(id))
            ids[id] = sid
        end
        return sid
    end

    function T.accept(id)
        local ok, res = pcall(function() return net:AcceptP2PSessionWithUser(T.steamId(id)) end)
        return ok and res
    end

    function T.send(to, bytes, reliable)
        local ok, res = pcall(function()
            return net:SendP2PPacket(T.steamId(to), bytesToTable(bytes),
                reliable and SEND_RELIABLE or SEND_UNRELIABLE_NODELAY, CHANNEL)
        end)
        if ok and res ~= false then
            stats.sent = stats.sent + 1
        else
            stats.sendFail = stats.sendFail + 1
            if stats.sendFail <= 5 then log("send to " .. tostring(to) .. " failed: " .. tostring(res)) end
        end
    end

    function T.poll(handler)
        for _ = 1, 128 do
            local avail = {}
            local ok, has = pcall(function() return net:IsP2PPacketAvailable(avail, CHANNEL) end)
            if not ok or not has then return end
            local size = avail.MessageSize
            if not size or size <= 0 then return end
            local data, remote = {}, {}
            local okRead, got = pcall(function() return net:ReadP2PPacket(data, remote, size, CHANNEL) end)
            if not okRead or not got then return end
            stats.recv = stats.recv + 1
            handler(tableToBytes(data))
        end
    end

    return T
end

---------------------------------------------------------------------------------------------

function M.loopback(log, delaySeconds)
    local T = { kind = "loopback", selfId = 1, fakePeer = 2 }
    local queue = {}
    local now = 0
    local stats = { sent = 0, recv = 0, sendFail = 0 }
    T.stats = stats

    function T.init() return true end
    function T.accept() return true end
    function T.advance(dt) now = now + dt end

    -- Anything we send comes back as if the fake peer had sent it.
    function T.send(_, bytes)
        stats.sent = stats.sent + 1
        table.insert(queue, { at = now + delaySeconds, bytes = bytes })
    end

    function T.poll(handler)
        while #queue > 0 and queue[1].at <= now do
            local p = table.remove(queue, 1)
            stats.recv = stats.recv + 1
            handler(p.bytes)
        end
    end

    return T
end

---------------------------------------------------------------------------------------------
-- localfile: files between game processes on one PC. Each direction is an append-only file of
-- length-prefixed frames ("<s2"); the reader remembers its offset and only consumes complete
-- frames. The host is slot A (id 1); its clients are B, C, D (ids 2, 3, 4), each with its own pair
-- of files, so the host can talk to one of them alone (0.16.0; before, everything went to everyone).
-- The same files carry the game over the network: the helper process (steam/vbmp-steam.ps1, or
-- tools/dist/vbmp-bridge.ps1 for one friend over TCP) moves the frames between them and the other
-- PCs. A client's own PC always uses the B files; which player it is, WELCOME tells it (selfId).
-- dir: folder of the link files (default Saved\).

local LETTERS = { "A", "B", "C", "D" }
M.MAX_PLAYERS = #LETTERS

function M.localfile(log, slot, dir)
    local saved = dir or ((os.getenv("LOCALAPPDATA") or ".") .. "\\VOIDBREAKER\\Saved\\")
    local selfId = 1
    for i, l in ipairs(LETTERS) do if l == slot then selfId = i end end
    local host = selfId == 1
    local T = { kind = "localfile", selfId = selfId, peerId = not host and 1 or nil }
    local stats = { sent = 0, recv = 0, sendFail = 0, handlerErrors = 0 }
    T.stats = stats
    -- Frames wait in a link's `pending` and go out in one write per net step (T.flush): with 20
    -- enemies at 20 Hz, opening and closing the file per message was hundreds of file opens a
    -- second on the game thread.
    local links, byId = {}, {}
    for i, l in ipairs(LETTERS) do
        if host and i > 1 or not host and i == 1 then
            local k = { id = i, offset = 0, pending = {},
                out = saved .. "VBMP_link_" .. slot .. "2" .. l .. ".bin", inp = saved .. "VBMP_link_" .. l .. "2" .. slot .. ".bin" }
            links[#links + 1], byId[i] = k, k
        end
    end

    function T.init()
        for _, k in ipairs(links) do
            k.pending = {}
            -- Start our direction fresh; the reader resets its offset when the file shrinks.
            local f = io.open(k.out, "wb")
            if not f then return false, "cannot write " .. k.out end
            f:close()
            local i = io.open(k.inp, "rb")
            if i then k.offset = i:seek("end"); i:close() end   -- ignore frames from an older run
        end
        return true
    end

    function T.accept() return true end

    local function flush(k)
        local n = #k.pending
        if n == 0 then return end
        local f = io.open(k.out, "ab")
        if not f then
            stats.sendFail = stats.sendFail + 1
            if n > 20000 then k.pending = {} end
            return
        end
        f:write(table.concat(k.pending))
        f:close()
        k.pending = {}
        stats.sent = stats.sent + n
    end

    -- A client has one link, whoever the message is for: the host passes it on.
    function T.send(to, bytes)
        local k = host and byId[to] or not host and links[1]
        if not k then return end
        k.pending[#k.pending + 1] = string.pack("<s2", bytes)
        if #k.pending >= 256 then flush(k) end
    end

    -- Everything queued since the last call, in order. A file that cannot be opened keeps the
    -- queue for the next step (dropping it would lose reliable messages), up to a limit.
    function T.flush() for _, k in ipairs(links) do flush(k) end end

    local function read(k, handler)
        local f = io.open(k.inp, "rb")
        if not f then return end
        local size = f:seek("end")
        if size < k.offset then k.offset = 0 end          -- the other side restarted its file
        if size == k.offset then f:close(); return end
        f:seek("set", k.offset)
        local data = f:read(size - k.offset)
        f:close()
        local pos = 1
        while pos + 1 <= #data do
            local n = string.unpack("<I2", data, pos)
            if pos + 1 + n > #data then break end            -- frame still being written
            local bytes = data:sub(pos + 2, pos + 1 + n)
            pos = pos + 2 + n
            stats.recv = stats.recv + 1
            -- Whose link it came in on is who sent it: a client says "2" until it is told its id,
            -- and none can speak for another. (Header: "VB", version, kind, sender; codec.lua.)
            if host and #bytes >= 12 then bytes = bytes:sub(1, 4) .. string.pack("<i8", k.id) .. bytes:sub(13) end
            -- One message that throws must not stop the ones behind it: it used to abort before
            -- the offset moved, so the same batch came back every step and nothing was sent.
            local ok, err = pcall(handler, bytes)
            if not ok then
                stats.handlerErrors = stats.handlerErrors + 1
                if stats.handlerErrors <= 20 or stats.handlerErrors % 500 == 0 then
                    log(string.format("message kind %s failed (%d so far): %s", tostring(bytes:byte(4)), stats.handlerErrors, tostring(err)))
                end
            end
        end
        k.offset = k.offset + pos - 1
    end

    function T.poll(handler) for _, k in ipairs(links) do read(k, handler) end end

    return T
end

return M
