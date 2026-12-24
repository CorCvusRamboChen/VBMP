-- CI: friends and invitations (invites.lua) with made-up friend files: who is announced, once each,
-- what an invitation writes, and the host's id from the game's command line.
-- Run with lua5.4 from the repo root.
package.path = "src/lua/VBMP/Scripts/?.lua;" .. package.path
FindFirstOf = function() return nil end
local commandLine = ""
local nothing = debug.setmetatable(io.tmpfile(), { __index = { IsValid = function() return true end,
    GetCommandLine = function() return { ToString = function() return commandLine end } end } })
StaticFindObject = function() return nothing end
local lib = require("invites")

local bad, checks = 0, 0
local function check(name, ok, extra)
    checks = checks + 1
    if not ok then bad = bad + 1; print("FAIL " .. name .. (extra ~= nil and (": " .. tostring(extra)) or "")) end
end
local dir = os.tmpname()
os.remove(dir)
dir = dir .. "_"
local function write(name, text) local f = assert(io.open(dir .. name, "w")); f:write(text); f:close() end
local function read(name)
    local f = io.open(dir .. name, "r")
    if not f then return nil end
    local t = f:read("a"); f:close(); return t
end

local ran, idle, on = {}, true, true
local V = lib.new(function() end, { saved = dir, idle = function() return idle end, enabled = function() return on end,
    run = function(role, extra) ran[#ran + 1] = role .. extra; return true end })
local told = {}
local function tick(n) for _ = 1, n do V.tick(1, function(fr, invited) told[#told + 1] = fr.name .. (invited and " invites" or " hosts") end) end end

on = false
tick(20)
check("switched off: nothing of Steam runs", #ran == 0)
on = true
tick(5)
check("not at once", #ran == 0, ran[1])
tick(2)
check("the watch starts after a few seconds", #ran == 1 and ran[1]:match("^watch %-Token %d+$"), ran[1])
check("session file names the same watch", read("VBMP_steam_watch_session.txt") == "watch " .. ran[1]:match("%d+$"))
tick(1)
check("no file yet: nobody", V.hosts == nil and #told == 0)

write("VBMP_steam_watch.txt", "ok\nhost\t11\tAnna\t0\nplaying\t12\tBen C\t0\nhost\t13\t\t1\nnonsense\n")
tick(3)
table.sort(told)
check("each friend announced once", table.concat(told, ",") == "13 invites,Anna hosts", table.concat(told, ","))
check("hosts and players", #V.hosts == 2 and #V.playing == 1 and V.playing[1].name == "Ben C" and V.hosts[1].id == 11)
told = {}
write("VBMP_steam_watch.txt", "ok\nhost\t11\tAnna\t1\n")
tick(2)
check("a host who now invites us is announced again", table.concat(told, ",") == "Anna invites", table.concat(told, ","))
told = {}
write("VBMP_steam_watch.txt", "ok\n")
tick(1)
write("VBMP_steam_watch.txt", "ok\nhost\t11\tAnna\t0\n")
tick(1)
check("closed and opened again: announced again", table.concat(told, ",") == "Anna hosts")
write("VBMP_steam_watch.txt", "error\tno steam\n")
tick(1)
check("an error keeps the last list", #V.hosts == 1)
idle = false
tick(1)
check("in a session the watch ends", V.hosts == nil and read("VBMP_steam_watch_session.txt") == nil)

check("invite page before the list is there", V.friends() == nil)
write("VBMP_steam_friends.txt", "ok\n21\t0\tZoe\n22\t3\tHere already\n23\t2\tMod open\n24\t0\tAda\n25\t1\tPlays\n")
local names = {}
for _, f in ipairs(V.friends()) do names[#names + 1] = f.name end
check("best first, without those who are here", table.concat(names, ",") == "Mod open,Plays,Ada,Zoe", table.concat(names, ","))
V.invite(23)
check("the room's helper is told", read("VBMP_steam_cmd.txt") == "invite 23\n")
check("and Steam's own invitation is sent", ran[#ran] == "invite -HostId 23", ran[#ran])
check("shown as invited", V.invited(23) and not V.invited(21))

commandLine = "VOIDBREAKER vbmp_join=76561190000000001 -windowed"
check("the host of an accepted invitation", lib.fromCommandLine() == 76561190000000001, lib.fromCommandLine())
commandLine = "VOIDBREAKER -windowed"
check("a normal start", lib.fromCommandLine() == nil)

for _, n in ipairs({ "watch.txt", "friends.txt", "cmd.txt", "watch_session.txt" }) do os.remove(dir .. "VBMP_steam_" .. n) end
print(string.format("%d checks, %d failed", checks, bad))
os.exit(bad == 0 and 0 or 1)
