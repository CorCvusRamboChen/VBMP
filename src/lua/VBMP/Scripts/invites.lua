-- Friends and invitations (0.16.0). The Steam side is in steam/vbmp-steam.ps1; it and this module
-- talk through small files in Saved\:
--   VBMP_steam_watch.txt     from "-Role watch", which runs while we sit in the main menu without a
--                            session: friends who host, and whether they invited us
--   VBMP_steam_friends.txt   from the helper of our own room: friends who are online
--   VBMP_steam_cmd.txt       to that helper: "invite <id>"
-- A room's owner invites in two ways at once: the friend's own VBMP shows it in the main menu
-- (watch), and Steam sends a normal game invitation. Accepting that one starts the game with
-- "vbmp_join=<SteamID64 of the host>" on its command line, which M.fromCommandLine reads.
-- Off with VBMP.ini invites=0 (then nothing of Steam runs before a session).

local M = {}

local WATCH_AFTER = 6             -- s in the main menu before the helper starts

local function valid(o) return type(o) == "userdata" and o:IsValid() end

local function lines(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local t = {}
    for l in f:lines() do t[#t + 1] = l end
    f:close()
    return t
end

-- opts: saved (folder), run(role, extra) starts the helper, enabled(), idle() in the main menu without a session
function M.new(log, opts)
    local V = { hosts = nil, playing = {} }
    local SESSION = opts.saved .. "VBMP_steam_watch_session.txt"
    local WATCH, FRIENDS, CMD = opts.saved .. "VBMP_steam_watch.txt", opts.saved .. "VBMP_steam_friends.txt", opts.saved .. "VBMP_steam_cmd.txt"
    local token, idleFor = nil, 0
    local known = {}                 -- host id -> true once we told the player
    local sentAt = {}                -- friend id -> os.time() of our invitation

    function V.stop()
        if token then os.remove(SESSION); token = nil; log("invites: friend watch stopped") end
        idleFor, V.hosts, V.playing, known = 0, nil, {}, {}
    end

    local function start()
        token = tostring(os.time()) .. tostring(math.random(1000, 9999))
        local f = io.open(SESSION, "w")
        if not f then token = "none"; return end
        f:write("watch " .. token)
        f:close()
        os.remove(WATCH)
        if not opts.run("watch", " -Token " .. token) then log("invites: no helper"); return end
        log("invites: friend watch started")
    end

    -- Every second. onHost(friend, invited): a friend's room is new to us, or they invited us.
    function V.tick(dt, onHost)
        if not opts.idle() then
            if token then V.stop() end
            return
        end
        if not opts.enabled() then return end
        idleFor = idleFor + dt
        if not token then
            if idleFor >= WATCH_AFTER then start() end
            return
        end
        local t = lines(WATCH)
        if not t or t[1] ~= "ok" then return end
        local hosts, playing, now = {}, {}, {}
        for i = 2, #t do
            local kind, id, name, inv = t[i]:match("^(%a+)\t(%d+)\t(.*)\t(%d)$")
            if kind then
                local fr = { id = math.tointeger(tonumber(id)), name = name ~= "" and name or id, invited = inv == "1" }
                table.insert(kind == "host" and hosts or playing, fr)
                if kind == "host" then now[id .. inv] = fr end
            end
        end
        V.hosts, V.playing = hosts, playing
        for key, fr in pairs(now) do
            if not known[key] then log("invites: " .. (fr.invited and "invited by a friend" or "a friend hosts")); pcall(onHost, fr, fr.invited) end
        end
        known = {}
        for key in pairs(now) do known[key] = true end
    end

    -- For the invite page: nil while the helper has not written it yet.
    -- { { id, name, state } }, state 0 online, 1 in the game, 2 VBMP open, 3 already here; best first
    function V.friends()
        local t = lines(FRIENDS)
        if not t or t[1] ~= "ok" then return nil end
        local list = {}
        for i = 2, #t do
            local id, state, name = t[i]:match("^(%d+)\t(%d)\t(.*)$")
            if id and state ~= "3" then
                list[#list + 1] = { id = math.tointeger(tonumber(id)), name = name ~= "" and name or id, state = tonumber(state) }
            end
        end
        table.sort(list, function(a, b) if a.state ~= b.state then return a.state > b.state end return a.name < b.name end)
        return list
    end

    function V.invited(id) return sentAt[id] ~= nil and os.time() - sentAt[id] < 60 end

    function V.invite(id)
        sentAt[id] = os.time()
        local f = io.open(CMD, "a")
        if f then f:write("invite " .. tostring(id) .. "\n"); f:close() end
        opts.run("invite", " -HostId " .. tostring(id))
        log("invites: invitation sent")
    end

    return V
end

-- The host's id when Steam started the game from an invitation, else nil.
function M.fromCommandLine()
    local function find(text)
        local id = type(text) == "string" and text:match("vbmp_join=(%d+)")
        return id and math.tointeger(tonumber(id)) or nil
    end
    local ok, id = pcall(function()
        local s = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):GetCommandLine()
        return find(type(s) == "string" and s or s:ToString())
    end)
    if ok and id then return id end
    ok, id = pcall(function()                       -- Steam can keep it off the command line (SteamCore.hpp: UApps)
        local apps = FindFirstOf("Apps")
        if not valid(apps) then return nil end
        local o = {}
        apps:GetLaunchCommandLine(o)
        local s = o.CommandLine
        return find(type(s) == "string" and s or s and s:ToString())
    end)
    return ok and id or nil
end

return M
