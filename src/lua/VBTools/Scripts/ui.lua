-- VBTools in-game panel: injected into the inventory screen while it is open.
-- Built at runtime from the game's own buttons, frame and fonts (user, 2026-12-24: "我还要做游戏内的ui,
-- 不要外置ui") inside the inventory widget's own WidgetTree. The toolkit is VBMP's gameui.lua: the
-- two mods are installed together, each with its own Lua state. Co-op itself is on the co-op screen
-- (main menu, pause menu), no longer here.
--
-- Game facts (build 23764881):
--   UWBP_PlayerInventoryMain_C : UVB_CommonActivatableWidget (CommonUI, IsActivated())
--     InventoryWidget : UWBP_PlayerBackpack_C, which has VoidiumText : UTextBlock (font source,
--     the game ships zh-Hans-CN so its fonts cover Chinese)

local M = {}

package.path = package.path .. ";" .. (package.path:gsub("VBTools", "VBMP"))
local kit = require("gameui")

local POLL_MS = 50
local REFRESH_TICKS = 10          -- rebuild content check every ~0.5 s
local INVENTORY_CLASS = "WBP_PlayerInventoryMain_C"

local VIS_VISIBLE = 0
local VIS_COLLAPSED = 1

local api
local enabled = true
local inv = nil
local panel = nil                 -- our Overlay
local body = nil                  -- VerticalBox inside it
local buttons = {}                -- addresses of our buttons, for kit.forget
local loadingNow = false          -- a button could not be made yet: its class is still loading
local signature = nil
local status = ""
local ticks = 0

-- Panel size, remembered in Saved\VBTools_panel.txt: it can cover part of the backpack, so the
-- player can shrink it ([－]/[＋], render scale around its top centre) or fold it to its title.
local PREFS = (os.getenv("LOCALAPPDATA") or ".") .. "\\VOIDBREAKER\\Saved\\VBTools_panel.txt"
local prefs = { collapsed = false, scale = 1.0 }
local SCALE_MIN, SCALE_MAX, SCALE_STEP = 0.5, 1.3, 0.1

local function loadPrefs()
    local f = io.open(PREFS, "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^(%w+)=(.*)$")
        if k == "collapsed" then prefs.collapsed = (v == "1")
        elseif k == "scale" then prefs.scale = math.max(SCALE_MIN, math.min(SCALE_MAX, tonumber(v) or 1.0)) end
    end
    f:close()
end

local function savePrefs()
    local f = io.open(PREFS, "w")
    if not f then return end
    f:write("collapsed=", prefs.collapsed and "1" or "0", "\n", string.format("scale=%.1f\n", prefs.scale))
    f:close()
end

local function applyScale()
    if not panel then return end
    pcall(function() panel:SetRenderTransformPivot({ X = 0.5, Y = 0 }) end)
    pcall(function() panel:SetRenderScale({ X = prefs.scale, Y = prefs.scale }) end)
end

local function text(str, size, color)
    return kit.text(inv.WidgetTree, str, size or 16, { color = color or kit.COLOR.white })
end

local function addRow(widgets)
    local row = kit.make(inv.WidgetTree, "HorizontalBox")
    for _, w in ipairs(widgets) do if w then kit.hadd(row, w, { 0, 0, 6, 0 }) end end
    kit.vadd(body, row, { 0, 3, 0, 3 }, "left")
end

local function addTitle(str) kit.vadd(body, text(str, 16, kit.COLOR.lime), { 0, 10, 0, 2 }) end
local function addLine(str, size) kit.vadd(body, text(str, size or 15), { 0, 2, 0, 2 }) end

-- The game's own button in a size box; false while its class is still loading (rebuilt then).
local function button(label, onClick, width, red)
    local box, b = kit.button(inv.WidgetTree, label, function()
        onClick()
        signature = nil               -- rebuild with fresh state
    end, { w = width or 130, h = 38, red = red })
    if not box then loadingNow = true; return false end
    buttons[#buttons + 1] = b:GetAddress()
    return box
end

local function isOpen(w)
    local ok, v = pcall(function() return w:IsActivated() end)
    return ok and v == true
end

-- The game keeps more than one inventory widget alive (a pre-created inactive one plus the one
-- actually pushed when the inventory opens), so prefer the activated instance.
local function findInventory()
    local fallback = nil
    for _, w in ipairs(FindAllOf(INVENTORY_CLASS) or {}) do
        if api.valid(w) and not w:GetFullName():find("Default__", 1, true) then
            if isOpen(w) then return w end
            fallback = fallback or w
        end
    end
    return fallback
end

local function attach()
    local root = inv.WidgetTree.RootWidget
    local tree = inv.WidgetTree
    body = kit.make(tree, "VerticalBox")
    panel = kit.make(tree, "Overlay")
    kit.oadd(panel, kit.image(tree, nil, nil, { R = 0.004, G = 0.005, B = 0.007, A = 0.85 }), nil, "fill", "fill")
    kit.oadd(panel, kit.image(tree, kit.PATHS.thin, { 0.3, 0.9, 0.3, 0.9 }, { R = 0.85, G = 0.89, B = 0.66, A = 1 }), nil, "fill", "fill")
    kit.oadd(panel, body, { 18, 12, 18, 14 }, "fill", "fill")

    local rootClass = kit.className(root)
    if rootClass == "CanvasPanel" then
        -- Top centre, between the weapon grid (left) and the backpack grid (right); the first
        -- placement (right edge) covered the backpack.
        kit.place(root, panel, { 0.5, 0 }, { 0.5, 0 }, { 0, 150 }, nil, 1000)
    elseif rootClass == "Overlay" then
        kit.oadd(root, panel, { 0, 0, 40, 0 }, "right", "center")
    else
        root:AddChild(panel)
    end
    api.log("panel attached to inventory root (" .. rootClass .. ")")
end

local function computeState()
    local char = api.player()
    -- Each part is guarded: one failing reader must not take the whole panel down.
    local okT, triples = pcall(function() return char and api.findTriples(char) or {} end)
    if not okT then triples = {} end
    local okB, bosses = pcall(api.findBosses)
    if not okB then bosses = {} end
    local parts = {}
    for _, t in ipairs(triples) do table.insert(parts, t.w .. t.key) end
    for _, b in ipairs(bosses) do table.insert(parts, api.bossSummary(b)) end
    table.insert(parts, status)
    return char, triples, bosses, table.concat(parts, "|")
end

local function rebuild(char, triples, bosses)
    body:ClearChildren()
    kit.forget(buttons)
    buttons, loadingNow = {}, false
    applyScale()

    local function setScale(d)
        prefs.scale = math.max(SCALE_MIN, math.min(SCALE_MAX, math.floor((prefs.scale + d) * 10 + 0.5) / 10))
        savePrefs()
        applyScale()
    end
    addRow({
        kit.sized(inv.WidgetTree, text("工具", 20), 150),
        button("－", function() setScale(-SCALE_STEP) end, 50),
        button("＋", function() setScale(SCALE_STEP) end, 50),
        button(prefs.collapsed and "展开" or "收起", function()
            prefs.collapsed = not prefs.collapsed
            savePrefs()
        end, 90),
    })
    if prefs.collapsed then return end

    if #triples > 0 then
        addTitle("模组合成（3 个相同 → 1 个触发两次）")
        for _, t in ipairs(triples) do
            local label = string.format("武器%d  %s ×3", t.w, t.name)
            local bonus = api.fusionBonus(t.w, t.key)
            if bonus > 0 then label = label .. string.format("（已合成 +%d）", bonus) end
            -- Fusion is disabled until redesigned (see fuse() in main.lua); list only.
            addLine(label .. "　（合成功能修复中）")
        end
    end

    if #bosses > 0 then
        addTitle("Boss 救援")
        for _, b in ipairs(bosses) do addLine(api.bossSummary(b)) end
        addRow({
            button("解除卡死", function() api.bossAction("unstick"); status = "已尝试解除卡死" end),
            button("下一阶段", function() api.bossAction("stage"); status = "已推进阶段" end),
        })
        addRow({
            button("击杀", function() api.bossAction("kill"); status = "已触发击杀" end, nil, true),
            button("场地判胜", function() api.bossAction("arena"); status = "已让场地判胜" end, nil, true),
        })
    end

    addTitle("局外成长")
    addRow({
        button("永久升级", function()
            status = api.openMenu("perma") and "已打开永久升级" or "打开失败，见日志"
        end),
        button("研究所", function()
            status = api.openMenu("research") and "已打开研究所" or "打开失败，见日志"
        end),
    })

    addTitle("存档")
    addRow({ button("存档快照", function()
        local name = api.saveSnapshot()
        status = name and ("已存为槽 " .. name) or "快照失败，见日志"
    end) })

    if status ~= "" then addLine(status, 14) end
end

local function hide()
    if api.valid(panel) then panel:SetVisibility(VIS_COLLAPSED) end
end

local function tick()
    ticks = ticks + 1
    if not enabled then hide(); return end

    if not api.valid(inv) or (not isOpen(inv) and ticks % 5 == 0) then
        local found = findInventory()
        if found ~= nil and (not api.valid(inv) or found:GetAddress() ~= inv:GetAddress()) then
            hide()
            inv = found
            panel = nil
        end
        if not api.valid(inv) then return end
    end
    if not isOpen(inv) then hide(); return end

    if not api.valid(panel) then
        attach()
        signature = nil
    end
    panel:SetVisibility(VIS_VISIBLE)

    kit.poll(function() status, signature = "操作失败，见日志", nil end)

    if signature == nil or ticks % REFRESH_TICKS == 0 then
        local char, triples, bosses, sig = computeState()
        if sig ~= signature then
            rebuild(char, triples, bosses)
            signature = not loadingNow and sig or nil
        end
    end
end

function M.start(a)
    api = a
    kit.init(a.log, "VBTools")
    loadPrefs()
    -- Game-thread loop (LoopAsync raced with game-thread hooks in the same Lua state).
    LoopInGameThreadWithDelay(POLL_MS, function()
        local ok, err = pcall(tick)
        if not ok then
            api.log("panel error: " .. tostring(err) .. " - panel disabled, Ctrl+F8 to retry")
            enabled = false
            pcall(hide)
        end
    end)
end

function M.toggle()
    enabled = not enabled
    if enabled then
        panel = nil
        inv = nil
    end
    api.log("panel " .. (enabled and "ON" or "OFF"))
end

return M
