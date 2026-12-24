-- CI: every message kind encodes and decodes back to the same values (run with lua5.4 from the
-- repo root). The game-side self-test in main.lua covers the same cases at start-up.
package.path = "src/lua/VBMP/Scripts/?.lua;" .. package.path
local codec = require("codec")
local T = codec.T
local function close(a, b)
    if type(a) == "number" and type(b) == "number" then return math.abs(a - b) <= math.max(1e-3, math.abs(a) * 1e-6) end
    return a == b
end
local cases = {
    { T.HELLO, 9, "Player" }, { T.WELCOME, "Host", 3 }, { T.REJECT, "mod build mismatch: host 10, you 9" },
    { T.LEVEL, "/Game/ProjectLima/Levels/MainLevels/Biome_05/LV_P_MainLevel_B05" },
    { T.PING, 12.5 }, { T.PONG, 12.5 }, { T.WORLD_SAVE, 3, 200588, 30000, "GVAS\0\1\2" },
    { T.MISSION, "BP_Mission_Extraction_C", 1041, -199280, 5760, 4 },
    { T.PLAYER_GEAR, "/Game/ProjectLima/Blueprints/Data/DataAssets/Weapons/DA_Weapon_SMG.DA_Weapon_SMG" },
    { T.PLAYER_FIRE, -900.5, -199280.25, 5900, 270.5, -3.25 },
    { T.LOG_REQ, 1 }, { T.LOG_CHUNK, "steam", 70000, 30000, "12:00:01  Steam\n" },
    { T.BOSS_BAR, 1, 52000, 52000, 0, 0, "Boss", 2, 3 },
    { T.REVIVING, 76561197960265730, 45 }, { T.MARK, -920.5, -199300.25, 5870.5, 1 },
    { T.ROSTER, "3\t45\tPlayer" }, { T.SAY, 2 }, { T.GIVE, 3, 7, 0, 1, "/Game/X/DA_W_Orb-E.DA_W_Orb-E" }, { T.GIVE_REPLY, 2, 7, 1 },
    { T.ENEMY_STATUS, 7, 72, 2, 1, 2886.1, 2886.1, 0, 100, 90.3, 202 }, { T.HIT_RESULT, 7, 1234, 3, 0, 4 },
    { T.PLAYER_MODS, 1.75, 1, 0, 1 },
    { T.RESYNC, "LV_P_MainLevel_B04" }, { T.GAME_INFO, "26948067", "0.14.0" },
    { T.ENEMY_ANIM, 7, 1, 1.25, 0.5, "/Game/X/AM_Mutt.AM_Mutt", "None" },
    { T.ABILITY, "ImpactGrenade", -919.5, -199294.25, 5877, 0, 21.25, 0, 2702.5, 0, 1054.75 },
}
local bad = 0
for _, c in ipairs(cases) do
    local kind = c[1]
    local bytes = codec.encode(kind, 7, table.unpack(c, 2))
    local out = { codec.decode(bytes) }
    local ok = out[1] == kind and out[2] == 7
    for i = 2, #c do ok = ok and close(c[i], out[i + 1]) end
    if not ok then bad = bad + 1; print("FAIL " .. tostring(codec.NAMES[kind])) end
end
print(string.format("codec: %d/%d ok", #cases - bad, #cases))
os.exit(bad == 0 and 0 or 1)
