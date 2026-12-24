-- VBMP session: host / client / loopback roles on top of a transport.
-- Star topology: clients talk only to the host; the host relays player STATE/LEVEL between
-- clients with the original sender id kept in the header.
-- Authority (docs/architecture.md): each player owns their own position; everything else
-- (world, enemies, destruction) will be host-owned in later phases.
--
-- Discovery and session accept use Steam rich presence through SteamCore UFriends
-- (build 23764881): host sets vbmp=host, client sets vbmp=client. The client picks a friend
-- whose vbmp is "host"; the host accepts P2P sessions from friends whose vbmp is "client"
-- (old ISteamNetworking holds packets from a new peer until AcceptP2PSessionWithUser).
--   UFriends GetFriendCount(TArray<ESteamFriendFlags>), GetFriendByIndex(int32, flags) -> FSteamID,
--            GetFriendRichPresence(FSteamID, FString) -> FString, GetFriendPersonaName(FSteamID),
--            SetRichPresence(FString, FString), ClearRichPresence(), GetPersonaName()
--   ESteamFriendFlags::Immediate = 3 (SteamCore enum index)

local codec = require("codec")
local T = codec.T

local M = {}

M.MOD_BUILD = 13                 -- bump when the protocol or sync behaviour changes (2: 0.3.0, messages 12-26; 3: 0.6.0, STORY 27; 4: 0.7.0, REGION 28, TRAV 29; 5: 0.8.0, MISSION 30; 6: 0.9.0, PLAYER_GEAR 31, PLAYER_FIRE 32; 7: 0.10.0, LOG_REQ 33, LOG_CHUNK 34, backpack copied on join; 8: 0.11.0, BOSS_BAR 35; 9: 0.12.0, MISSION codes 3-5 for extractions; 10: 0.13.0, ABILITY 36; 11: 0.14.0, RESYNC 37, ENEMY_ANIM 38, GAME_INFO 39, MISSION code 7; 12: 0.15.0, REVIVING 41, MARK 42; 13: 0.16.0, WELCOME with the player's id, ROSTER 43, SAY 44, GIVE 45, GIVE_REPLY 46, ENEMY_STATUS 47, HIT_RESULT 48, PLAYER_MODS 49)
local SEND_RATE = 1 / 30
local HELLO_EVERY = 1.0
local HELLO_GIVE_UP = 30.0
local LOG_EVERY = 180             -- seconds between log requests while connected (peerlogs.lua)
local PING_EVERY = 2.0
local LEVEL_EVERY = 5.0
local ACCEPT_SCAN_EVERY = 2.0
local AWAY_LIMIT = 10.0     -- a client this long in another level than the host is brought back
local PULL_QUIET = 90.0     -- ...but not within this long of a world send to it (loads take a while)
local REJOIN_EVERY = 2.0
local TIMEOUT = 45.0       -- level loads stall the game thread (and our loops) for many seconds
local RECONNECT_WINDOW = 90.0   -- client: after the host timed out, keep asking this long before giving up
local FRIEND_IMMEDIATE = 3
local STATE_FRESH = 5.0         -- s without a STATE: the player is loading / in a menu, not standing there
local SYNC_SETTLE = 1.0         -- s our world must be unchanged before we ask for its state
local SYNC_AGAIN = 10.0         -- s between two RESYNCs for enemies we have no copy of ...
local SYNC_AGAIN_MAX = 5        -- ... and how many per world

-- World state (2026-12-24). Everything below happens in ONE world: a client that is still in its
-- own world, or loading, neither sends nor takes it. When its copy of the host's world is ready it
-- sends RESYNC and gets that world's state in one go (living enemies, breaks, completed missions,
-- the boss bar, where the host is). Before that, what the host sent during the load was applied to
-- the world the client was about to leave, and lost.
local WORLD_KINDS = {}
for _, k in ipairs({ "ENEMY_SPAWN", "ENEMY_STATE", "ENEMY_DESPAWN", "ENEMY_DEATH", "ENEMY_SHOT", "ENEMY_ANIM", "ENEMY_HIT",
    "ENEMY_STATUS", "HIT_RESULT",
    "DST_BREAK", "DST_HIT", "RADIAL", "PLAYER_HIT", "INTERACT", "STORY", "REGION", "MISSION", "BOSS_BAR", "ABILITY",
    "PLAYER_FIRE" }) do WORLD_KINDS[T[k]] = true end

-- Why somebody left, for the player.
local WHY = { ["said bye"] = "", ["left"] = "", ["timed out"] = "（掉线）" }

local function valid(o) return o ~= nil and o:IsValid() end
local function str(v)
    if type(v) == "string" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    return ok and s or tostring(v)
end

function M.new(opts)
    local log, tr, puppets = opts.log, opts.transport, opts.puppets
    local S = {
        mode = opts.mode,               -- "host" | "client" | "loopback"
        state = "starting",
        hostId = opts.hostId,
        peers = {},                     -- id -> { name, lastSeen, level, rtt }
        dropped = {},                   -- host: id -> time of the last REJOIN to a client that timed out
        selfName = opts.name or "Player",
        error = nil,
        synced = false,                 -- client: our world is the host's and has its state (RESYNC sent)
    }
    local worldKey, worldKeyAt = nil, 0
    local againAt, againN = 0, 0
    local connectedAt = 0
    local myPos = nil
    local timers = { send = 0, hello = 0, ping = 0, level = 0, scan = 0, hp = 0, hpForce = 0, cursor = 0, status = 0 }
    local started = nil
    local lastLevelSent = nil
    local lastHp = nil
    local lastCursor = nil            -- { x, y, flags, kind, index } last CURSOR sent
    local lastDragItem = ""
    local dragItems = {}              -- id -> item name from DRAG_ITEM

    -- Enemy sync (enemies.lua) is optional too; loopback does not use it.
    local enemies = opts.enemies
    -- Destruction sync (destruction.lua), optional as well.
    local destruction = opts.destruction
    -- World sync (worldsync.lua): the joining client loads the host's save.
    local worldsync = opts.worldsync
    local worldResendAt = nil
    -- Point/radial damage forwarding (damagesync.lua).
    local damagesync = opts.damagesync
    -- Downed + revive (downed.lua).
    local downed = opts.downed
    -- Time stop for everyone (timestop.lua).
    local timestop = opts.timestop
    -- Chests, switches, levers, obelisks (interact.lua).
    local interact = opts.interact
    -- Cutscenes and dialogue for everyone (storysync.lua).
    local storysync = opts.storysync
    -- New map regions pull the team together (regionsync.lua).
    local regionsync = opts.regionsync
    -- Same connecting terrain for everyone (traversal.lua).
    local traversal = opts.traversal
    -- Strongholds / arenas: start on the host, complete everywhere (mission.lua).
    local mission = opts.mission
    -- Teammates' arms, gun and bullets (avatars.lua).
    local avatars = opts.avatars
    local abilities = opts.abilities
    local bossbar = opts.bossbar
    local peerlogs = opts.peerlogs
    local give = opts.give                  -- items and credits between players (give.lua)
    local rosterDirty = false
    local loadsBase = worldsync and worldsync.stats.loads or 0
    local lastDownFlag = 0
    local lastMaxHp = nil

    -- HUD (hud.lua) is optional; every call is guarded so a UI error never breaks networking.
    local hud = opts.hud
    local function H(fn, ...)
        if hud and hud[fn] then
            local ok, err = pcall(hud[fn], ...)
            if not ok then log("hud." .. fn .. " failed: " .. tostring(err)) end
        end
    end

    local function friends() return FindFirstOf("Friends") end
    local function utils() return StaticFindObject("/Script/SteamCore.Default__SteamUtilities") end

    -- Only the in-Lua Steam transport (unusable, see transport.lua) uses SteamCore presence; the
    -- Steam helper process (steam/vbmp-steam.ps1) sets its own and must not be overwritten.
    local function setPresence(value)
        if tr.kind ~= "steam" then return end
        local f = friends()
        if valid(f) then pcall(function() f:SetRichPresence("vbmp", value) end) end
    end

    -- { {id, name, presence} } for friends whose vbmp presence matches want (nil = any vbmp)
    local function scanFriends(want)
        local out = {}
        local f, u = friends(), utils()
        if not valid(f) or not valid(u) then return out end
        local okCount, n = pcall(function() return f:GetFriendCount({ FRIEND_IMMEDIATE }) end)
        if not okCount or type(n) ~= "number" then return out end
        for i = 0, n - 1 do
            pcall(function()
                local fid = f:GetFriendByIndex(i, { FRIEND_IMMEDIATE })
                local rp = str(f:GetFriendRichPresence(fid, "vbmp"))
                if rp ~= "" and (want == nil or rp == want) then
                    table.insert(out, {
                        id = math.tointeger(tonumber(str(u:BreakSteamID(fid)))),
                        name = str(f:GetFriendPersonaName(fid)),
                        presence = rp,
                    })
                end
            end)
        end
        return out
    end

    local function send(to, kind, reliable, ...)
        tr.send(to, codec.encode(kind, tr.selfId, ...), reliable)
    end

    local function sendRaw(to, bytes, reliable) tr.send(to, bytes, reliable) end

    local function addPeer(id, name)
        local p = S.peers[id]
        if not p then
            S.dropped[id] = nil
            p = { name = name, lastSeen = S.now }
            S.peers[id] = p
            rosterDirty = true
            log(string.format("peer joined: %s (%s)", tostring(name), tostring(id)))
            H("notify", tostring(name or "玩家") .. " 加入了")
        end
        p.name = name or p.name
        p.lastSeen = S.now
        puppets.setName(id, p.name or "?")
        H("setTeammate", id, { name = p.name or ("Player" .. tostring(id):sub(-4)), connected = true })
        return p
    end

    local function dropPeer(id, why)
        local levelAtDrop = S.peers[id] and S.peers[id].level or nil
        if S.peers[id] then
            log(string.format("peer left: %s (%s) - %s", tostring(S.peers[id].name), tostring(id), why))
            if WHY[why] then H("notify", tostring(S.peers[id].name) .. " 离开了" .. WHY[why]) end
            rosterDirty = true
            if give then pcall(give.peerGone, id) end
        end
        S.peers[id] = nil
        if S.mode == "host" and why == "timed out" then S.dropped[id] = 0 end
        dragItems[id] = nil
        puppets.remove(id)
        if avatars then pcall(avatars.remove, id) end
        H("removeTeammate", id)
        -- The host is gone (said bye / timed out): main.lua ends the client session, so the save
        -- guard switches back at the main menu and carries the out-of-run gains home.
        -- 0.13.0: a host that timed out (not one that said bye) gets RECONNECT_WINDOW s of HELLOs first,
        -- like mature co-op mods do: a network hiccup no longer throws the player back to the menu.
        if S.mode == "client" and id == S.hostId and why == "timed out" and not S.reconnectUntil then
            S.reconnectUntil = S.now + RECONNECT_WINDOW
            S.hostLevelAtDrop = levelAtDrop
            S.state = "connecting"
            timers.hello = HELLO_EVERY
            log("host timed out - reconnecting for " .. RECONNECT_WINDOW .. " s")
            H("notify", "和房主的连接断了，正在重连（最多 " .. math.floor(RECONNECT_WINDOW) .. " 秒）…", nil, 8)
        elseif S.mode == "client" and id == S.hostId and why ~= "session stopped" then
            S.hostGone = why
        end
    end

    local function fail(reason)
        S.state = "failed"
        S.error = reason
        H("notify", reason, nil, 8)
    end

    local function relay(sender, bytes, reliable)
        if S.mode ~= "host" then return end
        for id in pairs(S.peers) do if id ~= sender then sendRaw(id, bytes, reliable) end end
    end

    -- A player whose STATE stopped is loading or in a menu: no enemy may aim at where they were.
    local function present(p)
        return p.pos ~= nil and p.stateAt ~= nil and S.now - p.stateAt < STATE_FRESH
            and (not lastLevelSent or p.level == lastLevelSent)
    end

    -- Our world was replaced (level change, reload, new run): drop everything that belonged to it.
    local function onWorldChanged(key)
        local first = worldKey == nil
        worldKey, worldKeyAt = key, S.now
        if first then return end
        log("new world: " .. tostring(key))
        S.synced = false
        againN = 0
        if enemies then
            if S.mode == "host" then pcall(enemies.hostWorldChanged) else pcall(enemies.clientWorldChanged) end
            if enemies.aggro then pcall(enemies.aggro.worldChanged) end
        end
        for _, m in ipairs({ destruction or false, regionsync or false, mission or false, bossbar or false, damagesync or false, abilities or false, downed or false, puppets, avatars or false }) do
            if m and m.worldChanged then
                local ok, err = pcall(m.worldChanged)
                if not ok then log("worldChanged failed: " .. tostring(err)) end
            end
        end
        if S.mode == "host" then
            for _, p in pairs(S.peers) do p.synced, p.wantSync = false, nil end
            -- clients reload into it a few seconds later, once the game has saved it (worldsync.lua)
            if worldsync and next(S.peers) then worldResendAt = S.now + 3 end
        end
    end

    -- Host: the state of this world, to one client whose copy of it is ready.
    local function sendWorld(id, p)
        p.wantSync, p.synced = nil, true
        log(string.format("%s is in our world - sending its state", tostring(p.name)))
        local function to(kind) return function(...) send(id, T[kind], true, ...) end end
        local steps = {
            { "traversal", traversal, to("TRAV") },
            { "destruction", destruction, to("DST_BREAK") },
            { "mission", mission, to("MISSION") },
            { "bossbar", bossbar, to("BOSS_BAR") },
            { "enemies", enemies, function(kind, reliable, ...) send(id, T[kind], reliable, ...) end },
        }
        for _, st in ipairs(steps) do
            if st[2] then
                local ok, err = pcall(st[2].hostSendAll, st[3])
                if not ok then log("sync of " .. st[1] .. " failed: " .. tostring(err)) end
            end
        end
        if regionsync and myPos then
            send(id, T.REGION, true, regionsync.HOST_AT, myPos.X, myPos.Y, myPos.Z, myPos.X, myPos.Y, myPos.Z)
        end
    end

    -- Client: ask for the world's state once we are in it.
    local function askForWorld(now, localState)
        if S.mode ~= "client" or S.state ~= "connected" or not localState then return end
        local host = S.peers[S.hostId]
        if not host or host.level ~= localState.level or now - worldKeyAt < SYNC_SETTLE then return end
        if worldsync and worldsync.busy() then return end
        if S.synced then
            local id = enemies and now > againAt and againN < SYNC_AGAIN_MAX and enemies.clientMissing()
            if not id then return end
            againAt, againN = now + SYNC_AGAIN, againN + 1
            log("no copy of enemy #" .. tostring(id) .. ", asking the host for the world state again")
        elseif worldsync and worldsync.stats.loads == loadsBase and not S.reconnectedAt and now - connectedAt < 60 then
            return                                  -- same level name, but still our own world
        end
        S.synced = true
        send(S.hostId, T.RESYNC, true, localState.level)
        log("our copy of the host's world is ready, asking for its state")
    end

    -- Both ways after a join: different game versions have different maps and classes.
    local function sendGameInfo(to)
        if opts.gameInfo then
            local build, version = opts.gameInfo()
            send(to, T.GAME_INFO, true, tostring(build or ""), tostring(version or ""))
        end
    end

    -- A client learns of the other clients from the host's ROSTER, so their names are there first.
    local function knownPeer(sender)
        return S.peers[sender] or (S.mode == "client" and sender == S.hostId and addPeer(sender, nil)) or nil
    end

    -- Host: who is here, to every client (0.16.0: more than one client).
    local function sendRoster()
        rosterDirty = false
        for id in pairs(S.peers) do
            local lines = {}
            for other, p in pairs(S.peers) do
                if other ~= id then
                    lines[#lines + 1] = string.format("%d\t%d\t%s", other, p.rtt and math.floor(p.rtt + 0.5) or -1,
                        (tostring(p.name):gsub("[\t\n]", " ")))
                end
            end
            send(id, T.ROSTER, true, table.concat(lines, "\n"))
        end
    end

    local function onRoster(text)
        local here = {}
        for id, ping, name in text:gmatch("(%d+)\t(%-?%d+)\t([^\n]*)") do
            id, ping = math.tointeger(tonumber(id)), tonumber(ping)
            if id ~= tr.selfId and id ~= S.hostId then
                here[id] = true
                addPeer(id, name).rtt = ping >= 0 and ping or nil
                H("setTeammate", id, { ping = ping >= 0 and ping or false })
            end
        end
        for id in pairs(S.peers) do
            if id ~= S.hostId and not here[id] then dropPeer(id, "left") end
        end
    end

    -----------------------------------------------------------------------------------------

    function S.start(now)
        S.now = now
        started = now
        local f = friends()
        if valid(f) then
            local ok, n = pcall(function() return str(f:GetPersonaName()) end)
            if ok and n ~= "" and not opts.name then S.selfName = n end
        end
        puppets.isHost = (S.mode == "host")
        if S.mode == "host" then
            setPresence("host")
            S.state = "hosting"
            log("hosting as " .. S.selfName .. " (" .. tostring(tr.selfId) .. ")")
            if enemies then
                enemies.setRole("host")
                pcall(enemies.hostAdoptPool, function() end)   -- ids for enemies already alive
            end
            if destruction then destruction.setRole("host") end
            if worldsync then worldsync.setRole("host") end
            if damagesync then damagesync.setRole("host") end
            if interact then interact.setRole("host") end
            if storysync then storysync.setRole("host") end
            if regionsync then regionsync.setRole("host") end
            if traversal then traversal.setRole("host") end
            if mission then mission.setRole("host") end
            if avatars then avatars.setRole("host") end
            if abilities then abilities.setRole("host") end
            if bossbar then bossbar.setRole("host") end
        elseif S.mode == "client" then
            setPresence("client")
            if not S.hostId then
                local hosts = scanFriends("host")
                if #hosts > 0 then
                    S.hostId = hosts[1].id
                    log(string.format("found host via Steam friends: %s (%s)", hosts[1].name, tostring(hosts[1].id)))
                end
            end
            if not S.hostId then
                S.state = "failed"
                S.error = "没有找到正在开房的 Steam 好友"
                log("join: no friend is hosting")
                return
            end
            S.state = "connecting"
            log("connecting to " .. tostring(S.hostId))
            if enemies then enemies.setRole("client") end
            if destruction then destruction.setRole("client") end
            if worldsync then worldsync.setRole("client") end
            if damagesync then damagesync.setRole("client") end
            if interact then interact.setRole("client") end
            if storysync then storysync.setRole("client") end
            if regionsync then regionsync.setRole("client") end
            if traversal then traversal.setRole("client") end
            if mission then mission.setRole("client") end
            if avatars then avatars.setRole("client") end
            if abilities then abilities.setRole("client") end
            if bossbar then bossbar.setRole("client") end
        elseif S.mode == "loopback" then
            addPeer(tr.fakePeer, "Loopback")
            S.state = "loopback"
            log("loopback: your own state comes back as a remote player 2 s later")
        end
    end

    -- To everyone else in the session: host -> every client, client -> host (which relays).
    function S.broadcast(kindName, reliable, ...)
        if S.mode == "host" then
            for id in pairs(S.peers) do send(id, T[kindName], reliable, ...) end
        elseif S.mode == "client" and S.hostId then
            send(S.hostId, T[kindName], reliable, ...)
        end
    end

    function S.stop()
        for id in pairs(S.peers) do
            if S.mode ~= "loopback" then send(id, T.BYE, true) end
            dropPeer(id, "session stopped")
        end
        if tr.kind == "steam" then
            local f = friends()
            if valid(f) then pcall(function() f:ClearRichPresence() end) end
        end
        S.state = "stopped"
        if enemies then pcall(enemies.clear) end
        if destruction then pcall(destruction.clear) end
        if worldsync then pcall(worldsync.clear) end
        if downed then pcall(downed.clear) end
        if timestop then pcall(timestop.clear) end
        if interact then pcall(interact.clear) end
        if storysync then pcall(storysync.clear) end
        if regionsync then pcall(regionsync.clear) end
        if traversal then pcall(traversal.clear) end
        if mission then pcall(mission.clear) end
        if avatars then pcall(avatars.clear) end
        if abilities then pcall(abilities.clear) end
        if peerlogs then pcall(peerlogs.clear) end
        if bossbar then pcall(bossbar.clear) end
        if damagesync then pcall(damagesync.clear) end
        if give then pcall(give.clear) end
        if tr.flush then pcall(tr.flush) end          -- the BYEs above
        H("setStatus", nil)
        H("clear")
    end

    -- Own health (PLAYER_HP) and inventory cursor (CURSOR / DRAG_ITEM), see docs/ui-design.md.
    local function sendUi(localState, dt, targets)
        if #targets == 0 then return end
        timers.hp = timers.hp + dt
        timers.hpForce = timers.hpForce + dt
        if localState and type(localState.hp) == "number" and timers.hp >= 0.1 then
            local downFlag = (downed and downed.isDown()) and 1 or 0
            local changed = lastHp == nil or math.abs(localState.hp - lastHp) >= 1 or downFlag ~= lastDownFlag
            if changed or timers.hpForce >= 2 then
                timers.hp, timers.hpForce = 0, 0
                lastHp, lastDownFlag = localState.hp, downFlag
                local maxHp = type(localState.maxHp) == "number" and localState.maxHp or 0
                lastMaxHp = maxHp
                local bytes = codec.encode(T.PLAYER_HP, tr.selfId, localState.hp, maxHp, downFlag)
                -- reliable when the downed flag is in it: a lost "downed" would strand the player
                for _, id in ipairs(targets) do sendRaw(id, bytes, downFlag == 1) end
            end
        end

        timers.cursor = timers.cursor + dt
        if not hud or timers.cursor < 0.066 then return end
        timers.cursor = 0
        local okC, c = pcall(hud.getLocalCursor)
        if not okC or not c then return end
        local item = (c.open and c.drag and c.drag.item) or ""
        if item ~= lastDragItem then
            lastDragItem = item
            local bytes = codec.encode(T.DRAG_ITEM, tr.selfId, item)
            for _, id in ipairs(targets) do sendRaw(id, bytes, true) end
        end
        local cur
        if c.open and c.x then
            local flags = 1 | (c.drag and 2 or 0)
            cur = { math.floor(c.x * 65535), math.floor(c.y * 65535), flags,
                c.drag and c.drag.kind or 0, c.drag and c.drag.index or 0 }
        elseif lastCursor and lastCursor[3] ~= 0 then
            cur = { 0, 0, 0, 0, 0 }           -- inventory closed: tell everyone once, reliably
        end
        if cur and (not lastCursor or cur[1] ~= lastCursor[1] or cur[2] ~= lastCursor[2]
                or cur[3] ~= lastCursor[3] or cur[4] ~= lastCursor[4] or cur[5] ~= lastCursor[5]) then
            lastCursor = cur
            local bytes = codec.encode(T.CURSOR, tr.selfId, table.unpack(cur))
            for _, id in ipairs(targets) do sendRaw(id, bytes, cur[3] == 0) end
        end
    end

    -----------------------------------------------------------------------------------------

    local function onPacket(bytes)
        local kind, sender, a, b, c, d, e, f, g, h, i, j, k, l = codec.decode(bytes)
        if not kind then
            log("bad packet: " .. tostring(sender))
            return
        end
        if S.mode == "loopback" then sender = tr.fakePeer end
        if sender == tr.selfId then return end
        -- Any packet keeps a peer alive (a host in the main menu or a loading screen sends no STATE).
        local seen = S.peers[sender]
        if seen then seen.lastSeen = S.now
        elseif S.mode == "host" and S.dropped[sender] and kind ~= T.HELLO and S.now - S.dropped[sender] > REJOIN_EVERY then
            -- Its game stood still longer than TIMEOUT and goes on now, not knowing it was dropped: it
            -- would play on alone until our silence times out over there too.
            S.dropped[sender] = S.now
            send(sender, T.REJOIN, true)
        end
        if WORLD_KINDS[kind] and S.mode ~= "loopback" then
            if S.mode == "client" and not S.synced then return end
            if S.mode == "host" and not (seen and seen.synced) then return end
        end

        if kind == T.HELLO and S.mode == "host" then
            if a ~= M.MOD_BUILD then
                send(sender, T.REJECT, true, "mod build mismatch: host " .. M.MOD_BUILD .. ", you " .. tostring(a))
                log("rejected " .. tostring(b) .. ": mod build " .. tostring(a))
                return
            end
            tr.accept(sender)
            -- somebody else in a place that was not given up properly
            if S.peers[sender] and S.peers[sender].name ~= b then dropPeer(sender, "replaced") end
            local isNew = S.peers[sender] == nil
            addPeer(sender, b)
            send(sender, T.WELCOME, true, S.selfName, sender)
            -- saves and the like only once someone really joined (user request 2026-11-13)
            if isNew and opts.onPeerJoined then pcall(opts.onPeerJoined, sender) end
            if isNew and peerlogs then send(sender, T.LOG_REQ, true, 1) end
            if lastLevelSent then send(sender, T.LEVEL, true, lastLevelSent) end
            sendGameInfo(sender)
            if traversal then
                pcall(traversal.hostSendAll, function(x, y, z, pkg) send(sender, T.TRAV, true, x, y, z, pkg) end)
            end
            -- the rest of the world's state follows its RESYNC
            S.peers[sender].synced = false
            -- The client repeats HELLO every second until WELCOME arrives, so over Steam two or three
            -- HELLOs come in: the save went out (and was loaded) twice (2026-11-13). Once per 30 s.
            local jp = S.peers[sender]
            if worldsync and jp and (jp.saveSentAt == nil or S.now - jp.saveSentAt > 30) then
                jp.saveSentAt = S.now
                -- it is still in its own level while it loads ours: no "alone in another level" pull yet
                jp.lastPull, jp.awaySince = S.now, nil
                local ok, err = pcall(worldsync.hostSendTo, function(id, total, off, bytes)
                    send(sender, T.WORLD_SAVE, true, id, total, off, bytes)
                end)
                if not ok then log("worldsync send failed: " .. tostring(err)) end
            end
        elseif kind == T.WELCOME and S.mode == "client" then
            if sender ~= S.hostId then return end
            tr.selfId = b
            if S.state ~= "connected" then
                log("connected to host " .. tostring(a))
                if S.reconnectUntil then
                    S.reconnectUntil = nil
                    S.reconnectedAt = S.now
                    -- what died or broke while we were away: start over from the host's state
                    S.synced = false
                    if enemies then pcall(enemies.clientWorldChanged, true) end
                    log("reconnected to the host")
                    H("notify", "已重新连上房主", nil, 5)
                elseif not S.everConnected then
                    -- first contact: now the client's save may be backed up and protected (before
                    -- the host save, which follows WELCOME, is loaded)
                    if opts.onConnected then pcall(opts.onConnected) end
                end
                S.everConnected = true
                connectedAt = S.now
                sendGameInfo(sender)
                if peerlogs then send(sender, T.LOG_REQ, true, 1) end
            end
            S.state = "connected"
            addPeer(sender, a)
            if lastLevelSent then send(sender, T.LEVEL, true, lastLevelSent) end
        elseif kind == T.REJECT then
            local hb, yb = tostring(a):match("mod build mismatch: host (%d+), you (%d+)")
            if hb then
                fail("和房主的 VBMP 版本不一样（协议 " .. hb .. " / " .. yb .. "）。两个人都重启游戏，等主菜单显示已更新后再重启一次")
            else
                fail("被房主拒绝：" .. tostring(a))
            end
            log("rejected by host: " .. tostring(a))
        elseif kind == T.STATE then
            local p = knownPeer(sender)
            if not p then return end
            p.lastSeen, p.stateAt = S.now, S.now
            p.pos = { X = b, Y = c, Z = d }          -- enemies.lua picks shot targets from these
            puppets.push(sender, S.now, b, c, d, e, f)
            if S.mode == "host" then
                for id in pairs(S.peers) do if id ~= sender then sendRaw(id, bytes, false) end end
            end
        elseif kind == T.PLAYER_GEAR or kind == T.PLAYER_FIRE then
            if not avatars then return end
            if S.mode == "host" and not S.peers[sender] then return end
            if kind == T.PLAYER_GEAR then avatars.onGear(sender, a) else avatars.onFire(sender, a, b, c, d, e) end
            if S.mode == "host" then
                for id in pairs(S.peers) do if id ~= sender then sendRaw(id, bytes, kind == T.PLAYER_GEAR) end end
            end
        elseif kind == T.ABILITY then
            if not abilities then return end
            if S.mode == "host" and not S.peers[sender] then return end
            abilities.onRemote(a, b, c, d, e, f, g, h, i, j)
            if S.mode == "host" then
                for id in pairs(S.peers) do if id ~= sender then sendRaw(id, bytes, true) end end
            end
        elseif kind == T.LEVEL then
            local p = knownPeer(sender)
            if not p then return end
            if p.level ~= a then log(string.format("%s is in %s", tostring(p.name), tostring(a))) end
            p.level = a
            puppets.setLevel(sender, a)
            H("setTeammate", sender, { otherLevel = (lastLevelSent ~= nil and a ~= lastLevelSent) })
            relay(sender, bytes, true)
        elseif kind == T.PLAYER_HP then
            if not knownPeer(sender) then return end
            H("setTeammate", sender, { hp = a, maxHp = b, downed = ((c or 0) & 1) ~= 0 })
            local pp = S.peers[sender]
            if pp then
                pp.downed = ((c or 0) & 1) ~= 0
                pp.hp, pp.maxHp = a, b
                puppets.setDowned(sender, pp.downed)
            end
            relay(sender, bytes, false)
        elseif kind == T.CURSOR then
            if not knownPeer(sender) then return end
            local flags = c or 0
            local drag = nil
            if (flags & 2) ~= 0 then drag = { kind = d, index = e, item = dragItems[sender] } end
            H("setRemoteCursor", sender, a / 65535, b / 65535, (flags & 1) ~= 0, drag)
            relay(sender, bytes, (flags & 1) == 0)
        elseif kind == T.DRAG_ITEM then
            if not knownPeer(sender) then return end
            dragItems[sender] = a
            relay(sender, bytes, true)
        elseif kind == T.ENEMY_SPAWN or kind == T.ENEMY_STATE or kind == T.ENEMY_DESPAWN or kind == T.ENEMY_DEATH
            or kind == T.ENEMY_SHOT or kind == T.ENEMY_ANIM or kind == T.ENEMY_STATUS or kind == T.HIT_RESULT then
            if S.mode ~= "client" or sender ~= S.hostId or not enemies then return end
            if kind == T.ENEMY_SPAWN then enemies.clientOnSpawn(a, b, c, d, e, f)
            elseif kind == T.ENEMY_STATE then enemies.clientOnState(S.now, a, b, c, d, e, f, g)
            elseif kind == T.ENEMY_DEATH then enemies.clientOnDeath(a, b)
            elseif kind == T.ENEMY_SHOT then enemies.clientOnShot(a, b, c, d, e, f, g)
            elseif kind == T.ENEMY_ANIM then enemies.clientOnAnim(a, b, c, d, e, f)
            elseif kind == T.ENEMY_STATUS then enemies.clientOnStatus(a, b, c, d, e, f, g, h, i, j)
            elseif kind == T.HIT_RESULT then enemies.clientOnHitResult(a, b, c, d, e)
            else enemies.clientOnDespawn(a) end
        elseif kind == T.ENEMY_HIT then
            -- client hit intent: the host applies it through the game's own damage path
            if S.mode ~= "host" or not knownPeer(sender) or not enemies then return end
            enemies.hostOnHit(sender, a, b, c, d, e, f, g)
        elseif kind == T.PLAYER_MODS then
            if S.mode == "host" and knownPeer(sender) and enemies then enemies.hostOnMods(sender, a, b, c, d) end
        elseif kind == T.DST_HIT then
            if damagesync and S.mode == "host" and knownPeer(sender) then damagesync.onHit(a, b, c, d, e, f, g, h, i) end
        elseif kind == T.RADIAL then
            if not damagesync then return end
            if (S.mode == "host" and knownPeer(sender)) or (S.mode == "client" and sender == S.hostId) then
                damagesync.onRadial(a, b, c, d, e, f, g, h, i, j, k, l, S.mode == "host" and sender or nil)
            end
        elseif kind == T.PLAYER_HIT then
            if damagesync and S.mode == "client" and sender == S.hostId then damagesync.onPlayerHit(a) end
        elseif kind == T.INTERACT then
            if not interact then return end
            if (S.mode == "host" and knownPeer(sender)) or (S.mode == "client" and sender == S.hostId) then
                interact.onRemote(a, b, c, d, e, sender)
            end
        elseif kind == T.STORY then
            if not storysync then return end
            if (S.mode == "host" and knownPeer(sender)) or (S.mode == "client" and sender == S.hostId) then
                storysync.onRemote(a, b, c, d, e, sender)
            end
        elseif kind == T.REGION then
            if not regionsync then return end
            if (S.mode == "host" and knownPeer(sender)) or (S.mode == "client" and sender == S.hostId) then
                regionsync.onRemote(a, b, c, d, e, f, g, sender)
            end
        elseif kind == T.MISSION then
            if not mission then return end
            if (S.mode == "host" and knownPeer(sender)) or (S.mode == "client" and sender == S.hostId) then
                mission.onRemote(a, b, c, d, e, sender)
            end
        elseif kind == T.TRAV then
            if traversal and S.mode == "client" and sender == S.hostId then traversal.onRemote(a, b, c, d) end
        elseif kind == T.WIPE then
            if downed and S.mode == "client" and sender == S.hostId then downed.onWipe() end
        elseif kind == T.TIMESTOP then
            if not timestop then return end
            if (S.mode == "host" and knownPeer(sender)) or (S.mode == "client" and sender == S.hostId) then
                timestop.onRemote(a, sender)
            end
        elseif kind == T.REVIVE then
            if not downed or not knownPeer(sender) then return end
            if a == tr.selfId then
                downed.onRevived(S.peers[sender] and S.peers[sender].name)
            elseif S.mode == "host" and S.peers[a] then
                sendRaw(a, bytes, true)                       -- client revives client: forward
            end
        elseif kind == T.REVIVING then
            if not downed or not knownPeer(sender) then return end
            if a == tr.selfId then downed.onReviving(S.peers[sender] and S.peers[sender].name, b)
            elseif S.mode == "host" and S.peers[a] then sendRaw(a, bytes, true) end
        elseif kind == T.MARK then
            if not knownPeer(sender) then return end
            local p = S.peers[sender]
            if p and (p.level == nil or lastLevelSent == nil or p.level == lastLevelSent) then
                H("addMark", sender, a, b, c, d)
            end
            relay(sender, bytes, true)
        elseif kind == T.ROSTER then
            if S.mode == "client" and sender == S.hostId and S.state == "connected" then onRoster(a) end
        elseif kind == T.SAY then
            if not knownPeer(sender) then return end
            H("say", sender, a)
            relay(sender, bytes, true)
        elseif kind == T.GIVE or kind == T.GIVE_REPLY then
            local p = knownPeer(sender)
            if not p or not give then return end
            if a == tr.selfId then
                if kind == T.GIVE then give.onGive(sender, p.name, b, c, d, e) else give.onReply(sender, p.name, b, c) end
            elseif S.mode == "host" and S.peers[a] then sendRaw(a, bytes, true) end
        elseif kind == T.WORLD_SAVE then
            if worldsync and S.mode == "client" and sender == S.hostId then
                -- After a reconnect the host sends its save again (we are new to it). If we never
                -- left its level, loading it would only throw us back to the saved spot: skip it.
                -- (its LEVEL came just before: it may have moved on while we were gone)
                local hp = S.peers[sender]
                if S.reconnectedAt and S.now - S.reconnectedAt < 15 and S.hostLevelAtDrop and S.hostLevelAtDrop == lastLevelSent
                    and hp and hp.level == lastLevelSent then
                    if c == 0 then log("reconnect: still in the host's level, its save is not loaded again") end
                    return
                end
                worldsync.onChunk(a, b, c, d)
            end
        elseif kind == T.DST_BREAK then
            if not destruction then return end
            if S.mode == "host" and knownPeer(sender) then destruction.onRemote(a, b, c, d, sender)
            elseif S.mode == "client" and sender == S.hostId then destruction.onRemote(a, b, c, d, nil) end
        elseif kind == T.PING then
            -- known players only: a client the host had dropped kept getting PONGs, so it never
            -- noticed and played on alone for good (dual test 2026-12-24; 0.13.0 and earlier)
            if knownPeer(sender) then send(sender, T.PONG, false, a) end
        elseif kind == T.PONG then
            local p = S.peers[sender]
            if p then
                p.rtt = (S.now - a) * 1000
                H("setTeammate", sender, { ping = p.rtt })
            end
        elseif kind == T.BOSS_BAR then
            if bossbar and S.mode == "client" and sender == S.hostId then bossbar.onRemote(a, b, c, d, e, f, g, h) end
        elseif kind == T.LOG_REQ then
            -- only between the host and a client (no relay): whoever asks gets our logs
            if peerlogs and (S.peers[sender] or sender == S.hostId) then peerlogs.onRequest(sender, S.now) end
        elseif kind == T.LOG_CHUNK then
            if peerlogs and (S.peers[sender] or sender == S.hostId) then
                local p = S.peers[sender]
                pcall(peerlogs.onChunk, p and p.name or tostring(sender), a, b, c, d)
            end
        elseif kind == T.RESYNC then
            local p = S.peers[sender]
            if S.mode == "host" and p then
                p.level, p.wantSync = a, true
                puppets.setLevel(sender, a)
            end
        elseif kind == T.GAME_INFO then
            local build, version = "", ""
            if opts.gameInfo then build, version = opts.gameInfo() end
            local p = S.peers[sender]
            log(string.format("%s: game build %s, VBMP %s (ours: %s, %s)", tostring(p and p.name or sender), a, b, tostring(build), tostring(version)))
            if a ~= "" and build and build ~= "" and a ~= build then
                H("notify", "你和队友的游戏版本不一样（" .. tostring(build) .. " / " .. a .. "）。两边都在 Steam 更新到最新版再玩，否则敌人和建筑可能对不上", nil, 15)
            end
        elseif kind == T.REJOIN then
            if S.mode == "client" and sender == S.hostId and S.state == "connected" and seen then
                log("the host dropped us meanwhile")
                dropPeer(sender, "timed out")
            end
        elseif kind == T.BYE then
            dropPeer(sender, "said bye")
        end
    end

    -- local: { x, y, z, yaw, pitch, level } or nil when there is no player (menus, loading)
    local function step(now, dt, localState)
        S.now = now
        if localState then
            myPos = { X = localState.x, Y = localState.y, Z = localState.z }
            local key = localState.world or localState.level
            if key ~= worldKey then onWorldChanged(key) end
        end
        if tr.advance then tr.advance(dt) end
        tr.poll(onPacket)

        if S.state == "failed" or S.state == "stopped" then return end
        if bossbar then
            if downed and downed.isDead and downed.isDead() then pcall(bossbar.playerDied) end
            local ok, err = pcall(bossbar.tick, dt, function(...)
                for id, p in pairs(S.peers) do if p.synced then send(id, T.BOSS_BAR, true, ...) end end
            end)
            if not ok then log("bossbar tick failed: " .. tostring(err)) end
        end
        if peerlogs then
            pcall(peerlogs.tick, now, function(id, tag, total, off, bytes) send(id, T.LOG_CHUNK, true, tag, total, off, bytes) end)
            -- Ask again every LOG_EVERY s while connected: the join-time logs end at the join, and
            -- what happened later (a mission, a boss) is what we need (2026-11-13: the host's log
            -- stopped at 03:50:45, the problems came at 03:51-03:58).
            for id, p in pairs(S.peers) do
                if (S.mode == "host" or (S.mode == "client" and id == S.hostId and S.state == "connected")) then
                    p.logAskAt = p.logAskAt or now
                    if now - p.logAskAt > LOG_EVERY then
                        p.logAskAt = now
                        send(id, T.LOG_REQ, true, 1)
                    end
                end
            end
        end

        if localState and localState.level ~= lastLevelSent then
            lastLevelSent = localState.level
            timers.level = LEVEL_EVERY      -- send right away
        end
        -- Only the host moves the team to another level (docs/coop-issues.md #13): a client that
        -- took a lift / teleporter / extraction alone is sent the host's world again after
        -- AWAY_LIMIT and reloads into it. Not while the host's own level change is being sent,
        -- and not for a client sitting in the main menu.
        if S.mode == "host" and worldsync and lastLevelSent and not worldResendAt then
            for id, p in pairs(S.peers) do
                local away = p.level and p.level ~= lastLevelSent and not tostring(p.level):find("MainMenu", 1, true)
                if not away then
                    p.awaySince = nil
                else
                    p.awaySince = p.awaySince or now
                    if now - p.awaySince > AWAY_LIMIT and now - (p.lastPull or -1e9) > PULL_QUIET then
                        p.lastPull = now
                        log(string.format("%s is alone in %s - sending them back to %s", tostring(p.name), tostring(p.level), tostring(lastLevelSent)))
                        H("notify", tostring(p.name) .. " 去了别的关卡，正在把他带回来")
                        if traversal then
                            pcall(traversal.hostSendAll, function(x, y, z, pkg) send(id, T.TRAV, true, x, y, z, pkg) end)
                        end
                        pcall(worldsync.hostSendTo, function(tid, total, off, bytes)
                            send(id, T.WORLD_SAVE, true, tid, total, off, bytes)
                        end)
                    end
                end
            end
        end
        if worldResendAt and now >= worldResendAt then
            worldResendAt = nil
            for _, p in pairs(S.peers) do p.lastPull = now end
            for id in pairs(S.peers) do
                if traversal then
                    pcall(traversal.hostSendAll, function(x, y, z, pkg) send(id, T.TRAV, true, x, y, z, pkg) end)
                end
                local ok, err = pcall(worldsync.hostSendTo, function(tid, total, off, bytes)
                    send(id, T.WORLD_SAVE, true, tid, total, off, bytes)
                end)
                if not ok then log("worldsync resend failed: " .. tostring(err)) end
            end
        end

        askForWorld(now, localState)
        if S.mode == "host" and localState and not worldResendAt then
            for id, p in pairs(S.peers) do
                if p.wantSync and p.level == lastLevelSent then sendWorld(id, p) end
            end
        end

        if S.mode == "client" and S.state == "connecting" then
            timers.hello = timers.hello + dt
            if timers.hello >= HELLO_EVERY then
                timers.hello = 0
                send(S.hostId, T.HELLO, true, M.MOD_BUILD, S.selfName)
            end
            if S.reconnectUntil then
                if now > S.reconnectUntil then
                    log("reconnect: host did not answer in " .. RECONNECT_WINDOW .. " s")
                    S.reconnectUntil = nil
                    S.hostGone = "timed out"
                end
            elseif now - started > (opts.helloGiveUp or HELLO_GIVE_UP) then
                fail("连接超时（房主没有回应）。确认两人版本相同；房主点 [离开联机] 再重新开房，然后再加入")
                log("join: host did not answer in " .. (opts.helloGiveUp or HELLO_GIVE_UP) .. " s")
            end
            return
        end

        if S.mode == "host" and tr.kind == "steam" then
            timers.scan = timers.scan + dt
            if timers.scan >= ACCEPT_SCAN_EVERY then
                timers.scan = 0
                for _, fr in ipairs(scanFriends("client")) do
                    if fr.id and not S.peers[fr.id] then tr.accept(fr.id) end
                end
            end
        end

        -- targets: everyone we talk to (a client: the host alone, which passes things on); ready:
        -- those in the same world as us (host only, see WORLD_KINDS)
        local targets, ready, others = {}, {}, 0
        for id, p in pairs(S.peers) do
            others = others + 1
            if S.mode ~= "client" or id == S.hostId then table.insert(targets, id) end
            if p.synced then table.insert(ready, id) end
        end

        timers.send = timers.send + dt
        if localState and timers.send >= SEND_RATE then
            timers.send = 0
            local bytes = codec.encode(T.STATE, tr.selfId, now, localState.x, localState.y, localState.z,
                localState.yaw, localState.pitch, 0)
            for _, id in ipairs(targets) do sendRaw(id, bytes, false) end
        end

        sendUi(localState, dt, targets)

        if enemies and S.mode == "host" then
            -- Remote players on the host's level: aggro stand-ins and enemy shot targeting.
            -- Runs with no peers too, so stand-ins of players who left are removed.
            local remote = {}
            for id, p in pairs(S.peers) do
                if p.synced and present(p) then
                    table.insert(remote, { id = id, pos = p.pos })
                end
            end
            local ok, err = pcall(enemies.hostTick, dt, function(kind, reliable, ...)
                local bytes = codec.encode(T[kind], tr.selfId, ...)
                for _, id in ipairs(ready) do sendRaw(id, bytes, reliable) end
            end, {
                remote = remote,
                peers = #targets,
                sendTo = function(id, kind, reliable, ...) send(id, T[kind], reliable, ...) end,
            })
            if not ok then log("enemies host tick failed: " .. tostring(err)) end
        end
        if destruction and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local ok, err = pcall(destruction.tick, dt, function(n, x, y, z, except)
                if S.mode == "host" then
                    for _, id in ipairs(ready) do
                        if id ~= except then send(id, T.DST_BREAK, true, n, x, y, z) end
                    end
                else
                    send(S.hostId, T.DST_BREAK, true, n, x, y, z)
                end
            end)
            if not ok then log("destruction tick failed: " .. tostring(err)) end
        end
        if interact and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local ok, err = pcall(interact.tick, dt, function(cls, x, y, z, hold, except)
                if S.mode == "host" then
                    for _, id in ipairs(ready) do if id ~= except then send(id, T.INTERACT, true, cls, x, y, z, hold) end end
                else
                    send(S.hostId, T.INTERACT, true, cls, x, y, z, hold)
                end
            end)
            if not ok then log("interact tick failed: " .. tostring(err)) end
        end
        if storysync and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local ok, err = pcall(storysync.tick, dt, function(cls, x, y, z, code, except)
                if S.mode == "host" then
                    for _, id in ipairs(ready) do if id ~= except then send(id, T.STORY, true, cls, x, y, z, code) end end
                else
                    send(S.hostId, T.STORY, true, cls, x, y, z, code)
                end
            end)
            if not ok then log("story tick failed: " .. tostring(err)) end
        end
        if regionsync and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local ok, err = pcall(regionsync.tick, dt, function(cls, x, y, z, px, py, pz, except)
                if S.mode == "host" then
                    for _, id in ipairs(ready) do if id ~= except then send(id, T.REGION, true, cls, x, y, z, px, py, pz) end end
                else
                    send(S.hostId, T.REGION, true, cls, x, y, z, px, py, pz)
                end
            end, function()
                local list = {}
                for _, p in pairs(S.peers) do
                    if p.pos and (not lastLevelSent or p.level == lastLevelSent) then list[#list + 1] = p.pos end
                end
                return list
            end)
            if not ok then log("region tick failed: " .. tostring(err)) end
        end
        if mission and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local ok, err = pcall(mission.tick, dt, function(cls, x, y, z, code, except)
                if S.mode == "host" then
                    for _, id in ipairs(ready) do if id ~= except then send(id, T.MISSION, true, cls, x, y, z, code) end end
                else
                    send(S.hostId, T.MISSION, true, cls, x, y, z, code)
                end
            end)
            if not ok then log("mission tick failed: " .. tostring(err)) end
        end
        if timestop and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local ok, err = pcall(timestop.tick, function(d, except)
                if S.mode == "host" then
                    for _, id in ipairs(targets) do if id ~= except then send(id, T.TIMESTOP, true, d) end end
                else
                    send(S.hostId, T.TIMESTOP, true, d)
                end
            end, S.mode == "host")
            if not ok then log("timestop tick failed: " .. tostring(err)) end
        end
        if downed and S.mode ~= "loopback" then
            local mates = {}
            for id, p in pairs(S.peers) do
                if not lastLevelSent or p.level == lastLevelSent then
                    mates[id] = { name = p.name, pos = p.pos, downed = p.downed }
                end
            end
            local ok, err = pcall(downed.tick, dt, {
                teammates = mates,
                isHost = (S.mode == "host"),
                sendWipe = function() for _, id in ipairs(targets) do send(id, T.WIPE, true) end end,
                sendReviving = function(id, percent)
                    if S.mode == "host" then send(id, T.REVIVING, true, id, percent)
                    elseif S.hostId then send(S.hostId, T.REVIVING, true, id, percent) end
                end,
                sendRevive = function(id)
                    if S.mode == "host" then send(id, T.REVIVE, true, id)
                    elseif S.hostId then send(S.hostId, T.REVIVE, true, id) end
                end,
            })
            if not ok then log("downed tick failed: " .. tostring(err)) end
        end
        if give and S.mode ~= "loopback" then
            -- not into a world this client is about to leave: the host's save replaces its backpack
            local ok, err = pcall(give.tick, dt, S.mode == "host" or S.synced, function(id, kind, ...)
                send(S.mode == "host" and id or S.hostId, T[kind], true, id, ...)
            end)
            if not ok then log("give tick failed: " .. tostring(err)) end
        end
        if damagesync and (S.mode == "host" or (S.mode == "client" and S.hostId)) then
            local near = {}
            for id, p in pairs(S.peers) do
                if present(p) and (S.mode == "client" or p.synced) then table.insert(near, { id = id, pos = p.pos }) end
            end
            local ok, err = pcall(damagesync.tick, {
                remote = near,
                sendTo = function(id, kind, ...) send(id, T[kind], true, ...) end,
                sendHost = function(kind, ...) if S.hostId then send(S.hostId, T[kind], true, ...) end end,
            })
            if not ok then log("damagesync tick failed: " .. tostring(err)) end
        end
        if enemies and S.mode == "client" and S.hostId then
            local ok, err = pcall(enemies.clientFlushHits, function(kind, reliable, ...)
                send(S.hostId, T[kind], reliable, ...)
            end)
            if not ok then log("enemies hit flush failed: " .. tostring(err)) end
        end

        timers.status = timers.status + dt
        if timers.status >= 1 then
            timers.status = 0
            H("setStatus", others > 0 and string.format("联机 · %d 人", others + 1)
                or S.mode == "host" and "联机 · 等待好友" or "联机 · 正在连接")
        end

        if S.mode == "host" and rosterDirty then sendRoster() end
        timers.level = timers.level + dt
        if lastLevelSent and timers.level >= LEVEL_EVERY then
            timers.level = 0
            if S.mode == "host" then sendRoster() end
            for _, id in ipairs(targets) do send(id, T.LEVEL, true, lastLevelSent) end
        end

        timers.ping = timers.ping + dt
        if timers.ping >= PING_EVERY and S.mode ~= "loopback" then
            timers.ping = 0
            for _, id in ipairs(targets) do send(id, T.PING, false, now) end
        end

        if S.mode ~= "loopback" then
            for id, p in pairs(S.peers) do
                if now - p.lastSeen > TIMEOUT then dropPeer(id, "timed out") end
            end
            if S.mode == "client" and S.state == "connected" and not S.peers[S.hostId] then
                fail("与房主断开")
            end
        end
    end

    -- Everything sent during a step goes out in one write (transport.lua), whichever way it ends.
    function S.update(now, dt, localState)
        local ok, err = pcall(step, now, dt, localState)
        if tr.flush then tr.flush() end
        if not ok then error(err, 0) end
    end

    -- For the co-op screen (menu.lua).
    function S.team()
        local t = { mode = S.mode, state = S.state, error = S.error, members = {
            { id = "me", me = true, name = S.selfName, host = S.mode == "host", hp = lastHp, maxHp = lastMaxHp,
              downed = lastDownFlag == 1 } } }
        for id, p in pairs(S.peers) do
            table.insert(t.members, { id = id, name = p.name, host = id == S.hostId, hp = p.hp, maxHp = p.maxHp, ping = p.rtt,
                downed = p.downed, elsewhere = lastLevelSent ~= nil and p.level ~= nil and p.level ~= lastLevelSent })
        end
        return t
    end

    function S.describe()
        local lines = {}
        local label = ({ host = "房主", client = "客户端", loopback = "本机回环" })[S.mode] or S.mode
        table.insert(lines, string.format("模式：%s　状态：%s", label, S.state))
        if S.error then table.insert(lines, "错误：" .. S.error) end
        table.insert(lines, string.format("我：%s（%s）", S.selfName, tostring(tr.selfId)))
        for id, p in pairs(S.peers) do
            table.insert(lines, string.format("  %s　延迟 %s　关卡 %s", tostring(p.name),
                p.rtt and string.format("%.0f ms", p.rtt) or "-", tostring(p.level or "?")))
        end
        if enemies and enemies.role then
            local es = enemies.stats
            table.insert(lines, string.format("敌人：%d　（生成 %d　移除 %d　删除本地 %d）",
                enemies.count(), es.spawned, es.removed, es.killedLocal) ..
                string.format("　命中 发%d 收%d　子弹 转%d 放%d", es.hitsSent or 0, es.hitsApplied or 0,
                    es.shotsSent or 0, es.shotsReplayed or 0) .. string.format("　动作 %d", es.anims or 0) ..
                ((S.mode == "host") and string.format("　加强 血%d 额外%d", es.scaled or 0, es.extras or 0) or ""))
            if enemies.role == "host" and enemies.aggro then
                local n, toPeers = enemies.aggro.count()
                local as = enemies.aggro.stats
                table.insert(lines, string.format("仇恨：替身 %d　追队友 %d　切换 %d　子弹改向 %d", n, toPeers,
                    as.switches, as.redirected))
            end
        end
        if destruction and destruction.role then
            local ds = destruction.stats
            table.insert(lines, string.format("破坏：发 %d　收 %d　应用 %d　已破 %d　转发 %d　等待 %d　查找最长 %.0f ms",
                ds.sent, ds.received, ds.applied, ds.already, ds.relayed, destruction.waiting(), ds.scanMs))
        end
        if avatars and avatars.role then
            local vs = avatars.stats
            table.insert(lines, string.format("队友手枪：%d　开火钩 %d　发弹 %d　显示 %d　装备 %d",
                vs.avatars, vs.fireHooks or 0, vs.shotsSent, vs.shotsShown, vs.gearSent))
        end
        if abilities and abilities.role then
            local as = abilities.stats
            local ds = damagesync and damagesync.stats or {}
            table.insert(lines, string.format("手雷技能：发 %d　显示 %d　复制品伤害清零 %d　|　爆炸转发 %d　收 %d",
                as.sent, as.shown, as.zeroed, ds.radialSent or 0, ds.radialApplied or 0))
        end
        local st = tr.stats
        if st then table.insert(lines, string.format("包：发 %d　收 %d　失败 %d", st.sent, st.recv, st.sendFail)) end
        return lines
    end

    return S
end

return M
