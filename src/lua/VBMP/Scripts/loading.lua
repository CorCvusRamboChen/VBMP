-- Assets that are still being loaded. StaticFindObject finds a Blueprint class as soon as the
-- background loader has created it, before its functions are bound: spawning an actor of it then
-- calls a null function pointer and the game crashes (rip = 0 inside World:SpawnActor, on a client
-- whose own spawner was loading the same enemy: 2026-11-13 and 2026-12-24, same stack both times).
-- pcall does not help. It is not rare: 3 of 6 joins in the middle of a fight met such a class, for
-- 1 to 14 s. LoadAsset finishes it at once (2-5 ms, 2026-12-24). So: ask here, and try again on a
-- later tick should it still say "loading".

local M = {}

-- EObjectFlags RF_NeedLoad | RF_NeedPostLoad | RF_NeedPostLoadSubobjects (UE4SS's EObjectFlags table)
local BUSY = 0x400 | 0x1000 | 0x2000
local MAX_PARENTS = 12

local function valid(o) return type(o) == "userdata" and o:IsValid() end
local function busy(o) return o:HasAnyFlags(BUSY) == true end

-- A class is complete when it, its functions, its default object and its Blueprint parents are.
local function classDone(cls, path)
    local c = cls
    for _ = 1, MAX_PARENTS do
        if busy(c) then return false end
        if c:GetFullName():find(" /Script/", 1, true) then break end            -- native from here up
        local done = true
        c:ForEachFunction(function(f) if valid(f) and busy(f) then done = false; return true end end)
        if not done then return false end
        c = c:GetSuperStruct()
        if not valid(c) then break end
    end
    local cdo = StaticFindObject((path:gsub("%.([^.]+)$", ".Default__%1")))
    return not valid(cdo) or not busy(cdo)
end

local function complete(o, path)
    if busy(o) then return false end
    if not path:find("_C$") then return true end
    local ok, done = pcall(classDone, o, path)
    return not ok or done
end

-- The object at `path`, or nil and "loading" (ask again later) or "missing".
function M.get(path)
    local o = StaticFindObject(path)
    if not valid(o) or not complete(o, path) then pcall(LoadAsset, path); o = StaticFindObject(path) end
    if not valid(o) then return nil, "missing" end
    if not complete(o, path) then return nil, "loading" end
    return o
end

return M
