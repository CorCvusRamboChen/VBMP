-- VBMP: VOID/BREAKER multiplayer (Phase 2: players see each other move).
--
-- Modules: codec (wire format), transport (Steam P2P via the game's SteamCore plugin, or
-- in-process loopback), session (host/client/loopback roles), puppets (remote players).
-- Control: hotkeys below, or the VBTools inventory panel, which writes commands to
-- Saved\VBMP_cmd.txt and shows Saved\VBMP_status.txt (separate mods cannot share Lua state).
--   Ctrl+Shift+H  host           Ctrl+Shift+J  join a Steam friend who is hosting
--   Ctrl+Shift+L  leave          Ctrl+Shift+G  loopback test (yourself, 2 s late)
-- Optional Saved\VBMP.ini:  autostart=host|client|loopback   host=<SteamID64>   name=<display name>
--
-- Game facts (build 23764881): player CH_LimaCharacter_C (CapsuleComponent), controller
-- PC_LimaPlayerController_C (ReceiveTick, PlayerCameraManager, GetControlRotation).

local codec = require("codec")
local transport = require("transport")
local sessionLib = require("session")
local puppetLib = require("puppets")
local instance = require("instance")

local SAVED = (os.getenv("LOCALAPPDATA") or ".") .. "\\VOIDBREAKER\\Saved\\"
local MODS_LOG = SAVED .. "VB_mods.log"
local INI_FILE = SAVED .. "VBMP.ini"
local TICK_FN = "/Game/ProjectLima/Blueprints/Modes/PC_LimaPlayerController.PC_LimaPlayerController_C:ReceiveTick"
local NET_MS = 16
local LOOPBACK_DELAY = 2.0

-- Slot of this game process ("A" to "D", see instance.lua); nil until claimed. With one game
-- running it is "A", which also serves the legacy VBMP_cmd.txt / VBMP_status.txt used by the
-- VBTools panel.
local slot = nil

-- UE4SS.log is truncated on every launch; VB_mods.log keeps all VB mods' lines across restarts.
-- Over 2 MB it becomes VB_mods.old.log at the next start.
do
    local f = io.open(MODS_LOG, "rb")
    local size = f and f:seek("end") or 0
    if f then f:close() end
    if size > 2 * 1024 * 1024 then
        os.remove(SAVED .. "VB_mods.old.log")
        os.rename(MODS_LOG, SAVED .. "VB_mods.old.log")
    end
end
local function log(msg)
    local tag = slot and ("[VBMP " .. slot .. "] ") or "[VBMP] "
    print(tag .. msg .. "\n")
    local f = io.open(MODS_LOG, "a")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S"), " ", tag, msg, "\n"); f:close() end
end

-- type check first: a string once reached here and `o:IsValid()` blew up (self-test 2026-11-04)
local function valid(o) return type(o) == "userdata" and o:IsValid() end

---------------------------------------------------------------------------------------------
-- config

local function readIni()
    local cfg = {}
    local f = io.open(INI_FILE, "r")
    if not f then return cfg end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k then cfg[k] = v end
    end
    f:close()
    return cfg
end

local function setIni(key, value)
    local lines, done = {}, false
    local f = io.open(INI_FILE, "r")
    if f then
        for line in f:lines() do
            if line:match("^%s*([%w_]+)%s*=") == key then line, done = key .. "=" .. value, true end
            lines[#lines + 1] = line
        end
        f:close()
    end
    if not done then lines[#lines + 1] = key .. "=" .. value end
    f = io.open(INI_FILE, "w")
    if not f then return end
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
end

---------------------------------------------------------------------------------------------
-- time and local player

local statics, timeWorld = nil, nil
local function realTime()
    if not valid(statics) then statics = StaticFindObject("/Script/Engine.Default__GameplayStatics") end
    if not valid(timeWorld) then
        timeWorld = FindFirstOf("PC_LimaPlayerController_C")
        if not valid(timeWorld) then timeWorld = FindFirstOf("PC_LimaMainMenuController_C") end
    end
    if valid(statics) and valid(timeWorld) then
        local ok, t = pcall(function() return statics:GetRealTimeSeconds(timeWorld) end)
        if ok and type(t) == "number" then return t end
    end
    -- The main-menu controller of a level that was just left can still pass IsValid while the
    -- call fails; without this the net loop stalled forever (dual test 2026-11-05).
    timeWorld = nil
    return nil
end

-- Session clock. GetRealTimeSeconds counts from the CURRENT world's start, so it jumps back to
-- ~0 on every level change; after a reload the session's timers sat hundreds of seconds in the
-- negative and a client stopped sending (world-sync dual test 2026-11-05). Only forward steps
-- are accumulated.
local clock, lastRaw = 0, nil
local worldGen = 0           -- counts those jumps back: tells a reload of the same level apart
local function monoTime()
    local raw = realTime()
    if not raw then return nil end
    if lastRaw and raw > lastRaw then clock = clock + math.min(raw - lastRaw, 0.5) end
    if lastRaw and raw < lastRaw - 0.5 then worldGen = worldGen + 1 end
    lastRaw = raw
    return clock
end

local player, pc, halfHeight = nil, nil, 88

local aggroLib = require("aggro")

local function localState()
    -- Looked up every time through the current world's controller: a cached pawn/controller from
    -- the previous level can still pass IsValid after a level change (world-sync test 2026-11-05),
    -- and FindFirstOf("CH_LimaCharacter_C") may return an aggro stand-in.
    local p = aggroLib.localPlayer()
    if not valid(p) then return nil end
    if p ~= player then
        player = p
        pcall(function() halfHeight = player.CapsuleComponent:GetScaledCapsuleHalfHeight() end)
    end
    pc = aggroLib.localController()
    local loc = player:K2_GetActorLocation()
    local rot = player:K2_GetActorRotation()
    local pitch = 0
    if valid(pc) then
        -- nil controller: the backpack or the map is open, the controller turns another camera
        local ok, cr = pcall(function() return valid(player.Controller) and pc:GetControlRotation() or nil end)
        if ok and cr then pitch = cr.Pitch end
    end
    local level, world = nil, nil
    pcall(function()
        local w = player:GetWorld()
        if not valid(w) then return end         -- between two levels; GetFName on an empty object crashes the game
        level = w:GetFName():ToString()
        world = string.format("%s#%d@%x", level, worldGen, w:GetAddress())
    end)
    -- In this mod's Lua state `player.Health` came back as a function value (self-test
    -- 2026-11-04; the same read is a number from another mod's state), so use the game's own
    -- getter CH_LimaCharacter_C.GetPlayerHealth(out CurrentHealth, out MaxHealth) and accept
    -- numbers only.
    local hp, maxHp = nil, nil
    pcall(function()
        local o = {}
        player:GetPlayerHealth(o, o)
        if type(o.CurrentHealth) == "number" then hp = o.CurrentHealth end
        if type(o.MaxHealth) == "number" then maxHp = o.MaxHealth end
    end)
    return { x = loc.X, y = loc.Y, z = loc.Z, yaw = rot.Yaw, pitch = pitch, level = level, world = world, hp = hp, maxHp = maxHp }
end

---------------------------------------------------------------------------------------------
-- session lifecycle

local puppets = puppetLib.new(log)
-- Team HUD, toasts and inventory cursors (docs/ui-design.md). It runs its own 50 ms UI loop;
-- hud.frame() is deliberately NOT called from the ReceiveTick hook because its name tags
-- create widgets lazily, and creating objects inside that hook deadlocked the game thread.
local hud = require("hud")
hud.start({ log = log })
local enemies = require("enemies").new(log, hud)
local destruction = require("destruction").new(log)
local saveguard = require("saveguard").new(log)
local carryMsg = nil        -- shown on the main-menu panel
saveguard.onCarried = function(changed)
    if #changed == 0 then
        carryMsg = "上次联机：没有新的局外成长要带回"
    else
        carryMsg = "上次联机的局外成长已带回你的存档（" .. #changed .. " 项；原存档已备份）"
    end
    pcall(hud.notify, carryMsg, nil, 8)
end
local worldsync = require("worldsync").new(log)
local damagesync = require("damagesync").new(log)
local downed = require("downed").new(log, hud)
local timestop = require("timestop").new(log)
local interact = require("interact").new(log)
local storysync = require("storysync").new(log)
local coopfixes = require("coopfixes").new(log)
local regionsync = require("regionsync").new(log, hud, aggroLib.localPlayer)
local traversal = require("traversal").new(log)
-- Marks and phrases: middle mouse button, d-pad down (quick.lua).
local quickLib = require("quick")
local quick = quickLib.new(log)
hud.setWheel(quickLib.PHRASES, quick.wheel)
-- Items and credits between players (give.lua).
local give = require("give").new(log, hud, { localPlayer = aggroLib.localPlayer })
local mission = require("mission").new(log, { localPlayer = aggroLib.localPlayer })
-- Teammates' arms, gun and bullets. On the host the aggro stand-in is the avatar and is moved
-- every frame here instead of by aggro.lua.
local avatars = require("avatars").new(log, { localPlayer = aggroLib.localPlayer, aggro = enemies.aggro, showArms = readIni().teammate_arms == "1" })
enemies.aggro.externallyMoved = true
-- Logs swapped with the other player after a join (peerlogs.lua).
local peerlogs = require("peerlogs").new(log, SAVED)
-- The host's boss health bar replayed on clients (bossbar.lua).
local bossbar = require("bossbar").new(log, { playerController = aggroLib.localController })
-- Teammates' grenades and ability actors, copied without damage (abilities.lua).
local abilities = require("abilities").new(log)
damagesync.isCopyDamage = abilities.isCopyDamage
damagesync.isReplayedBoss = enemies.isReplayedBoss
damagesync.withShooter = enemies.withShooter
worldsync.onProblem = function(text) hud.notify(text, nil, 15) end
local session = nil
local lastNow = nil

---------------------------------------------------------------------------------------------
-- Steam helper process (steam/vbmp-steam.ps1). SteamCore's FSteamID cannot cross into Lua
-- (docs/networking.md), so a separate process loads the game's steam_api64.dll, uses real
-- SteamIDs for P2P, and swaps frames with us through the link files. It exits when
-- VBMP_steam_session.txt no longer holds its "<role> <token>" or the game exits.

local STEAM_SESSION = SAVED .. "VBMP_steam_session.txt"
local STEAM_STATUS = SAVED .. "VBMP_steam_status.txt"
local steamHelper = nil      -- { role, token, state, detail, peers, traffic }

local function helperScript()
    local candidates = {}
    local src = (debug.getinfo(1, "S") or {}).source or ""
    if src:sub(1, 1) == "@" then
        local d = src:sub(2):match("^(.*)[\\/]Scripts[\\/][^\\/]+$")
        if d then table.insert(candidates, d .. "\\steam\\vbmp-steam.ps1") end
    end
    table.insert(candidates, "ue4ss\\Mods\\VBMP\\steam\\vbmp-steam.ps1")
    table.insert(candidates, "Mods\\VBMP\\steam\\vbmp-steam.ps1")
    for _, c in ipairs(candidates) do
        local f = io.open(c, "r")
        if f then f:close(); return c end
    end
    return nil
end

local function stopSteamHelper()
    if steamHelper then
        os.remove(STEAM_SESSION)
        log("steam helper asked to stop")
        steamHelper = nil
    end
end

-- The helper runs as Steam app 480 (vbmp-steam.ps1 -AppId default) to stay apart from the game
-- process; VBMP.ini steam_appid=<id> overrides it (both players must use the same value).
local function steamAppIdArg()
    local id = math.tointeger(tonumber(readIni().steam_appid or ""))
    return id and (" -AppId " .. id) or ""
end

-- The other roles of the script: list, watch, invite.
local function runHelper(role, extra)
    local script = helperScript()
    if not script then return false end
    os.execute(string.format(
        'start "VBMP Steam %s" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" -Role %s -Dir "%s"%s%s',
        role, script, role, (SAVED:gsub("\\$", "")), extra or "", steamAppIdArg()))
    return true
end

local function startSteamHelper(role, dir, hostId)
    local script = helperScript()
    if not script then return false, "找不到 steam\\vbmp-steam.ps1（重新安装 VBMP）" end
    local token = tostring(os.time()) .. tostring(math.random(1000, 9999))
    local f = io.open(STEAM_SESSION, "w")
    if not f then return false, "写不了 " .. STEAM_SESSION end
    f:write(role .. " " .. token)
    f:close()
    os.remove(STEAM_STATUS)
    local cmd = string.format(
        'start "VBMP Steam" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" -Role %s -Token %s -Dir "%s"%s%s',
        script, role, token, (dir:gsub("\\$", "")), hostId and (" -HostId " .. tostring(hostId)) or "", steamAppIdArg())
    os.execute(cmd)
    steamHelper = { role = role, token = token, state = "starting", detail = "正在启动 Steam 联机" }
    log("steam helper started: " .. role .. " (" .. script .. ")")
    return true
end

-- Auto update (steam/vbmp-update.ps1): once per game start, in the background; new files take
-- effect at the next start. Off with VBMP.ini autoupdate=0; skipped for builds without
-- Mods\VBMP\version.txt (development deploys).
local UPDATE_STATUS = SAVED .. "VBMP_update_status.txt"
local updateInfo = { state = "idle" }

local function installedVersion()
    local script = helperScript()
    if not script then return nil end
    local f = io.open((script:gsub("[\\/]steam[\\/]vbmp%-steam%.ps1$", "\\version.txt")), "r")
    if not f then return nil end
    local v = (f:read("a") or ""):match("[%w%.%-]+")
    f:close()
    return v
end

-- Steam build id of the installed game (appmanifest_2615540.acf, five folders above Win64).
local gameBuildId = nil
local function gameBuild()
    if gameBuildId then return gameBuildId end
    gameBuildId = ""
    local script = helperScript()
    local base = script and script:match("^(.*)[\\/]ue4ss[\\/]Mods[\\/]")
    for _, d in ipairs({ base or "", "." }) do
        local f = d ~= "" and io.open(d .. "\\..\\..\\..\\..\\..\\appmanifest_2615540.acf", "r")
        if f then
            gameBuildId = (f:read("a") or ""):match('"buildid"%s+"(%d+)"') or ""
            f:close()
            if gameBuildId ~= "" then break end
        end
    end
    return gameBuildId
end

local function startUpdateCheck()
    if readIni().autoupdate == "0" then updateInfo = { state = "off" }; return end
    local script = helperScript()
    if not script then return end
    local upd = script:gsub("vbmp%-steam%.ps1$", "vbmp-update.ps1")
    os.remove(UPDATE_STATUS)
    os.execute(string.format(
        'start "VBMP update" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" -Dir "%s"',
        upd, (SAVED:gsub("\\$", ""))))
    updateInfo = { state = "checking" }
    log("update check started")
end

local function pollUpdate()
    if updateInfo.state ~= "checking" and updateInfo.state ~= "downloading" then return end
    local f = io.open(UPDATE_STATUS, "r")
    if not f then return end
    local st = {}
    for line in f:lines() do
        local k, v = line:match("^(%w+)=(.*)$")
        if k then st[k] = v end
    end
    f:close()
    if not st.state or st.state == updateInfo.state then return end
    updateInfo = st
    log("update: " .. st.state .. " " .. tostring(st.detail))
    if st.state == "updated" then pcall(hud.notify, "VBMP " .. tostring(st.detail), nil, 15) end
end

-- Friends hosting VBMP, for the main-menu panel: a short-lived helper ("-Role list") writes
-- Saved\VBMP_steam_hosts.txt.
local STEAM_HOSTS = SAVED .. "VBMP_steam_hosts.txt"
local friendList = { state = "idle", hosts = {}, playing = {} }

local function refreshFriends()
    os.remove(STEAM_HOSTS)
    if not runHelper("list") then friendList = { state = "error", error = "找不到 steam\\vbmp-steam.ps1", hosts = {}, playing = {} }; return end
    friendList = { state = "loading", at = os.time(), hosts = {}, playing = {} }
end

-- Friends who host and invitations, while we are in the main menu (invites.lua).
local invitesLib = require("invites")
local invites = invitesLib.new(log, {
    saved = SAVED, run = runHelper,
    enabled = function() return readIni().invites ~= "0" and readIni().transport ~= "bridge" end,
    idle = function() return session == nil and (slot == nil or slot == "A") and require("saveguard").inMenu() end,
})

local function friendsNow()
    if invites.hosts then return { state = "ok", hosts = invites.hosts, playing = invites.playing } end
    if friendList.state == "loading" then
        local f = io.open(STEAM_HOSTS, "r")
        if f then
            local first = f:read("l") or ""
            local hosts, playing = {}, {}
            for line in f:lines() do
                local kind, id, name = line:match("^(%a+)\t(%d+)\t(.*)$")
                local entry = id and { id = math.tointeger(tonumber(id)), name = name ~= "" and name or id }
                if entry and kind == "host" then table.insert(hosts, entry)
                elseif entry and kind == "playing" then table.insert(playing, entry) end
            end
            f:close()
            if first == "ok" then
                friendList = { state = "ok", hosts = hosts, playing = playing }
            else
                friendList = { state = "error", error = (first:match("^error\t(.*)$") or "读取失败"), hosts = {}, playing = {} }
            end
        elseif os.time() - friendList.at > 25 then
            friendList = { state = "error", error = "读取好友列表超时（Steam 开着吗？）", hosts = {}, playing = {} }
        end
    end
    return friendList
end

-- Read the helper's status file; toast when its state changes.
local function pollSteamHelper()
    if not steamHelper then return end
    local f = io.open(STEAM_STATUS, "r")
    if not f then return end
    local st = { peers = {} }
    for line in f:lines() do
        local k, v = line:match("^(%w+)=(.*)$")
        if k == "peer" then table.insert(st.peers, v) elseif k then st[k] = v end
    end
    f:close()
    if st.state and st.state ~= steamHelper.state then
        log("steam helper: " .. st.state .. " - " .. tostring(st.detail))
        pcall(hud.notify, "Steam：" .. tostring(st.detail))
    end
    steamHelper.state = st.state or steamHelper.state
    steamHelper.detail = st.detail or steamHelper.detail
    steamHelper.traffic = st.traffic
end

local function stopSession()
    pcall(coopfixes.setActive, false)
    if session then
        if session.mode == "client" then pcall(saveguard.clientStopped) end
        pcall(session.stop)
        log("session stopped")
    end
    stopSteamHelper()              -- after our BYE is in the link file
    session = nil
    pcall(quick.clear)
    puppets.clear()
end

-- Insurance before any online session (backups.lua keeps the newest 20, restorable from the
-- main-menu panel).
local backups = require("backups")
local function backupSave(mode) backups.make(mode, log) end

-- via: "steam" (default: two PCs over Steam P2P through the helper process above),
--      "bridge" (two PCs, link files piped over TCP by tools/dist/vbmp-bridge.ps1; VBMP.ini
--      transport=bridge), "localfile" (two game processes on this PC, by instance slot) or
--      "steamlua" (SteamCore from Lua: does not work, see transport.lua).
--      steam and bridge share the link files: host writes A->B, client B->A.
-- steamHost: SteamID64 of the friend to join (main-menu list); nil = VBMP.ini host= or search.
local function startSession(mode, hostId, via, steamHost)
    stopSession()
    invites.stop()
    -- Backups and the client's save protection start only once the join really happened
    -- (onConnected / onPeerJoined below; user request 2026-11-13: a failed join used to back up
    -- and switch the save slot every time). The client is in the main menu or its own world
    -- until WELCOME, and the host save that it loads follows WELCOME.
    local backedUp = false
    local tr
    if mode == "loopback" then
        tr = transport.loopback(log, LOOPBACK_DELAY)
    elseif via == "localfile" then
        if not slot then log("localfile: no instance slot yet"); return end
        tr = transport.localfile(log, slot)
        if mode == "client" then hostId = tr.peerId end
    elseif via == "bridge" or via == "steam" then
        -- A second game process on the same PC (bridge test) keeps its link files apart.
        local dir = (slot and slot ~= "A") and (SAVED .. "VBMP_" .. slot .. "\\") or SAVED
        tr = transport.localfile(log, mode == "host" and "A" or "B", dir)
        if mode == "client" then hostId = tr.peerId end
        log(via .. " transport: " .. mode .. " via link files in " .. dir)
    else
        tr = transport.steam(log)
    end
    local ok, err = tr.init()
    if ok and via == "steam" then
        local cfgHost = readIni().host
        ok, err = startSteamHelper(mode, (slot and slot ~= "A") and (SAVED .. "VBMP_" .. slot .. "\\") or SAVED,
            steamHost or (cfgHost and math.tointeger(tonumber(cfgHost))) or nil)
    end
    if not ok then
        log("transport init failed: " .. tostring(err))
        session = { state = "failed", describe = function() return { "联机启动失败：" .. tostring(err) } end,
            update = function() end, stop = function() end }
        return
    end
    local cfg = readIni()
    -- co-op enemy scaling (enemies.lua), host only; VBMP.ini enemy_health= / enemy_count=
    enemies.scaling = {
        health = tonumber(cfg.enemy_health) or 1.5,
        count = tonumber(cfg.enemy_count) or 1.5,
    }
    session = sessionLib.new({
        log = log, transport = tr, puppets = puppets, hud = hud, mode = mode,
        enemies = (mode ~= "loopback") and enemies or nil,
        destruction = (mode ~= "loopback") and destruction or nil,
        worldsync = (mode ~= "loopback") and worldsync or nil,
        damagesync = (mode ~= "loopback") and damagesync or nil,
        downed = (mode ~= "loopback") and downed or nil,
        timestop = (mode ~= "loopback") and timestop or nil,
        interact = (mode ~= "loopback") and interact or nil,
        storysync = (mode ~= "loopback") and storysync or nil,
        regionsync = (mode ~= "loopback") and regionsync or nil,
        traversal = (mode ~= "loopback") and traversal or nil,
        mission = (mode ~= "loopback") and mission or nil,
        avatars = (mode ~= "loopback") and avatars or nil,
        peerlogs = (mode ~= "loopback") and peerlogs or nil,
        bossbar = (mode ~= "loopback") and bossbar or nil,
        abilities = (mode ~= "loopback") and abilities or nil,
        give = (mode ~= "loopback") and give or nil,
        hostId = hostId or (cfg.host and math.tointeger(tonumber(cfg.host))) or nil,
        name = cfg.name,
        -- Steam: finding the host's presence and NAT traversal take longer than a file link
        helloGiveUp = (via == "steam") and 90 or nil,
        onConnected = function()
            -- client: before anything can save, it must never write its real save (saveguard.lua)
            if mode == "client" then
                pcall(backupSave, mode)
                saveguard.clientStarted()
            end
        end,
        gameInfo = function() return gameBuild(), installedVersion() or "" end,
        onPeerJoined = function()
            if mode == "host" and not backedUp then backedUp = true; pcall(backupSave, mode) end
        end,
    })
    session.via = via
    session.start(monoTime() or 0)
    if mode ~= "loopback" then pcall(coopfixes.setActive, true) end
end

local function command(cmd)
    log("command: " .. cmd)
    local via = (readIni().transport == "bridge") and "bridge" or "steam"
    if cmd == "host" then startSession("host", nil, via)
    elseif cmd == "join" then startSession("client", nil, via)
    elseif cmd == "bridgehost" then startSession("host", nil, "bridge")
    elseif cmd == "bridgejoin" then startSession("client", nil, "bridge")
    elseif cmd == "loopback" then startSession("loopback")
    elseif cmd == "lanhost" then startSession("host", nil, "localfile")
    elseif cmd == "lanjoin" then startSession("client", nil, "localfile")
    elseif cmd == "leave" then stopSession()
    elseif cmd == "hud" then hud.toggle()
    elseif cmd == "mark" then quick.press()
    elseif cmd:match("^say%d$") then quick.speak(tonumber(cmd:sub(4)))
    elseif cmd:match("^wheel%d$") then quick.show(tonumber(cmd:sub(6)))
    elseif cmd == "revivehold" then downed.forceHold = not downed.forceHold; log("revivehold " .. tostring(downed.forceHold))
    else log("unknown command " .. cmd) end
end

---------------------------------------------------------------------------------------------
-- co-op screen in the main menu and the pause menu (menu.lua)

local saveguardLib = require("saveguard")
local CONTINUE_FN = "BndEvt__WBP_PlayMenu_BTN_Continue_K2Node_ComponentBoundEvent_4_CommonButtonBaseClicked__DelegateSignature"
local pendingHostUntil = nil      -- [开房] in the main menu: host as soon as the level is up
local pendingContinue = false

-- [开房] in the main menu: press Continue as soon as the menu is the screen on top (gameui.lua),
-- then host once the level is up.
local function pressContinue()
    local menu = require("gameui").playMenu()
    if not menu then return end
    pendingContinue = false
    menu[CONTINUE_FN](menu, menu.BTN_Continue)
    log("menu: Continue pressed, hosting when loaded")
end

local menu = require("menu")
local menuApi
menuApi = {
    log = log,
    inMenu = saveguardLib.inMenu,
    -- nil without a session; detail = what is going on while it is not simply up
    team = function()
        if not session then return nil end
        local t = session.team()
        t.failed = t.state == "failed" or t.state == "stopped"
        if t.failed then
            t.detail = t.error or (steamHelper and steamHelper.state == "error" and steamHelper.detail) or nil
        elseif session.mode == "client" and worldsync.busy() then
            t.detail = ({ menu = "正在回到主菜单，准备进入房主的世界…", continue = "正在进入房主的世界…",
                loading = "正在进入房主的世界…" })[worldsync.phase or ""] or "正在接收房主的世界…"
        elseif t.state ~= "connected" and #t.members < 2 and steamHelper and steamHelper.detail then
            t.detail = tostring(steamHelper.detail)
        end
        return t
    end,
    host = function() command("host") end,
    leave = function() stopSession() end,
    hostAfterContinue = function()
        pendingHostUntil, pendingContinue = os.time() + 180, true
    end,
    join = function(steamId)
        local via = (readIni().transport == "bridge") and "bridge" or "steam"
        startSession("client", nil, via, steamId)
    end,
    -- Inviting works over Steam only, and only the host has a room.
    canInvite = function() return session ~= nil and session.mode == "host" and session.via == "steam" end,
    inviteList = invites.friends,
    invited = invites.invited,
    invite = invites.invite,
    invitesOn = function() return readIni().invites ~= "0" end,
    setInvites = function(on)
        setIni("invites", on and "1" or "0")
        if not on then invites.stop() end
    end,
    give = give,
    friends = friendsNow,
    refreshFriends = refreshFriends,
    backups = function() return backups.list() end,
    restore = function(file)
        local ok, err = backups.restore(file, log)
        if ok then
            local gi = FindFirstOf("GI_LimaGameInstance_C")
            if valid(gi) then
                gi.SlotName = "LimaSaveGame"
                pcall(function() gi:LoadGameData(false) end)
            end
        end
        return ok, err
    end,
    carryMessage = function() return carryMsg end,
    version = function() return installedVersion(), updateInfo end,
    -- [打包日志]: steam/vbmp-logs.ps1 zips the logs to the desktop (Saved\VBMP_logs_export.txt)
    exportLogs = function()
        local script = helperScript()
        if not script then error("找不到 steam\\vbmp-steam.ps1（重新安装 VBMP）") end
        os.remove(SAVED .. "VBMP_logs_export.txt")
        os.execute(string.format(
            'start "VBMP logs" /min powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" -Dir "%s"',
            (script:gsub("vbmp%-steam%.ps1$", "vbmp-logs.ps1")), (SAVED:gsub("\\$", ""))))
        log("logs export started")
    end,
    exportResult = function()
        local f = io.open(SAVED .. "VBMP_logs_export.txt", "r")
        if not f then return nil end
        local t = f:read("a") or ""
        f:close()
        local ok = t:match("ok=([^\n]+)")
        if ok then return true, ok end
        local err = t:match("error=([^\n]*)")
        if err then return false, err end
        return nil
    end,
}
menu.start(menuApi)

-- A friend's room is new, or a friend invited us; and the game started from a Steam invitation.
local function onFriendHosts(friend, invited)
    if invited and menu.invited(friend) then return end
    hud.notify(friend.name .. (invited and " 邀请你一起玩" or " 开房了") .. "，点「联机 → 加入好友」就能加入", nil, 10)
end
local joinAtStart = invitesLib.fromCommandLine()
if joinAtStart then log("started from a Steam invitation") end
local function invitesStep()
    invites.tick(1, onFriendHosts)
    if not joinAtStart or not saveguardLib.inMenu() then return end
    local ui = require("gameui")
    if ui.className(ui.activeScreen()) ~= "WBP_LimaMainMenu_C" then return end      -- still starting
    local id = joinAtStart
    joinAtStart = nil
    if session then return end
    menuApi.join(id)
    menu.open("team")
end

-- Test commands (VBMP_cmd.txt) that take the same paths as the panel's buttons.
local function menuCommand(cmd)
    if cmd == "menuhost" then menuApi.hostAfterContinue(); return true end
    if cmd == "restore1" then
        local b = backups.list()[1]
        if b then log("restore1: " .. tostring(menuApi.restore(b.file)) .. " " .. b.file) end
        return true
    end
    return false
end

---------------------------------------------------------------------------------------------
-- loops

local statusTimer, cmdTimer, slotTimer = 0, 0, 2

-- Per-slot files (VBMP_status_A.txt, VBMP_cmd_B.txt, ...); slot A also keeps the legacy names.
local function slotFiles(base, ext)
    local names = {}
    if slot then table.insert(names, SAVED .. base .. "_" .. slot .. ext) end
    if slot == nil or slot == "A" then table.insert(names, SAVED .. base .. ext) end
    return names
end

local function writeStatus()
    local lines = session and session.describe() or { "未联机" }
    if steamHelper then
        table.insert(lines, "Steam：" .. tostring(steamHelper.detail))
        if steamHelper.traffic then table.insert(lines, "  " .. steamHelper.traffic) end
    end
    if slot then table.insert(lines, 1, "实例：" .. slot) end
    local text = ""
    for _, l in ipairs(lines) do text = text .. l .. "\n" end
    for _, path in ipairs(slotFiles("VBMP_status", ".txt")) do
        local f = io.open(path, "w")
        if f then f:write(text); f:close() end
    end
end

local function readCommand()
    for _, path in ipairs(slotFiles("VBMP_cmd", ".txt")) do
        local f = io.open(path, "r")
        if f then
            local cmd = (f:read("l") or ""):match("^%s*(%w+)")
            f:close()
            os.remove(path)
            if cmd and not menuCommand(cmd) then command(cmd) end
        end
    end
end

local function netStep()
    local now = monoTime()
    if not now then return end
    local dt = lastNow and math.min(now - lastNow, 0.5) or 0
    lastNow = now

    cmdTimer = cmdTimer + dt
    if cmdTimer >= 0.25 then
        cmdTimer = 0
        readCommand()
        if pendingHostUntil then
            if os.time() > pendingHostUntil then
                pendingHostUntil, pendingContinue = nil, false
                log("menu: gave up waiting for the level to host")
            elseif not saveguardLib.inMenu() and valid(aggroLib.localPlayer()) then
                pendingHostUntil = nil
                command("host")
            end
        end
    end

    if session then
        session.update(now, dt, localState())
        if session.mode == "client" and session.hostGone then
            log("host left (" .. tostring(session.hostGone) .. ") - ending the client session")
            stopSession()
            pcall(hud.notify, "房主已离开联机。回到主菜单就会回到你自己的存档，这次的局外收获会带回。", nil, 12)
            return
        end
        if valid(player) then puppets.spawnPending({ now = now, world = player:GetWorld() }) end
        pcall(puppets.animateAll, now)
        pcall(quick.tick, dt, pc, player, {
            mark = function(x, y, z, kind)
                session.broadcast("MARK", true, x, y, z, kind)
                hud.addMark("me", x, y, z, kind)
            end,
            say = function(n) session.broadcast("SAY", true, n); hud.say("me", n) end,
        })
        if session.mode ~= "loopback" and avatars.role then
            local ok, err = pcall(avatars.tick, dt, { world = valid(player) and player:GetWorld() or nil, puppets = puppets },
                function(path) session.broadcast("PLAYER_GEAR", true, path) end,
                function(x, y, z, yaw, pitch) session.broadcast("PLAYER_FIRE", false, x, y, z, yaw, pitch) end)
            if not ok then log("avatars tick failed: " .. tostring(err)) end
        end
        if session.mode ~= "loopback" and abilities.role then
            local ok, err = pcall(abilities.tick, valid(player) and player:GetWorld() or nil,
                function(...) session.broadcast("ABILITY", true, ...) end)
            if not ok then log("abilities tick failed: " .. tostring(err)) end
        end
        if enemies.role == "client" then
            local ok, err = pcall(enemies.clientTick, valid(player) and player:GetWorld() or nil)
            if not ok then log("enemies client tick failed: " .. tostring(err)) end
        end
    end

    statusTimer = statusTimer + dt
    if statusTimer >= 1 then statusTimer = 0; pcall(pollSteamHelper); writeStatus() end
end

local function renderStep()
    if not session then return end
    local now = monoTime()
    if not now or not valid(player) then return end
    local cameraYaw = nil
    if valid(pc) then
        quick.frame(pc, now)
        pcall(function() cameraYaw = pc.PlayerCameraManager:GetCameraRotation().Yaw end)
    end
    local level = nil
    pcall(function()
        local w = player:GetWorld()
        if valid(w) then level = w:GetFName():ToString() end
    end)
    local me = nil
    pcall(function() me = player:K2_GetActorLocation() end)
    puppets.tick({ now = now, level = level, halfHeight = halfHeight, cameraYaw = cameraYaw, me = me })
    if avatars.role then avatars.frame(puppets) end
    if enemies.role == "client" then enemies.clientRender(now) end
    -- Data only (no widget creation) - safe inside the tick hook.
    for id, p in pairs(puppets.peers) do
        if valid(p.actor) and not p.actor.bHidden then
            local l = p.nameAt or p.actor:K2_GetActorLocation()
            hud.setTeammateWorldPos(id, l.X, l.Y, l.Z)
        else
            hud.setTeammateWorldPos(id, nil)
        end
    end
end

-- First 5 errors per label, then one line a minute with the count (it used to go silent after 10
-- in total, so a loop that started failing late in a run left no trace).
local errors = {}
local function guarded(label, fn)
    local ok, err = pcall(fn)
    if not ok then
        local e = errors[label] or { n = 0, at = 0 }
        errors[label] = e
        e.n = e.n + 1
        if e.n <= 5 or os.time() - e.at >= 60 then
            e.at = os.time()
            log(string.format("%s error (%d so far): %s", label, e.n, tostring(err)))
        end
    end
end

-- All loops run ON THE GAME THREAD (LoopInGameThreadWithDelay). The first versions used
-- LoopAsync, which runs Lua on a worker thread while hooks run Lua in the same state on the
-- game thread; that data race corrupted values (numbers turning into strings/functions) and
-- crashed the game (self-test 2026-11-04).
LoopInGameThreadWithDelay(NET_MS, function() guarded("net", netStep) end)

-- Save guard on its own loop: the net loop pauses while levels change, and the slot must be
-- switched back as soon as the main menu shows (before the player can press Continue).
LoopInGameThreadWithDelay(250, function() guarded("saveguard", saveguard.tick) end)
-- World sync drives a client through menu -> Continue; it must keep running while levels load.
LoopInGameThreadWithDelay(100, function()
    guarded("worldsync", function() worldsync.tick(0.1) end)
    if pendingContinue then guarded("continue", pressContinue) end
end)
-- Auto update: check once, 5 s after the mod loads; read the result every second.
ExecuteInGameThreadWithDelay(5000, function() guarded("update", startUpdateCheck) end)
LoopInGameThreadWithDelay(1000, function() guarded("update", pollUpdate) end)
LoopInGameThreadWithDelay(1000, function() guarded("invites", invitesStep) end)
-- Traversal terrain swaps must also run while the client is loading the host's world.
LoopInGameThreadWithDelay(500, function() guarded("traversal", function() traversal.tick(0.5) end) end)

-- Slot claim runs on its own: netStep needs the gameplay controller, but a second instance
-- sitting in the main menu must already be addressable (self-test 2026-11-04).
LoopInGameThreadWithDelay(2000, function()
    local ok, s = pcall(instance.claim)
    if ok and s and s ~= slot then slot = s; saveguardLib.useInstance(s); log("this game process is instance " .. s) end
end)

local hookLoop
hookLoop = LoopInGameThreadWithDelay(2000, function()
    if pcall(function() RegisterHook(TICK_FN, function() guarded("render", renderStep) end) end) then
        log("hooked " .. TICK_FN)
        CancelDelayedAction(hookLoop)
    end
end)

local CS = { ModifierKey.CONTROL, ModifierKey.SHIFT }
RegisterKeyBindAsync(Key.H, CS, function() ExecuteInGameThread(function() command("host") end) end)
RegisterKeyBindAsync(Key.J, CS, function() ExecuteInGameThread(function() command("join") end) end)
RegisterKeyBindAsync(Key.L, CS, function() ExecuteInGameThread(function() command("leave") end) end)
RegisterKeyBindAsync(Key.G, CS, function() ExecuteInGameThread(function() command("loopback") end) end)
RegisterKeyBindAsync(Key.U, CS, function() ExecuteInGameThread(function() hud.toggle() end) end)

---------------------------------------------------------------------------------------------
-- self-test: codec round trip for every message type (runs once at load, no game needed)

local function selfTest()
    local T = codec.T
    local cases = {
        { T.HELLO, 1, "测试 Player" },
        { T.WELCOME, "Host", 3 },
        { T.REJECT, "why" },
        { T.STATE, 12.5, 100.25, -37754.5, 3645.75, 179.5, -10.25, 3 },
        { T.LEVEL, "LV_P_MainLevel_B05" },
        { T.PING, 1.5 },
        { T.PONG, 1.5 },
        { T.BYE },
        { T.PLAYER_HP, 75.5, 100, 1 },
        { T.CURSOR, 32768, 12345, 3, 0, 7 },
        { T.DRAG_ITEM, "冰冻弹" },
        { T.ENEMY_SPAWN, 7, "/Game/ProjectLima/Blueprints/Characters/Enemies/CH_AI_Grunt.CH_AI_Grunt_C", 1.5, -2.5, 300.25, 90 },
        { T.ENEMY_STATE, 7, 1.5, -2.5, 300.25, -45.5, 35.5, 70 },
        { T.ENEMY_DESPAWN, 7 },
        { T.ENEMY_DEATH, 7, 0 },
        { T.ENEMY_HIT, 7, 12.5, "/Game/ProjectLima/Blueprints/Damage/DamageType_Normal.DamageType_Normal_C", 0.5, -0.25, 0, "head" },
        { T.ENEMY_SHOT, 7, 100.5, -2.25, 300, 1.5, -3.25, 0 },
        { T.WORLD_SAVE, 3, 200588, 30000, "GVAS\0\1\2" },
        { T.DST_HIT, "BP_DST_M25_4x4_Floor_C_UAID_X", 1.5, -2.5, 3.5, 50, "/Game/D.D_C", 0, 0, -1 },
        { T.RADIAL, 1, 10.5, 20.5, 30.5, 25, 20, 50, 225, 0, 0, 3, "/Game/E.E_C" },
        { T.REVIVE, 76561197960265730 },
        { T.TIMESTOP, 3.5 },
        { T.INTERACT, "BP_PuzzleLever_C", 1.5, 2.5, 3.5, 1 },
        { T.STORY, "BP_SequenceContainer_C", -18, -5375, 1623, 1 },
        { T.REGION, "BP_Scenario_Boss_C", -429.5, -217671, 5890, -426, -217306, 5423 },
        { T.TRAV, -880, -203856, 5739, "/Game/ProjectLima/Levels/TransitionRegions/B05/LV_TRS_B05_01" },
        { T.MISSION, "BP_Stronghold_Frozen_C", 33063, -79837, 5219, 2 },
        { T.PLAYER_GEAR, "/Game/ProjectLima/Blueprints/Data/Weapons/DA_Weapon_SMG.DA_Weapon_SMG" },
        { T.PLAYER_FIRE, -900.5, -199280.25, 5900, 270.5, -3.25 },
        { T.LOG_REQ, 1 },
        { T.BOSS_BAR, 1, 52000, 52000, 0, 0, "Boss", 2, 3 },
        { T.ABILITY, "ImpactGrenade", -919.5, -199294.25, 5877, 0, 21.25, 0, 2702.5, 0, 1054.75 },
        { T.LOG_CHUNK, "steam", 70000, 30000, "12:00:01  Steam 已初始化\n" },
        { T.PLAYER_HIT, 20 },
        { T.RESYNC, "LV_P_MainLevel_B04" },
        { T.ENEMY_ANIM, 7, 1, 1.25, 0.5, "/Game/ProjectLima/Anim/AM_Mutt_Attack_Primary_Start.AM_Mutt_Attack_Primary_Start", "None" },
        { T.GAME_INFO, "26948067", "0.14.0" },
        { T.ROSTER, "3\t45\tPlayer" },
        { T.SAY, 2 },
        { T.GIVE, 3, 7, 0, 1, "/Game/X/DA_W_Orb-E.DA_W_Orb-E" },
        { T.GIVE_REPLY, 2, 7, 1 },
        { T.REJOIN },
        { T.REVIVING, 76561197960265730, 45 },
        { T.MARK, -920.5, -199300.25, 5870.5, 1 },
        { T.DST_BREAK, "BP_DST_M25_4x4_Floor_C_UAID_D8BBC116F90D4F7102_c290eee8a16c5ac0_1466998180", -1192.5, -196694.5, 7165.75 },
    }
    local sender = 76561197960265729
    local fails = 0
    for _, c in ipairs(cases) do
        local kind = c[1]
        local bytes = codec.encode(kind, sender, table.unpack(c, 2))
        local got = { codec.decode(bytes) }
        local ok = got[1] == kind and got[2] == sender
        for i = 2, #c do
            local want, have = c[i], got[i + 1]
            if type(want) == "number" then ok = ok and type(have) == "number" and math.abs(want - have) < 0.01
            else ok = ok and want == have end
        end
        if not ok then
            fails = fails + 1
            log("selftest FAIL " .. codec.NAMES[kind] .. ": " .. table.concat((function()
                local s = {}
                for i, v in ipairs(got) do s[i] = tostring(v) end
                return s
            end)(), ", "))
        end
    end
    log(string.format("selftest: codec %d/%d ok", #cases - fails, #cases))
end

pcall(selfTest)
writeStatus()

local cfg = readIni()
if cfg.autostart and cfg.autostart ~= "" and cfg.autostart ~= "off" then
    log("autostart " .. cfg.autostart .. " in 15 s")
    ExecuteInGameThreadWithDelay(15000, function()
        command(cfg.autostart == "client" and "join" or cfg.autostart)
    end)
end

log("Phase 2 loaded - Ctrl+Shift+H host, J join, L leave, G loopback test")
