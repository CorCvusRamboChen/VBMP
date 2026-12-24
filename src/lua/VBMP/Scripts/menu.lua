-- The co-op screen, inside the game's own menus (user, 2026-12-24: "我还要做游戏内的ui，不要外置ui").
-- A ">> 联机" button sits between the game's own buttons in the main menu and in the pause menu; it
-- opens a full screen of the game's menu stack (gameui.lua), so Esc / B goes back like everywhere.
--   not connected: 开房, 加入好友 (friends hosting over Steam), 存档备份 (main menu), 帮助与日志
--   connected:     队伍 (who is here, health, ping, giving things), 邀请好友 (host), 离开联机, 帮助与日志
--   invited:       a friend's invitation, over the main menu
-- It replaces the blue panel of 0.3.0-0.14.0. Everything here goes through `api` (main.lua).
--
-- Fields used (CXXHeaderDump 26948067): WBP_PauseMenu_Main_C.ParentStack, WBP_PauseMenu_C.BTN_Settings_1;
-- WBP_LimaMainMenu_C and WBP_PlayMenu_C are not in the dump (taken in a level), their names were
-- read in the running menu (research/phase5-02-native-ui.md).

local M = {}

local ui = require("gameui")

local POLL_MS = 50
local SLOW = 5                    -- every 5th poll: look at the menu stack and refresh the texts
local LEFT_X, TOP_Y = 145, 325    -- where the game's own menus put their column of buttons
local PANEL_X, PANEL_Y, PANEL_W, PANEL_H = 540, 215, 1010, 680
local PANEL_TEXT = PANEL_W - 96
local ROW_H = 50

-- screen class -> the menu inside its ParentStack, and the button ours goes under
local MENUS = {
    WBP_LimaMainMenu_C = { inner = "WBP_PlayMenu_C", under = "BTN_NewGame", label = ">> 联机" },
    WBP_PauseMenu_Main_C = { inner = "WBP_PauseMenu_C", under = "BTN_Settings_1", label = "联机" },
}

local api
local enabled = true
local ticks = 0
local scr = nil                   -- the open screen: { w, tree, left, body, live, addrs, sig, ... }
local page = nil
local message = ""
local asking = nil                -- key of the button that waits for its second click
local giveTo = nil                -- the teammate on the give page: { id, name }
local sheet = 1                   -- which part of a long list is shown (give, invite)
local invitedBy = nil             -- the friend whose invitation is shown
local entries = {}                -- addresses of our buttons in the game's menus
local C = ui.COLOR

local function valid(o) return ui.valid(o) end
local function log(s) api.log("menu: " .. s) end

---------------------------------------------------------------------------------------------
-- the button in the game's menus

local function hasOurs(vbox)
    for i = 0, vbox:GetChildrenCount() - 1 do
        local c = vbox:GetChildAt(i)
        if valid(c) and c:GetFName():ToString():find("^VBMP_") then return true end
    end
    return false
end

local function addEntry(screen)
    local def = MENUS[ui.className(screen)]
    if not def then return end
    local stack = screen.ParentStack
    local menu = valid(stack) and stack:GetActiveWidget() or nil
    if not valid(menu) or ui.className(menu) ~= def.inner then return end
    -- the column (VerticalBox_289) is a variable in the pause menu only: go up from the button
    local under = menu[def.under]
    local row = valid(under) and under:GetParent() or nil          -- its size box
    local vbox = valid(row) and row:GetParent() or nil
    if not valid(vbox) or ui.className(vbox) ~= "VerticalBox" or hasOurs(vbox) then return end
    local at = vbox:GetChildIndex(row) + 1
    if at < 1 then return end
    local box, b = ui.button(menu.WidgetTree, def.label, function() M.open() end)
    if not box then return end                                    -- its class is still loading
    ui.insertAfter(vbox, at, box)
    ui.forget(entries)
    entries = { b:GetAddress() }
    log("button added to " .. def.inner)
end

---------------------------------------------------------------------------------------------
-- building blocks of the screen

local function button(label, onClick, opts)
    local box, b = ui.button(scr.tree, label, function()
        asking = nil
        message = ""
        onClick()
    end, opts)
    if not box then scr.sig = nil; return nil end                 -- try again on the next refresh
    table.insert(scr.addrs, b:GetAddress())
    return box, b
end

-- A button that asks once more before it acts.
local function sureButton(key, label, sure, onClick, opts)
    if asking == key then return button(sure, onClick, opts) end
    local box, b = ui.button(scr.tree, label, function() asking = key; message = "" end, opts)
    if not box then scr.sig = nil; return nil end
    table.insert(scr.addrs, b:GetAddress())
    return box, b
end

-- `on`: this is the page being shown (a lime mark beside its button)
local function leftButton(box, on)
    if not box then return end
    local o = ui.make(scr.tree, "Overlay")
    ui.oadd(o, box)
    if on then ui.oadd(o, ui.sized(scr.tree, ui.image(scr.tree, nil, nil, C.lime), 4), { 0, 6, 0, 6 }, "left", "fill") end
    ui.vadd(scr.left, o, { 0, 4, 0, 2 }, "left")
end

local function heading(str) ui.vadd(scr.body, ui.text(scr.tree, str, 26, { face = "BoldItalic", spacing = 100 }), { 0, 0, 0, 14 }) end
local function line(str, color, size, top)
    local t = ui.text(scr.tree, str, size or 16, { color = color or C.white, wrap = PANEL_TEXT })
    ui.vadd(scr.body, t, { 0, top or 2, 0, 4 })
    return t
end

-- text on the left, widgets on the right, a thin rule below
local function row(left, right)
    local h = ui.make(scr.tree, "HorizontalBox")
    ui.hadd(h, left, { 0, 0, 12, 0 }, "left", "center", 1)
    for _, w in ipairs(right) do ui.hadd(h, w, { 8, 0, 0, 0 }) end
    ui.vadd(scr.body, ui.sized(scr.tree, h, nil, ROW_H), { 0, 2, 0, 2 })
    ui.vadd(scr.body, ui.sized(scr.tree, ui.image(scr.tree, nil, nil, { R = 1, G = 1, B = 1, A = 0.12 }), nil, 1))
end

local function smallButton(label, onClick, opts)
    opts = opts or {}
    opts.w, opts.h = opts.w or 170, 42
    -- the size box alone (in brackets): the button itself must stay inside it
    if opts.key then return (sureButton(opts.key, label, opts.sure, onClick, opts)) end
    return (button(label, onClick, opts))
end

---------------------------------------------------------------------------------------------
-- pages

local STATES = {
    starting = "正在启动…", connecting = "正在连接房主…", hosting = "房间已开，等好友加入", connected = "已连接",
    failed = "没有连上", stopped = "已断开", loopback = "本机回环测试",
}

local function memberText(m)
    local s = m.name or "?"
    if m.me then s = s .. "（你）" end
    if m.host then s = s .. " · 房主" end
    return s
end

local function memberState(m)
    if m.downed then return "倒地", C.red end
    if m.elsewhere then return "在别的关卡", C.grey end
    if m.hp and m.maxHp and m.maxHp > 0 then
        return string.format("生命 %d / %d", math.floor(m.hp + 0.5), math.floor(m.maxHp + 0.5)), C.white
    end
    return "", C.grey
end

local function pageTeam(t)
    heading("队伍")
    scr.live.state = line(t.text, t.failed and C.red or C.lime, 18)
    scr.live.members = {}
    for _, m in ipairs(t.members) do
        local name = ui.text(scr.tree, memberText(m), 20, { color = C.white })
        local state = ui.text(scr.tree, "", 16)
        local ping = ui.text(scr.tree, "", 16, { color = C.grey })
        scr.live.members[m.id] = { state = state, ping = ping }
        local cells = { ui.sized(scr.tree, state, 200), ui.sized(scr.tree, ping, 90) }
        if not m.me and not api.inMenu() then
            cells[3] = smallButton("给东西", function() giveTo = { id = m.id, name = m.name }; sheet = 1; page = "give" end)
        end
        row(name, cells)
    end
    if t.mode == "host" and #t.members < 2 then
        line("点左边的「邀请好友」，或者让好友点「联机 → 加入好友」。最多 4 个人，每个人都要装同一版本的 VBMP，Steam 要开着。", C.grey, 16, 12)
    elseif t.failed then
        line("可以先「离开联机」，再重新加入。", C.grey, 16, 12)
    end
end

-- Two columns of small things: { text, widget }
local function grid(cells)
    for i = 1, #cells, 2 do
        local h = ui.make(scr.tree, "HorizontalBox")
        for k = i, math.min(i + 1, #cells) do
            local c = ui.make(scr.tree, "HorizontalBox")
            ui.hadd(c, ui.text(scr.tree, cells[k][1], 17), { 0, 0, 8, 0 }, "left", "center", 1)
            if cells[k][2] then ui.hadd(c, cells[k][2]) end
            ui.hadd(h, ui.sized(scr.tree, c, PANEL_TEXT / 2 - 20, 44), { 0, 0, k == i and 40 or 0, 0 })
        end
        ui.vadd(scr.body, h, { 0, 2, 0, 2 })
    end
end

-- As much of a name as fits into half the panel.
local function short(name)
    local width, cut = 0, nil
    for at, c in utf8.codes(name, true) do
        width = width + (c > 0x2000 and 2 or 1)
        if width > 24 then cut = at; break end
    end
    return cut and name:sub(1, cut - 1) .. "…" or name
end

local CELLS = 16
-- The part of `list` to show now, as a grid; make(entry) returns { text, widget }.
local function sheets(list, make)
    local n = math.max(1, math.ceil(#list / CELLS))
    sheet = math.min(sheet, n)
    local cells = {}
    for i = (sheet - 1) * CELLS + 1, math.min(sheet * CELLS, #list) do cells[#cells + 1] = make(list[i]) end
    grid(cells)
    if n == 1 then return end
    local nav = ui.make(scr.tree, "HorizontalBox")
    local a = smallButton("上一页", function() sheet = math.max(1, sheet - 1) end)
    local b = smallButton("下一页", function() sheet = math.min(n, sheet + 1) end)
    if a then ui.hadd(nav, a, { 0, 0, 10, 0 }) end
    if b then ui.hadd(nav, b, { 0, 0, 16, 0 }) end
    ui.hadd(nav, ui.text(scr.tree, sheet .. " / " .. n, 16, { color = C.grey }))
    ui.vadd(scr.body, nav, { 0, 8, 0, 0 })
end

local function pageGive()
    heading("给 " .. tostring(giveTo.name) .. " 东西")
    local function done(ok, why, what) message = ok and ("已送出" .. what) or why end
    local have = api.give.credits()
    local h = ui.make(scr.tree, "HorizontalBox")
    ui.hadd(h, ui.text(scr.tree, "信用币　" .. have, 18), { 0, 0, 12, 0 }, "left", "center", 1)
    for _, n in ipairs({ 100, 500, have }) do
        if n > 0 and n <= have then
            local b = smallButton(n == have and "全部" or tostring(n), function()
                local ok, why = api.give.giveCredits(giveTo.id, giveTo.name, n)
                done(ok, why, " " .. n .. " 信用币")
            end, { w = 110 })
            if b then ui.hadd(h, b, { 8, 0, 0, 0 }) end
        end
    end
    ui.vadd(scr.body, ui.sized(scr.tree, h, nil, ROW_H), { 0, 0, 0, 8 })
    local items = api.give.items()
    if #items == 0 then line("背包是空的。", C.grey) end
    sheets(items, function(it)
        return { short(it.name) .. (it.count > 1 and (" ×" .. it.count) or ""), smallButton("给 1 个", function()
            local ok, why = api.give.give(giveTo.id, giveTo.name, it.path)
            done(ok, why, "「" .. it.name .. "」")
        end, { w = 110 }) }
    end)
end

local FRIEND_STATE = { [0] = "", "　在玩", "　开着 VBMP" }
local function pageInvite()
    heading("邀请好友")
    local list = api.inviteList()
    if not list then
        line("正在读取 Steam 好友…", C.grey)
    elseif #list == 0 then
        line("现在没有在线的 Steam 好友。", C.grey)
    else
        sheets(list, function(f)
            local sent = api.invited(f.id)
            return { short(f.name) .. (FRIEND_STATE[f.state] or ""),
                smallButton(sent and "已邀请" or "邀请", function() if not sent then api.invite(f.id) end end, { w = 110 }) }
        end)
    end
    line("好友会收到一条 Steam 邀请，点了就会启动游戏并加入。开着 VBMP 在主菜单的好友会直接看到弹窗。好友也要装 VBMP。", C.grey, 15, 12)
end

local function pageInvited()
    heading("好友邀请")
    line(invitedBy.name .. " 邀请你一起玩", C.lime, 24, 10)
    line("加入后会进入对方正在玩的那一局，你自己的存档不会被改动。", C.grey, 16, 8)
    local h = ui.make(scr.tree, "HorizontalBox")
    local a = smallButton("加入", function() api.join(invitedBy.id); page = "team" end, { w = 200 })
    local b = smallButton("以后再说", function() M.close() end, { w = 200 })
    if a then ui.hadd(h, a, { 0, 0, 14, 0 }) end
    if b then ui.hadd(h, b) end
    ui.vadd(scr.body, h, { 0, 24, 0, 8 })
end

local function pageJoin()
    heading("加入好友")
    local fr = api.friends()
    if fr.state == "error" then
        line(fr.error or "读取好友失败", C.red)
    elseif fr.state ~= "ok" then
        line("正在读取 Steam 好友…", C.grey)
    else
        if #fr.hosts == 0 then line("现在没有好友在开房。让好友先点「开房」，再点下面的「刷新」。", C.grey) end
        for i = 1, math.min(#fr.hosts, 6) do
            local f = fr.hosts[i]
            row(ui.text(scr.tree, f.name .. (f.invited and "　邀请了你" or ""), 20), { smallButton("加入", function()
                api.join(f.id)
                page = "team"
            end) })
        end
        for i = 1, math.min(#fr.playing, 4) do
            line(fr.playing[i].name .. "　在玩，还没有开房", C.grey)
        end
    end
    local h = ui.make(scr.tree, "HorizontalBox")
    local a = smallButton("刷新", function() api.refreshFriends() end)
    local b = smallButton("自动加入", function() api.join(nil); page = "team" end)
    if a then ui.hadd(h, a, { 0, 0, 10, 0 }) end
    if b then ui.hadd(h, b, { 0, 0, 10, 0 }) end
    local on = api.invitesOn()
    local c = smallButton(on and "好友开房提醒：开" or "好友开房提醒：关", function() api.setInvites(not on) end, { w = 260 })
    if c then ui.hadd(h, c) end
    ui.vadd(scr.body, h, { 0, 14, 0, 8 })
    line("加入后会进入房主正在玩的那一局，并复制一份房主的武器和背包。你自己的存档不会被改动，局外收获在你回到主菜单时带回。", C.grey, 15)
end

local function pageBackups()
    heading("存档备份")
    line("每次开房或加入之前都会自动备份。恢复以前，会把现在的存档也备份一次。", C.grey, 15)
    local list = api.backups()
    if #list == 0 then line("还没有备份。", C.grey) end
    for i = 1, math.min(#list, 7) do
        local b = list[i]
        row(ui.text(scr.tree, b.label, 18), { smallButton("恢复", function()
            local ok, err = api.restore(b.file)
            message = ok and ("已恢复：" .. b.label) or ("恢复失败：" .. tostring(err))
        end, { key = "restore" .. b.file, sure = "确认恢复", red = asking == "restore" .. b.file }) })
    end
end

local HELP = {
    { "倒地", "血量归零后还能撑一下，再挨一下就倒地：走得很慢，但还能开枪。" },
    { "救队友", "走到倒地的队友身边，按住 E（手柄 X）3 秒。全队倒地才算失败。" },
    { "标记", "按一下鼠标中键（手柄：十字键下按两次），队友会看到你指的位置。" },
    { "快捷短语", "按住鼠标中键（手柄：十字键下），移动鼠标或右摇杆选一句，松开发送。" },
    { "给东西", "「队伍」里点队友旁边的「给东西」，背包里的模组和信用币都能给。" },
    { "快捷键", "Ctrl+Shift+H 开房　J 加入　L 离开　U 显示或隐藏联机信息" },
}

local function pageHelp()
    heading("帮助与日志")
    for _, h in ipairs(HELP) do
        line(h[1], C.lime, 17, 6)
        line(h[2], C.white, 16, 0)
    end
    local b = smallButton("打包日志", function() api.exportLogs(); message = "正在打包日志…" end, { w = 200 })
    if b then ui.vadd(scr.body, b, { 0, 18, 0, 4 }, "left") end
    line("联机出问题时点它，会在桌面生成一个压缩包，发给开发者就行。", C.grey, 15)
    local ok, path = api.exportResult()
    if ok ~= nil and message == "正在打包日志…" then message = "" end
    if ok == true then line("已放到桌面：" .. (tostring(path):match("[^\\]+$") or tostring(path)), C.lime)
    elseif ok == false then line("打包失败：" .. tostring(path), C.red) end
end

---------------------------------------------------------------------------------------------
-- the screen

local function versionText()
    local v, upd = api.version()
    local s = "VBMP " .. (v or "开发版")
    if upd and upd.state == "updated" then s = s .. "　" .. tostring(upd.detail)
    elseif upd and upd.state == "error" then s = s .. "　检查更新失败"
    elseif upd and (upd.state == "checking" or upd.state == "downloading") then s = s .. "　正在检查更新…" end
    return s
end

-- What decides the layout; numbers that change all the time are written into scr.live instead.
local function signature(t)
    local parts = { page, message, tostring(asking), versionText(), tostring(api.inMenu()), api.carryMessage() or "" }
    if t then
        parts[#parts + 1] = t.mode .. tostring(t.failed)
        for _, m in ipairs(t.members) do parts[#parts + 1] = tostring(m.id) .. tostring(m.name) .. tostring(m.host) end
    end
    if page == "give" then
        parts[#parts + 1] = giveTo.id .. ":" .. sheet .. ":" .. api.give.credits()
        for _, it in ipairs(api.give.items()) do parts[#parts + 1] = it.path .. it.count end
    elseif page == "invite" then
        parts[#parts + 1] = tostring(sheet)
        for _, f in ipairs(api.inviteList() or { { id = 0, state = 9 } }) do
            parts[#parts + 1] = f.id .. ":" .. f.state .. tostring(api.invited(f.id))
        end
    elseif page == "join" then
        parts[#parts + 1] = tostring(api.invitesOn())
        local fr = api.friends()
        parts[#parts + 1] = tostring(fr.state) .. tostring(fr.error)
        for _, f in ipairs(fr.hosts or {}) do parts[#parts + 1] = "h" .. f.id .. f.name .. tostring(f.invited) end
        for _, f in ipairs(fr.playing or {}) do parts[#parts + 1] = "p" .. f.id end
    elseif page == "backups" then
        for _, b in ipairs(api.backups()) do parts[#parts + 1] = b.file end
    elseif page == "help" then
        local ok, path = api.exportResult()
        parts[#parts + 1] = tostring(ok) .. tostring(path)
    end
    return table.concat(parts, "|")
end

local function build(t)
    ui.forget(scr.addrs)
    scr.addrs, scr.live = {}, {}
    scr.left:ClearChildren()
    scr.body:ClearChildren()

    local function tab(id, label) leftButton((button(">> " .. label, function() page, sheet = id, 1 end)), page == id) end
    if t then
        tab("team", "队伍")
        if api.canInvite() then tab("invite", "邀请好友") end
        leftButton((sureButton("leave", ">> 离开联机", t.mode == "host" and ">> 确认关闭房间" or ">> 确认离开", function()
            api.leave()
            message = "已离开联机"
            page = "join"
            api.refreshFriends()
        end, { red = true })))
    else
        leftButton((button(">> 开房", function()
            if api.inMenu() then
                M.close()
                api.hostAfterContinue()                       -- into our own world, then host
            else
                api.host()
                page = "team"
            end
        end)))
        tab("join", "加入好友")
        if api.inMenu() then tab("backups", "存档备份") end
    end
    tab("help", "帮助与日志")
    leftButton((button(">> 返回", function() M.close() end)))
    ui.vadd(scr.left, ui.text(scr.tree, versionText(), 14, { color = C.grey, wrap = 330 }), { 4, 26, 0, 0 }, "left")

    if page == "team" and t then pageTeam(t)
    elseif page == "give" then pageGive()
    elseif page == "invite" then pageInvite()
    elseif page == "invited" then pageInvited()
    elseif page == "backups" then pageBackups()
    elseif page == "help" then pageHelp()
    else pageJoin() end
    local carry = api.carryMessage()
    if carry and page ~= "help" then line(carry, C.lime, 15, 12) end
    if message ~= "" then line(message, C.yellow, 17, 12) end
end

local function setLive(w, str, color)
    if not valid(w) then return end
    local key = w:GetAddress()
    if scr.shown[key] == str then return end
    scr.shown[key] = str
    w:SetText(FText(str))
    if color then ui.color(w, color) end
end

local function refresh()
    local t = api.team()
    if t then
        t.text = t.detail or (#t.members > 1 and "联机中 · " .. #t.members .. " 人") or STATES[t.state] or t.state
    end
    if (page == "team" or page == "give" or page == "invite") and not t then page = "join" end
    if (page == "join" or page == "invited") and t then page = "team" end
    if page == "give" then                                        -- the teammate left
        local here = false
        for _, m in ipairs(t.members) do here = here or m.id == giveTo.id end
        if not here then page = "team" end
    end
    local sig = signature(t)
    if sig ~= scr.sig then
        scr.sig = sig
        scr.shown = {}
        build(t)
    end
    if t and scr.live.state then
        setLive(scr.live.state, t.text, t.failed and C.red or C.lime)
        for _, m in ipairs(t.members) do
            local l = scr.live.members[m.id]
            if l then
                local s, c = memberState(m)
                setLive(l.state, s, c)
                setLive(l.ping, m.ping and string.format("%d ms", math.floor(m.ping + 0.5)) or "")
            end
        end
    end
end

function M.open(which)
    if scr then return end
    local w, tree, canvas = ui.newScreen()
    if not w then log("no screen: the game's root widget is not ready"); return end
    -- the level (or the menu's scene) stays visible behind it, blurred and darkened like the
    -- game's pause menu
    local blur = ui.make(tree, "BackgroundBlur")
    pcall(function() blur:SetBlurStrength(api.inMenu() and 4 or 12) end)
    ui.place(canvas, blur, { 0, 0, 1, 1 })
    ui.place(canvas, ui.image(tree, nil, nil, { R = 0, G = 0, B = 0, A = api.inMenu() and 0.35 or 0.6 }), { 0, 0, 1, 1 })
    local grid = ui.own(ui.PATHS.grid)
    if grid then ui.place(canvas, grid, { 0, 0, 1, 1 }) end
    ui.place(canvas, ui.text(tree, "联机", 46, { face = "BoldItalic", spacing = 200 }), { 0, 0 }, nil, { LEFT_X, TOP_Y - 110 })
    local left = ui.make(tree, "VerticalBox")
    ui.place(canvas, left, { 0, 0 }, nil, { LEFT_X, TOP_Y })
    local body = ui.make(tree, "VerticalBox")
    ui.place(canvas, ui.frame(tree, body), { 0, 0 }, nil, { PANEL_X, PANEL_Y }, { PANEL_W, PANEL_H })
    if not ui.push(w) then log("the screen could not be opened"); return end
    scr = { w = w, tree = tree, left = left, body = body, addrs = {}, live = {}, shown = {}, sig = nil, age = 0,
        pc = ui.controller():GetAddress() }
    asking, message = nil, ""
    page = which or (api.team() and "team" or "join")
    if page == "join" then api.refreshFriends() end
    refresh()
    log("co-op screen opened")
end

local function forgetScreen()
    ui.forget(scr.addrs)
    scr = nil
end

function M.close()
    if not scr then return end
    local w = scr.w
    forgetScreen()
    if valid(w) then pcall(function() w:DeactivateWidget() end) end
end

function M.isOpen() return scr ~= nil end

-- A friend's invitation, over the main menu. False when it cannot be shown there now.
function M.invited(friend)
    if not scr and ui.className(ui.activeScreen()) ~= "WBP_LimaMainMenu_C" then return false end
    invitedBy = friend
    if scr then page, message, asking = "invited", "", nil else M.open("invited") end
    return scr ~= nil
end

---------------------------------------------------------------------------------------------
-- loop

local function tick()
    ticks = ticks + 1
    local clicked = ui.poll(function(_, err) message = "操作失败：" .. tostring(err):gsub("^.-:%d+: ", "") end)
    if not clicked and ticks % SLOW ~= 0 then return end
    local root = ui.root()
    if not root then
        if scr then forgetScreen() end                            -- between two levels
        return
    end
    local active = ui.activeScreen(root)
    if scr then
        scr.age = scr.age + 1
        local pc = ui.controller()
        if not pc or pc:GetAddress() ~= scr.pc then M.close(); return end      -- another level: never stay on top of it
        local ours = active and active:GetAddress() == scr.w:GetAddress()
        if ours then scr.seen = true
        elseif scr.seen or scr.age > 20 then forgetScreen(); return end           -- closed with Esc
        refresh()
    elseif active then
        addEntry(active)
    end
end

function M.start(a)
    api = a
    ui.init(a.log)
    LoopInGameThreadWithDelay(POLL_MS, function()
        if not enabled then return end
        local ok, err = pcall(tick)
        if not ok then
            M.errors = (M.errors or 0) + 1
            log("error " .. M.errors .. ": " .. tostring(err))
            pcall(M.close)
            scr = nil
            -- the hotkeys still work; do not fill the log
            if M.errors >= 5 then enabled = false; log("co-op screen off") end
        end
    end)
end

return M
