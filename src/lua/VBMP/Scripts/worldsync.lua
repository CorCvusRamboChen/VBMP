-- World sync v1 (Phase 3.7): a joining client plays in the host's world by loading the host's save.
--
-- Evidence (self-test 2026-11-05, build 23764881; research/phase3-07-worldsync.md):
--   * The generated world is a function of the save: Continue twice on one save gave the same
--     sublevels at the same spots (GenerateWorld runs on load, AssignScenarios does not), and two
--     processes on one save had identical destructible names/locations.
--   * GI_LimaGameInstance_C.SlotName picks the slot; at the main menu, SlotName = X,
--     LoadGameData(false), then the Continue button loads world X.
--
-- Host: on a client's HELLO it saves (GI.MasterSave, SaveGameData(false)) and sends that slot file in
-- WORLD_SAVE chunks. Client: writes the bytes to the client slot (VBMP_client.sav - saveguard.lua
-- keeps the client on that slot), goes to the main menu and presses Continue.
-- v2: the client keeps its own character (weapons, mods, inventory, upgrades, currency): only the
-- layout properties below are taken from the host's save and spliced into the client's own
-- VBMP_client.sav (gvas.lua, whole top-level properties). Its real save is never touched.

local M = {}

local SAVES = (os.getenv("LOCALAPPDATA") or ".") .. "\\VOIDBREAKER\\Saved\\SaveGames\\"
local guard = require("saveguard")
local CHUNK = 30000          -- localfile frames are "<s2" (max 65535 bytes)
local MENU = "/Game/ProjectLima/Levels/Menu/LV_LimaMainMenu"
local CONTINUE = "BndEvt__WBP_PlayMenu_BTN_Continue_K2Node_ComponentBoundEvent_4_CommonButtonBaseClicked__DelegateSignature"
local STEP_TIMEOUT = 90
local SAVE_WAIT = 2.0        -- s to wait for the game to write its save file
local SETTLED = 20           -- s in a level after which the host's state can be saved in any case
local READY_WAIT = 40        -- s to wait for that before the last save is sent as it is

local gvas = require("gvas")

-- Top-level BP_SaveGame_Lima_C properties that describe the world/run rather than the player
-- (names from the CXX dump BP_SaveGame_Lima.hpp). Everything else stays the client's own.
local LAYOUT = {}
for n in ([[Level CurrentBiome CurrentDifficultyTier CurrentMusicTier CurrentBiomeTier OverallTier PlayerStartTag
CurrentSavedLevel DestroyedActors SwitchedActors RunActors LastScenarioClear DisabledRunActors ExcludedLevels
ObjectSaveData DisabledRunIDActors CurrentMission IsInActiveRun? HasSavedRunProgress? HasPopulatedWorld?
HasInitiatedRun? HasEnteredABiome? SwitchedZone01? SwitchedZone02? StoryAct CurrentLoops CurrentSubLoops
LastTeleportedFrom LatestClearedGate LatestCollectedChip DesiredDeathStartTag HasCompletedZone01? HasCompletedZone02?
HasCompletedZone03? HasCompletedZone04? HasCompletedZone05? HasCompletedZone06? HasCompletedZone03b?
HasCompletedZone03c? DefeatedBoss01? Boss01CodeCombination MainDifficultySetting ChaosRating DIFF_SilentNight?
DIFF_CreditSuspension? DIFF_Inflation? DIFF_Frenzy? DIFF_AnomalySpike? DIFF_AnomalyFault? DIFF_UnluckyDay?
DIFF_ApexSurge? DIFF_EliteSurge? DIFF_StackThrottle? DIFF_RepeaterCap? DIFF_DeathLock? DIFF_Reinforcements?
DIFF_Vulnerable? DIFF_Lifeline? DIFF_SlimPickings? DIFF_Empowered? DIFF_FastRecovery?]]):gmatch("%S+") do
    LAYOUT[n] = true
end

-- v3 (user decision 2026-11-13): on the FIRST load of a session the client also takes the host's
-- backpack - the run's weapons, their slots and mods, body mods, inventory, credits - and the
-- story abilities / hack modules / integration keys the host's world already expects, so the
-- joiner starts at the host's progress. Later loads (host changed level, pull back) take only
-- LAYOUT: from then on each player's backpack is their own. Out-of-run progression (saveguard
-- META) and the player's own look (skins) and health always stay the client's. The real save is
-- not touched; saveguard carries only META back at the main menu.
local BACKPACK = {}
for n in ([[VoidCoins SelectedPrimary SelectedSecondary Weapon01NumberOfSlots Weapon02NumberOfSlots
Weapon01Mods Weapon02Mods Weapon01Slots Weapon02Slots Weapon01ProjectileSlot Weapon02ProjectileSlot
BodyMods InventorySlots PlayerCorruptionMods SelectedProjectileMod CurrentOptic SelectedFireMode
PlayerProjectileAmmo WorldLockedMods ConstructorLockedMods UnlockedDash? UnlockedGrapple? UnlockedThrow?
UnlockedWallRun? HasHackModule01? HasHackModule02? HasHackModule03? HasHackModule04? HasHackModule05?
HasHackModule06? IntegrationKeys]]):gmatch("%S+") do
    BACKPACK[n] = true
end
local JOIN_TAKE = {}
for n in pairs(LAYOUT) do JOIN_TAKE[n] = true end
for n in pairs(BACKPACK) do JOIN_TAKE[n] = true end
M.BACKPACK, M.LAYOUT = BACKPACK, LAYOUT

local function valid(o) return type(o) == "userdata" and o:IsValid() end
local inMenu = require("saveguard").inMenu

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local d = f:read("a")
    f:close()
    return d
end

function M.new(log)
    local W = {
        role = nil,
        nextId = 1,
        rx = nil,          -- client: { id, total, parts = { [offset] = bytes }, got }
        phase = nil,       -- client: nil | "menu" | "continue" | "loading" | "done"
        phaseAt = 0,
        outgoing = {},     -- host: saves on their way to a client, waiting for the game to write the file
        lastLoaded = 0,    -- client: id of the last transfer loaded (the host numbers them)
        stats = { sentBytes = 0, recvBytes = 0, loads = 0 },
    }
    local now = 0

    function W.setRole(role)
        W.role, W.rx, W.phase, W.lastLoaded, W.outgoing = role, nil, nil, 0, {}
        W.backpackTaken, W.saved = false, nil
    end

    -- Host: save now and send the slot file to one client. sendTo(id, total, offset, bytes).
    function W.hostSendTo(sendTo) table.insert(W.outgoing, { sendTo = sendTo, asked = now }) end

    -- Host: does a save made now hold this level? A new zone's missions, shops and chests are drawn
    -- at random when it is generated, and the game puts the result into its save only at the next
    -- MasterSave, which can be minutes later. The save sent right after a zone change was the one
    -- from before the change (87 KB instead of 200), and every client drew missions of its own:
    -- four different sets in the four-player test of 2026-12-24, so nobody had the same objectives.
    -- Too early is dangerous as well: MasterSave writes the character as it is, and while that is still
    -- being loaded it would empty the host's own backpack. So its things must be there first.
    local function savable()
        local me = require("aggro").localPlayer()
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        if not valid(me) or not valid(gs) or type(me.Health) ~= "number" or me.Health <= 0 then return false end
        local age = gs:GetRealTimeSeconds(me)
        if age > SETTLED then return true end
        local gm = gs:GetGameMode(me)
        if age < 2 or not valid(gm) or gm["HasGeneratedPlayerWorld?"] ~= true or gm["IsGeneratingWorld?"] == true then return false end
        local old = FindFirstOf("GI_LimaGameInstance_C").LatestSaveGame
        return valid(old) and valid(me.CurrentlyEquipedWeapon) and me.VoidCoins >= old.VoidCoins
            and me.InventorySlots:GetArrayNum() >= old.InventorySlots:GetArrayNum()
    end

    -- MasterSave first: SaveGameData alone writes the save object as the last MasterSave left it (a
    -- friend joining in the middle of a level got the backpack from back then). One save serves all
    -- the clients that wait for it.
    local function saveFor(o, gi)
        if W.saved and now - W.saved.at < 3 then o.slot, o.before, o.at = W.saved.slot, W.saved.before, W.saved.at; return end
        o.slot, o.at = "LimaSaveGame", now
        pcall(function() o.slot = gi.SlotName:ToString() end)
        o.before = readFile(SAVES .. o.slot .. ".sav")
        if not inMenu() then
            local ok, ready = pcall(savable)
            if ok and ready then
                gi:MasterSave()
                local n = nil
                pcall(function() n = gi.LatestSaveGame.ObjectSaveData:GetArrayNum() end)
                log(string.format("worldsync: saved the current state first (%s places and chests)", tostring(n)))
            else
                log("worldsync: this level could not be saved yet, sending the last save" .. (ok and "" or (": " .. tostring(ready))))
            end
        end
        pcall(function() gi:SaveGameData(false) end)
        W.saved = { slot = o.slot, before = o.before, at = now }
    end

    -- The game writes the file in the background: 180 ms later in the test. Read at once, it was
    -- always the save before this one (0.13.0 and earlier, dual test 2026-12-24). So: when the file has
    -- changed and is the same twice in a row, or after SAVE_WAIT (nothing new to save).
    local function outgoingTick(o)
        if not o.slot then
            local gi = FindFirstOf("GI_LimaGameInstance_C")
            if not valid(gi) then log("worldsync: no game instance"); return true end
            local ok, ready = pcall(savable)
            if inMenu() or ok and ready or now - o.asked > READY_WAIT then saveFor(o, gi) end
            return false
        end
        local data = readFile(SAVES .. o.slot .. ".sav")
        local fresh = data and data ~= o.before and data == o.last
        o.last = data
        if not fresh and now - o.at < SAVE_WAIT then return false end
        if not data then log("worldsync: cannot read " .. o.slot .. ".sav"); return true end
        local id, slot, sendTo = W.nextId, o.slot, o.sendTo
        W.nextId = id + 1
        for off = 0, #data - 1, CHUNK do
            sendTo(id, #data, off, data:sub(off + 1, math.min(off + CHUNK, #data)))
        end
        W.stats.sentBytes = W.stats.sentBytes + #data
        log(string.format("worldsync: sent the host save (%s, %d bytes) as transfer %d, %s", slot, #data, id,
            fresh and string.format("written after %.1f s", now - o.at) or "no newer file"))
        return true
    end

    -- Client: one chunk from the host.
    function W.onChunk(id, total, offset, bytes)
        if W.role ~= "client" or id <= W.lastLoaded then return end
        if type(total) ~= "number" or total <= 0 or total > 64 * 1024 * 1024 then return end
        if not W.rx or W.rx.id ~= id then W.rx = { id = id, total = total, parts = {}, got = 0 } end
        local rx = W.rx
        if rx.parts[offset] then return end
        rx.parts[offset] = bytes
        rx.got = rx.got + #bytes
        W.stats.recvBytes = W.stats.recvBytes + #bytes
        if rx.got < rx.total then return end
        local offs = {}
        for o in pairs(rx.parts) do table.insert(offs, o) end
        table.sort(offs)
        local buf = {}
        for _, o in ipairs(offs) do table.insert(buf, rx.parts[o]) end
        local data = table.concat(buf)
        W.rx = nil
        if #data ~= total then log("worldsync: bad transfer size " .. #data .. "/" .. total); return end
        -- Our own save (saveguard copied the real one to the client slot) + the host's layout,
        -- and on the first load of the session the host's backpack too (BACKPACK above).
        local base = readFile(SAVES .. guard.clientSlot .. ".sav")
        if base then
            local first = not W.backpackTaken
            local merged, kept, taken = gvas.splice(base, data, first and JOIN_TAKE or LAYOUT)
            if merged then
                if first then W.backpackTaken = true end
                log(string.format("worldsync: kept %d of our properties, took %d %s properties from the host", kept, taken,
                    first and "layout + backpack" or "layout"))
                data = merged
            else
                log("worldsync: splice failed (" .. tostring(kept) .. "), using the host save as is")
            end
        end
        local f = io.open(SAVES .. guard.clientSlot .. ".sav", "wb")
        if not f then log("worldsync: cannot write " .. guard.clientSlot .. ".sav"); return end
        f:write(data)
        f:close()
        log(string.format("worldsync: got the host save (%d bytes), loading the host world", #data))
        W.lastLoaded = id
        W.phase, W.phaseAt, W.menuSent = "menu", now, nil
    end

    local function console(cmd)
        local pc = FindFirstOf("PC_LimaPlayerController_C") or FindFirstOf("PC_LimaMainMenuController_C")
        local k = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        if valid(pc) and valid(k) then k:ExecuteConsoleCommand(pc, cmd, pc) end
    end

    -- Own game-thread loop (main.lua): drives the reload through level changes.
    function W.tick(dt)
        now = now + dt
        for i = #W.outgoing, 1, -1 do
            local ok, done = pcall(outgoingTick, W.outgoing[i])
            if not ok then log("worldsync: sending the save failed: " .. tostring(done)) end
            if done or not ok then table.remove(W.outgoing, i) end
        end
        if not W.phase or W.phase == "done" then return end
        if now - W.phaseAt > STEP_TIMEOUT then
            log("worldsync: step '" .. W.phase .. "' timed out")
            if W.onProblem then pcall(W.onProblem, "加载房主的世界超时（步骤 " .. W.phase .. "）。可以离开联机后重新加入") end
            W.phase = "done"
            return
        end
        if W.phase == "menu" then
            if inMenu() then
                W.phase, W.phaseAt = "continue", now
            elseif not W.menuSent then
                W.menuSent = true
                console("open " .. MENU)
            end
        elseif W.phase == "continue" then
            local menu = require("gameui").playMenu()
            local gi = FindFirstOf("GI_LimaGameInstance_C")
            if valid(menu) and valid(gi) then
                gi.SlotName = guard.clientSlot
                pcall(function() gi:LoadGameData(false) end)
                menu[CONTINUE](menu, menu.BTN_Continue)
                W.phase, W.phaseAt = "loading", now
                log("worldsync: Continue pressed on " .. guard.clientSlot)
            end
        elseif W.phase == "loading" then
            if not inMenu() and valid(FindFirstOf("PC_LimaPlayerController_C")) then
                W.phase = "done"
                W.menuSent = nil
                W.stats.loads = W.stats.loads + 1
                log("worldsync: in the host world")
            end
        end
    end

    -- Between the host's first chunk and our arrival in its world.
    function W.busy() return W.rx ~= nil or (W.phase ~= nil and W.phase ~= "done") end

    function W.clear()
        W.role, W.rx, W.outgoing = nil, nil, {}
        if W.phase ~= "loading" then W.phase = nil end
    end

    return W
end

return M
