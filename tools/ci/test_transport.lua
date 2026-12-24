-- CI: the link-file transport (transport.lua localfile): batched writes, half-written frames, a
-- handler that throws, the other side restarting. Run with lua5.4 from the repo root.
package.path = "src/lua/VBMP/Scripts/?.lua;" .. package.path
local transport = require("transport")
local dir = os.tmpname()
os.remove(dir)
dir = dir .. "_"                          -- used as a file name prefix
local function log() end
local bad, checks = 0, 0
local function check(name, ok, extra)
    checks = checks + 1
    if not ok then bad = bad + 1; print("FAIL " .. name .. (extra and (": " .. tostring(extra)) or "")) end
end
local function append(path, bytes) local f = assert(io.open(path, "ab")); f:write(bytes); f:close() end
local function size(path) local f = io.open(path, "rb"); if not f then return 0 end local n = f:seek("end"); f:close(); return n end

local a, b = transport.localfile(log, "A", dir), transport.localfile(log, "B", dir)
assert(a.init()); assert(b.init())
local a2b = dir .. "VBMP_link_A2B.bin"
local got = {}
local function take(x) got[#got + 1] = x end

a.send(2, "one"); a.send(2, "two")
check("nothing written before flush", size(a2b) == 0, size(a2b))
a.flush(); b.poll(take)
check("both arrive in order", #got == 2 and got[1] == "one" and got[2] == "two")
b.poll(take)
check("nothing twice", #got == 2)

got = {}
a.send(2, "x1"); a.send(2, "boom"); a.send(2, "x2"); a.flush()
b.poll(function(x) if x == "boom" then error("bad message") end take(x) end)
b.poll(take)
check("a message that throws is skipped, the rest arrives once", #got == 2 and got[1] == "x1" and got[2] == "x2", table.concat(got, ","))
check("and counted", b.stats.handlerErrors == 1)

got = {}
local frame = string.pack("<s2", "split")
append(a2b, frame:sub(1, 4)); b.poll(take)
check("half a frame waits", #got == 0)
append(a2b, frame:sub(5)); b.poll(take)
check("and arrives when complete", got[1] == "split")

got = {}
assert(a.init()); a.send(2, "again"); a.flush(); b.poll(take)
check("the other side restarted its file", got[1] == "again")

for i = 1, 300 do a.send(2, "n" .. i) end
check("a long queue flushes by itself", size(a2b) > 20)
os.remove(a2b); os.remove(dir .. "VBMP_link_B2A.bin")
print(string.format("transport: %d/%d ok", checks - bad, checks))
os.exit(bad == 0 and 0 or 1)
