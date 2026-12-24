-- Screens and widgets in the game's own look (user, 2026-12-24: "我还要做游戏内的ui，不要外置ui").
-- Everything here is one of the game's own widgets or one of its textures and fonts; nothing is
-- drawn beside the game.
--
-- Checked in the game on 2026-12-24 (build 26948067, research/phase5-02-native-ui.md):
--   * a full screen: WidgetBlueprintLibrary.Create with the C++ class VB_CommonActivatableWidget
--     gives an empty screen (WidgetTree without a root, bIsBackHandler = true). Give it a root, then
--     VB_RootWidget.PushInstancedWidgetToMenuStack(w): it is the active screen on the next frame,
--     what was there before is hidden and comes back when ours is deactivated (Esc or
--     DeactivateWidget). Works on top of the main menu and of the pause menu.
--   * WBP_BasicButton_C: the text is ButtonText + PreConstruct(false); a click runs BP_OnClicked,
--     which can be hooked. The colours come from its Style class.
--   * frame of the "message from the developer" box: T_UI_ButtonFrame_L / _R as box brushes with a
--     margin of 0.42 on the outer side.
-- Clicks are only noted in the hook and handled in M.poll(): creating widgets inside a Blueprint
-- hook deadlocks the game thread (CLAUDE.md).

local M = {}

local loading = require("loading")

local UI = "/Game/ProjectLima/UI/"
local TEX = "/Game/ProjectLima/Textures/UI/"
local BUTTON = UI .. "CommonUI/Buttons/WBP_BasicButton.WBP_BasicButton_C"
local STYLE_RED = UI .. "CommonUI/Styles/BasicButton/UI_STY_BasicRedTintButton.UI_STY_BasicRedTintButton_C"
local GRID = UI .. "Widgets/Frames/WBP_GridFrame_01.WBP_GridFrame_01_C"
local NOTE = UI .. "Widgets/Notifications/NotificationPlayer/WBP_Notification_GenericText.WBP_Notification_GenericText_C"
local FRAME_L = TEX .. "Elements/T_UI_ButtonFrame_L.T_UI_ButtonFrame_L"
local FRAME_R = TEX .. "Elements/T_UI_ButtonFrame_R.T_UI_ButtonFrame_R"
local THIN = TEX .. "Frames/T_UI_Frame_ThinRectangle.T_UI_Frame_ThinRectangle"
local FONT_TITLE = UI .. "Fonts/Bender/Bender-Regular.Bender-Regular"
local SCREEN = "/Script/VOIDBREAKER.VB_CommonActivatableWidget"

M.PATHS = { button = BUTTON, red = STYLE_RED, grid = GRID, note = NOTE, thin = THIN }
M.BUTTON_W, M.BUTTON_H = 300, 60           -- the size box around the game's own menu buttons

local HALIGN = { fill = 0, left = 1, center = 2, right = 3 }
local VALIGN = { fill = 0, top = 1, center = 2, bottom = 3 }
M.VISIBLE, M.COLLAPSED, M.NO_HIT = 0, 1, 3

local function rgba(r, g, b, a) return { R = r, G = g, B = b, A = a or 1 } end
-- linear colours; lime is the game's accent (SchematicPing, the notification box, the cursor)
M.COLOR = {
    white = rgba(1, 1, 1), grey = rgba(0.45, 0.47, 0.5), lime = rgba(0.58, 1, 0), red = rgba(1, 0.12, 0.08),
    yellow = rgba(1, 0.62, 0.08), blue = rgba(0.12, 0.5, 1), dark = rgba(0.004, 0.005, 0.007, 0.6),
}

local log = function() end
local counter, owner = 0, "VBMP"
local natives = {}
local clicks = {}            -- widget address -> { name, fn }
local queue = {}
local hooked = nil           -- address of the hooked BP_OnClicked

local function valid(o) return type(o) == "userdata" and o:IsValid() end
M.valid = valid

-- owner: the start of our widgets' names. Two mods use this file, each in its own Lua state.
function M.init(l, name) log, owner = l, name or owner end

local function native(class)
    if not valid(natives[class]) then natives[class] = StaticFindObject("/Script/UMG." .. class) end
    return natives[class]
end

local function lib() return StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary") end

function M.controller()
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local gi = FindFirstOf("GI_LimaGameInstance_C")
    if not valid(gs) or not valid(gi) then return nil end
    local pc = gs:GetPlayerController(gi, 0)
    return valid(pc) and pc or nil
end

-- The game's root widget (UVB_RootWidget) and what its menu stack shows now.
function M.root()
    local pc = M.controller()
    local statics = StaticFindObject("/Script/VOIDBREAKER.Default__PL_GameStatics")
    if not pc or not valid(statics) then return nil end
    local r = statics:GetRootWidget(pc)
    return valid(r) and r or nil
end

function M.activeScreen(root)
    root = root or M.root()
    if not root then return nil end
    local stack = root.MenuStack
    if not valid(stack) then return nil end
    local w = stack:GetActiveWidget()
    return valid(w) and w or nil
end

function M.className(o)
    if not valid(o) then return "" end
    local c = o:GetClass()
    return valid(c) and c:GetFName():ToString() or ""
end

-- The main menu's play menu (WBP_PlayMenu_C, the one with Continue) once it is the screen shown.
-- Continue first plays an animation, and that stands still while another screen covers the menu:
-- a client that joined from our co-op screen stayed in the main menu for good (dual test
-- 2026-12-24). So whatever covers it is closed, and this returns nil until it is on top.
function M.playMenu()
    local top = M.activeScreen()
    if not top then return nil end
    local inner = nil
    if M.className(top) == "WBP_LimaMainMenu_C" then
        inner = valid(top.ParentStack) and top.ParentStack:GetActiveWidget() or nil
        if not valid(inner) then return nil end
        if M.className(inner) == "WBP_PlayMenu_C" then return inner end
    end
    (inner or top):DeactivateWidget()
    return nil
end

---------------------------------------------------------------------------------------------
-- making widgets. tree = the WidgetTree of the widget they end up in.

function M.make(tree, class)
    counter = counter + 1
    return StaticConstructObject(native(class), tree, FName(owner .. "_" .. class .. "_" .. counter))
end

-- One of the game's widgets; nil while its class is still loading.
function M.own(path)
    local cls = loading.get(path)
    local pc = M.controller()
    if not cls or not pc then return nil end
    local w = lib():Create(pc, cls, pc)
    return valid(w) and w or nil
end

local function pad(slot, p)
    if p then pcall(function() slot:SetPadding({ Left = p[1] or 0, Top = p[2] or 0, Right = p[3] or 0, Bottom = p[4] or 0 }) end) end
end

function M.align(slot, h, v)
    if h then pcall(function() slot:SetHorizontalAlignment(HALIGN[h]) end) end
    if v then pcall(function() slot:SetVerticalAlignment(VALIGN[v]) end) end
end

-- p = { left, top, right, bottom }; fill = share of the free space
local function addTo(fn, box, w, p, h, v, fill)
    local s = box[fn](box, w)
    pad(s, p)
    M.align(s, h, v)
    if fill then pcall(function() s:SetSize({ Value = fill, SizeRule = 1 }) end) end
    return s
end
function M.vadd(box, w, p, h, v, fill) return addTo("AddChildToVerticalBox", box, w, p, h, v, fill) end
function M.hadd(box, w, p, h, v, fill) return addTo("AddChildToHorizontalBox", box, w, p, h, v or "center", fill) end
function M.oadd(box, w, p, h, v) return addTo("AddChildToOverlay", box, w, p, h, v) end

-- a = anchor {x, y} or {x0, y0, x1, y1}; al = alignment; pos; size (nil = as big as its content)
function M.place(canvas, w, a, al, pos, size, z)
    local s = canvas:AddChildToCanvas(w)
    s:SetAnchors({ Minimum = { X = a[1], Y = a[2] }, Maximum = { X = a[3] or a[1], Y = a[4] or a[2] } })
    s:SetAlignment({ X = al and al[1] or 0, Y = al and al[2] or 0 })
    if a[3] then
        s:SetOffsets({ Left = pos and pos[1] or 0, Top = pos and pos[2] or 0, Right = size and size[1] or 0, Bottom = size and size[2] or 0 })
    else
        s:SetPosition({ X = pos and pos[1] or 0, Y = pos and pos[2] or 0 })
        if size then s:SetSize({ X = size[1], Y = size[2] }) else s:SetAutoSize(true) end
    end
    if z then s:SetZOrder(z) end
    return s
end

function M.color(t, c) pcall(function() t:SetColorAndOpacity({ SpecifiedColor = c, ColorUseRule = 0 }) end) end

-- opts: color, wrap (width), face ("Bold", "BoldItalic", "Regular"), spacing, justify (0 left, 1 centre)
function M.text(tree, str, size, opts)
    opts = opts or {}
    local t = M.make(tree, "TextBlock")
    t:SetText(FText(str))
    pcall(function()
        local f = t.Font
        local obj = loading.get(FONT_TITLE)
        if obj then f.FontObject = obj; f.TypefaceFontName = FName(opts.face or "Bold") end
        f.Size = size or 16
        f.LetterSpacing = opts.spacing or 0
        t:SetFont(f)
    end)
    if opts.color then M.color(t, opts.color) end
    if opts.wrap then pcall(function() t:SetAutoWrapText(true); t.WrapTextAt = opts.wrap; t:SetWrapTextAt(opts.wrap) end) end
    if opts.justify then pcall(function() t:SetJustification(opts.justify) end) end
    return t
end

function M.sized(tree, w, width, height)
    local s = M.make(tree, "SizeBox")
    if width then s:SetWidthOverride(width) end
    if height then s:SetHeightOverride(height) end
    if w then s:SetContent(w) end
    return s
end

-- A border drawn with one of the game's textures as a box brush.
-- margin = { left, top, right, bottom } as a share of the texture
function M.image(tree, path, margin, tint)
    local b = M.make(tree, "Border")
    local tex = path and loading.get(path)
    pcall(function()
        local br = b.Background
        if tex then br.ResourceObject = tex end
        if margin then
            br.DrawAs = 1                                                   -- ESlateBrushDrawType::Box
            br.Margin.Left, br.Margin.Top, br.Margin.Right, br.Margin.Bottom = margin[1], margin[2], margin[3], margin[4]
        end
        b:SetBrush(br)
    end)
    if tint then pcall(function() b:SetBrushColor(tint) end) end
    return b
end

-- The bracket frame of the main menu's boxes around `content`, on a dark ground.
function M.frame(tree, content)
    local o = M.make(tree, "Overlay")
    local ground = M.image(tree, nil, nil, M.COLOR.dark)
    M.oadd(o, ground, { 26, 12, 26, 12 }, "fill", "fill")           -- inside the cut corners
    M.oadd(o, M.sized(tree, M.image(tree, FRAME_L, { 0.42, 0, 0, 0 }), 106), nil, "left", "fill")
    M.oadd(o, M.sized(tree, M.image(tree, FRAME_R, { 0, 0, 0.42, 0 }), 106), nil, "right", "fill")
    M.oadd(o, content, { 46, 34, 46, 34 }, "fill", "fill")
    return o
end

---------------------------------------------------------------------------------------------
-- buttons

-- The class (and with it our hook) could be collected and loaded again: hook whatever is there now.
local function hookClicks()
    local fn = StaticFindObject(BUTTON .. ":BP_OnClicked")
    if not valid(fn) or fn:GetAddress() == hooked then return end
    local ok, err = pcall(RegisterHook, BUTTON .. ":BP_OnClicked", function(self)
        local b = self:get()
        if not valid(b) then return end
        local c = clicks[b:GetAddress()]
        if c and c.name == b:GetFName():ToString() then queue[#queue + 1] = c end
    end)
    hooked = fn:GetAddress()
    log("ui: button hook " .. (ok and "ok" or ("FAILED " .. tostring(err))))
end

function M.setLabel(b, label)
    b.ButtonText = FText(label)
    b:PreConstruct(false)
end

-- opts: red, w, h. Returns the button in its size box, and the button itself; nil while loading.
function M.button(tree, label, onClick, opts)
    opts = opts or {}
    local b = M.own(BUTTON)
    if not b then return nil end
    hookClicks()
    if opts.red then
        local style = loading.get(STYLE_RED)
        if style then pcall(function() b:SetStyle(style) end) end
    end
    M.setLabel(b, label)
    clicks[b:GetAddress()] = { name = b:GetFName():ToString(), fn = onClick, label = label }
    return M.sized(tree, b, opts.w or M.BUTTON_W, opts.h or M.BUTTON_H), b
end

-- Forget the buttons of a screen that is gone (their addresses will be used again).
function M.forget(list)
    for _, a in ipairs(list) do clicks[a] = nil end
end

-- Handle the clicks noted since the last call. onError(label, err)
function M.poll(onError)
    if #queue == 0 then return false end
    local q = queue
    queue = {}
    for _, c in ipairs(q) do
        local ok, err = pcall(c.fn)
        if not ok then
            log("ui: [" .. tostring(c.label) .. "] FAILED: " .. tostring(err))
            if onError then pcall(onError, c.label, err) end
        end
    end
    return true
end

---------------------------------------------------------------------------------------------
-- screens

-- An empty full screen of the game: returns the widget, its tree and its root canvas.
function M.newScreen()
    local pc = M.controller()
    local cls = StaticFindObject(SCREEN)
    if not pc or not valid(cls) then return nil end
    local w = lib():Create(pc, cls, pc)
    if not valid(w) then return nil end
    w.bNeedsMouseCursor = true
    local canvas = M.make(w.WidgetTree, "CanvasPanel")
    w.WidgetTree.RootWidget = canvas
    return w, w.WidgetTree, canvas
end

function M.push(w)
    local root = M.root()
    if not root then return false end
    root:PushInstancedWidgetToMenuStack(w)
    return true
end

-- Put `box` into a VerticalBox right after its child number `after` (1-based), laid out like that
-- one. Widgets can only be added at the end, so the ones below are taken out and added again.
function M.insertAfter(vbox, after, box)
    local function layout(w)
        local s = w.Slot
        return { p = { s.Padding.Left, s.Padding.Top, s.Padding.Right, s.Padding.Bottom },
            h = s.HorizontalAlignment, v = s.VerticalAlignment, value = s.Size.Value, rule = s.Size.SizeRule }
    end
    local function add(w, l)
        local s = vbox:AddChildToVerticalBox(w)
        pad(s, l.p)
        s:SetHorizontalAlignment(l.h)
        s:SetVerticalAlignment(l.v)
        s:SetSize({ Value = l.value, SizeRule = l.rule })
    end
    local below = {}
    for i = after, vbox:GetChildrenCount() - 1 do
        local c = vbox:GetChildAt(i)
        below[#below + 1] = { c, layout(c) }
    end
    add(box, layout(vbox:GetChildAt(after - 1)))
    for _, b in ipairs(below) do add(b[1], b[2]) end
end

return M
