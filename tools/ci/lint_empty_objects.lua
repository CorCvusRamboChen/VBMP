-- GetClass / GetFName / GetFullName / GetOuter on an empty object crash the game inside UE4SS, and
-- pcall cannot stop it (2026-12-24: the game passes an empty actor to FinishSpawningActor when a
-- spawn failed). Two patterns that let one through are refused in the mods we ship:
--   1. a name read straight from a property or a hook parameter:  x.Prop:GetFName()  p:get():GetClass()
--   2. local a = p:get()   and then   a:GetClass()   with no valid(a) in between
-- Run from the repo root: lua5.4 tools/ci/lint_empty_objects.lua
local FILES = {}
for _, m in ipairs({ "VBMP", "VBTools" }) do
    local p = io.popen(package.config:sub(1, 1) == "\\" and ('dir /b "src\\lua\\' .. m .. '\\Scripts\\*.lua"') or ("ls src/lua/" .. m .. "/Scripts"))
    for f in p:lines() do if f:find("%.lua%s*$") then FILES[#FILES + 1] = "src/lua/" .. m .. "/Scripts/" .. f:gsub("%s+$", "") end end
    p:close()
end

local READS = { "GetClass", "GetFName", "GetFullName", "GetOuter" }
local function check(name, lines)
    local bad = {}
    for i, raw in ipairs(lines) do
        local line = raw:gsub("%-%-.*$", "")
        for _, fn in ipairs(READS) do
            local direct = line:find("[%w_]%.[%a_][%w_]*:" .. fn .. "%(") or line:find(":get%(%):" .. fn .. "%(")
                or line:find("GetWorld%(%):" .. fn .. "%(")
            local var = line:match("([%a_][%w_]*%.[%a_][%w_]*):" .. fn .. "%(")
            if direct then
                -- fine when the same property was checked just before
                local checked = false
                for k = math.max(1, i - 6), i do
                    if var and lines[k]:find("valid(" .. var .. ")", 1, true) then checked = true end
                end
                if not checked then bad[#bad + 1] = name .. ":" .. i .. ": " .. raw:gsub("^%s+", "") end
            end
        end
        local v = line:match("local%s+([%a_][%w_]*)%s*=%s*[%a_][%w_]*:get%(%)%s*$")
        if v then
            for k = i + 1, math.min(#lines, i + 25) do
                if lines[k]:find("valid(" .. v .. ")", 1, true) then break end
                local hit = false
                for _, fn in ipairs(READS) do if lines[k]:find("%f[%w_]" .. v .. ":" .. fn .. "%(") then hit = true end end
                if hit then bad[#bad + 1] = name .. ":" .. k .. ": " .. lines[k]:gsub("^%s+", ""); break end
            end
        end
    end
    return bad
end

-- the check itself: it must see the bug it was written for
local seen = check("self", { "local a = actor:get()", "local kind = a:GetClass():GetFName()" })
local seen2 = check("self", { "return a.SequenceToPlay:GetFName():ToString()" })
local clean = check("self", { "local a = actor:get()", "if not valid(a) then return end", "local kind = a:GetClass():GetFName()" })
assert(#seen == 1 and #seen2 == 1 and #clean == 0, "the check does not work")

local total = 0
for _, f in ipairs(FILES) do
    local lines = {}
    for l in io.lines(f) do lines[#lines + 1] = l end
    for _, b in ipairs(check(f, lines)) do print(b); total = total + 1 end
end
print(#FILES .. " files, " .. total .. " unchecked object reads")
os.exit((total == 0 and #FILES > 10) and 0 or 1)
