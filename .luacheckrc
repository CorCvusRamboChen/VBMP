-- luacheck config for the UE4SS Lua mods (CI: .github/workflows/check.yml).
-- Only global-variable mistakes are checked (codes 111/113: setting / reading an undefined
-- global), the kind of bug that slipped through once (abilities.lua `seen`, 2026-12-16).
std = "lua54"
only = { "111", "113" }
-- globals UE4SS provides to Lua mods
read_globals = {
    "RegisterHook", "UnregisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject",
    "StaticConstructObject", "LoadAsset", "FName", "FText", "CreateInvalidObject",
    "ExecuteInGameThread", "ExecuteInGameThreadWithDelay", "LoopInGameThreadWithDelay",
    "CancelDelayedAction", "ExecuteWithDelay", "LoopAsync", "RegisterKeyBind", "RegisterKeyBindAsync",
    "Key", "ModifierKey", "NotifyOnNewObject", "RegisterCustomEvent", "IterateGameDirectories",
    "DumpUSMAP", "GenerateSDK", "GenerateUHTCompatibleHeaders", "DumpAllObjects", "UEHelpers",
}
-- VBDev / VBTrace research mods keep a few deliberate globals for the console
files["src/lua/VBDev"] = { only = {} }
files["src/lua/VBTrace"] = { only = {} }
