-- loading.lua offline: a class is handed out only when it, its functions and its parents are loaded.
-- Run from the repo root: lua5.4 tools/ci/test_loading.lua
package.path = "src/lua/VBMP/Scripts/?.lua;" .. package.path

-- UE4SS objects are userdata; a file handle is the only userdata plain Lua can make
local meta = getmetatable(io.stdout)
local data = {}
local function obj(t) local u = io.tmpfile() or io.open(os.tmpname(), "w"); data[u] = t; return u end
local real = meta.__index
meta.__index = function(u, k)
    local t = data[u]
    if not t then return real[k] end
    if k == "IsValid" then return function() return t.valid ~= false end end
    if k == "HasAnyFlags" then return function(_, f) return ((t.flags or 0) & f) ~= 0 end end
    if k == "GetFullName" then return function() return t.name end end
    if k == "GetSuperStruct" then return function() return t.parent or obj({ valid = false }) end end
    if k == "ForEachFunction" then return function(_, fn) for _, f in ipairs(t.funcs or {}) do if fn(f) then return end end end end
end

local world = {}
local loads = 0
function StaticFindObject(p) return world[p] or obj({ valid = false }) end
local finishes = {}                 -- path -> what LoadAsset finishes loading
function LoadAsset(p) loads = loads + 1; if finishes[p] then finishes[p].flags = 0 end; if p == "/Game/New.New_C" then world[p] = obj({ name = "BlueprintGeneratedClass /Game/New.New_C" }) end end

local loading = require("loading")
local n, bad = 0, 0
local function check(what, ok) n = n + 1; if not ok then bad = bad + 1; print("FAILED: " .. what) end end

local native = obj({ name = "Class /Script/Engine.Character" })
local fn = { name = "Function /Game/P.P_C:Begin" }
local parent = obj({ name = "BlueprintGeneratedClass /Game/P.P_C", parent = native, funcs = { obj(fn) } })
local cls = { name = "BlueprintGeneratedClass /Game/E.E_C", parent = parent, flags = 0x1000 }
world["/Game/E.E_C"] = obj(cls)

local o, why = loading.get("/Game/E.E_C"); check("a class with NeedPostLoad waits", o == nil and why == "loading")
cls.flags = 0; fn.flags = 0x400
o, why = loading.get("/Game/E.E_C"); check("a parent's function still loading waits", o == nil and why == "loading")
fn.flags = 0x80000
o, why = loading.get("/Game/E.E_C"); check("complete: handed out", o == world["/Game/E.E_C"] and why == nil)
local cdo = { name = "E_C /Game/E.Default__E_C", flags = 0x2000 }
world["/Game/E.Default__E_C"] = obj(cdo)
o, why = loading.get("/Game/E.E_C"); check("its default object still loading waits", o == nil and why == "loading")
cdo.flags = 0
o, why = loading.get("/Game/E.E_C"); check("default object done: handed out", o == world["/Game/E.E_C"])
loads = 0; loading.get("/Game/E.E_C"); check("complete: LoadAsset is not called", loads == 0)
cls.flags = 0x3000; finishes["/Game/E.E_C"] = cls
o, why = loading.get("/Game/E.E_C"); check("half loaded: LoadAsset finishes it", o == world["/Game/E.E_C"] and loads == 1)
loads = 0
o, why = loading.get("/Game/New.New_C"); check("not in memory: loaded", o == world["/Game/New.New_C"] and loads == 1)
o, why = loading.get("/Game/Gone.Gone_C"); check("does not exist", o == nil and why == "missing")
world["/Game/Mesh.Mesh"] = obj({ name = "SkeletalMesh /Game/Mesh.Mesh", flags = 0x400 })
o, why = loading.get("/Game/Mesh.Mesh"); check("an asset that is still loading waits", o == nil and why == "loading")

print(string.format("loading: %d/%d ok", n - bad, n))
os.exit(bad == 0 and 0 or 1)
