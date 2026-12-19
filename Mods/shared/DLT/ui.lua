-- DLT.UI — build UMG widgets at runtime from Lua, using the game's own
-- Button_Default / Text_Default classes so mod UI matches the game's style.
-- Clicks and value changes are detected by polling (UE4SS can't bind Lua to delegates).
local Core = require("DLT.core")
local log = Core.logger("DLT.UI")

local UI = {}

-- World generation: bumped right before every map load (RegisterLoadMapPreHook, see end of file).
-- Every widget we made belongs to the world it was made in; after a map load it is garbage
-- collected and its Lua handle points at freed memory. Calling ANY method on it, even IsValid,
-- reads that memory (UE4SS crashes in UObjectBase::GetInternalIndex). So anything that keeps
-- widgets records UI.gen when it gets them and drops them, untouched, once UI.gen moves on.
UI.gen = 0
local worldListeners = {}
-- fn() runs right before a map load, while the old world is still alive.
function UI.onWorldChange(fn) worldListeners[#worldListeners + 1] = fn end
function UI.alive(gen) return gen == UI.gen end

-- cached per world by Core.find; Blueprint classes may not be loaded yet: Core.load asks the asset registry once.
local function class(path)
    local c = Core.load(path)
    if not c then log("class not found: %s", path) end
    return c
end
UI.class = class

UI.C = {
    UserWidget    = "/Script/UMG.UserWidget",
    WidgetTree    = "/Script/UMG.WidgetTree",
    Canvas        = "/Script/UMG.CanvasPanel",
    VBox          = "/Script/UMG.VerticalBox",
    HBox          = "/Script/UMG.HorizontalBox",
    Scroll        = "/Script/UMG.ScrollBox",
    Border        = "/Script/UMG.Border",
    Spacer        = "/Script/UMG.Spacer",
    SizeBox       = "/Script/UMG.SizeBox",
    Slider        = "/Script/UMG.Slider",
    CheckBox      = "/Script/UMG.CheckBox",
    Combo         = "/Script/UMG.ComboBoxString",
    EditText      = "/Script/UMG.EditableTextBox",
    TextBlock     = "/Script/UMG.TextBlock",
    GameButton    = "/Game/UI/Utility/Button_Default.Button_Default_C",
    GameText      = "/Game/UI/Utility/Text_Default.Text_Default_C",
}

function UI.new(classPath, outer)
    local c = class(classPath)
    if not c then return nil end
    local o = StaticConstructObject(c, outer)
    if not (o and o:IsValid()) then log("construct failed: %s", classPath); return nil end
    return o
end

----------------------------------------------------------------- root window
-- Returns { widget = UserWidget, tree = WidgetTree, root = CanvasPanel }
function UI.createRoot()
    local pc = Core.playerController()
    if not pc then log("no PlayerController"); return nil end
    local uw = Core.wbl():Create(pc, class(UI.C.UserWidget), pc)
    if not (uw and uw:IsValid()) then log("UserWidget create failed"); return nil end
    local tree = uw.WidgetTree
    if not (tree and tree:IsValid()) then
        tree = UI.new(UI.C.WidgetTree, uw)
        uw.WidgetTree = tree
    end
    local root = UI.new(UI.C.Canvas, tree)
    tree.RootWidget = root
    return { widget = uw, tree = tree, root = root }
end

----------------------------------------------------------------- basic widgets
-- Copies srcFont onto target, then resizes target's OWN copy. (Reading .Font from another
-- widget gives a reference into that widget; changing it would alter the game's own UI.)
function UI.setFont(target, srcFont, size)
    pcall(function()
        if srcFont then target:SetFont(srcFont) end
        if size then
            local own = target.Font
            own.Size = size
            target:SetFont(own)
        end
    end)
end

function UI.text(tree, str, size, color)
    local t = UI.new(UI.C.GameText, tree) or UI.new(UI.C.TextBlock, tree)
    t:SetText(FText(str or ""))
    if size then UI.setFont(t, nil, size) end
    if color then t:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end
    return t
end

----------------------------------------------------------------- button template
-- The game sets its button look per instance in the widget designer, so a fresh
-- Button_Default_C is plain white. We copy style + label font from a real game button.
local template = nil
local readSlot, writeSlot -- defined below, used by UI.button
function UI.setTemplate(button)
    if not (button and button:IsValid()) then return end
    local label = button:GetChildAt(0)
    template = { button = button, label = (label and label:IsValid()) and label or nil }
end

local function findTemplate()
    if template and template.button:IsValid() then return template end
    for _, b in ipairs(FindAllOf("Button_Default_C") or {}) do
        if b:IsValid() and b:GetChildAt(0) and b:GetChildAt(0):IsValid() then
            UI.setTemplate(b)
            return template
        end
    end
    return nil
end

function UI.applyButtonStyle(b, label, size)
    local tpl = findTemplate()
    if not tpl then return false end
    pcall(function() b:SetStyle(tpl.button.WidgetStyle) end)
    pcall(function() b:SetBackgroundColor(tpl.button.BackgroundColor) end)
    pcall(function() b:SetColorAndOpacity(tpl.button.ColorAndOpacity) end)
    if label and tpl.label then
        UI.setFont(label, tpl.label.Font, size)
        pcall(function() label:SetColorAndOpacity(tpl.label.ColorAndOpacity) end)
        pcall(function() label:SetJustification(tpl.label.Justification) end)
    end
    return true
end

function UI.button(tree, label, size, padX, padY)
    local b = UI.new(UI.C.GameButton, tree)
    if not b then return nil end
    local t = UI.text(tree, label, size)
    local slot = b:AddChild(t)
    b.__label = t
    UI.applyButtonStyle(b, t, size)
    -- inner padding: copy the game's label slot when we have a template, else use ours
    local tpl = findTemplate()
    local copied = false
    if tpl and tpl.label and not padX then
        local ok, info = pcall(readSlot, tpl.label.Slot)
        if ok and info.pad then writeSlot(slot, info); copied = true end
    end
    if not copied then
        pcall(function() slot:SetPadding({ Left = padX or 18, Top = padY or 8, Right = padX or 18, Bottom = padY or 8 }) end)
    end
    return b
end

-- Tints a button to show it is selected (used for list items).
function UI.setSelected(b, on, accent)
    if not (b and b:IsValid()) then return end
    pcall(function()
        b:SetBackgroundColor(on and (accent or { R = 0.25, G = 0.66, B = 0.10, A = 1 }) or { R = 1, G = 1, B = 1, A = 1 })
    end)
end

-- Inserts child right after anchor in its panel. InsertChildAt isn't callable at
-- runtime, so later siblings are removed and re-added with their slot layout kept.
readSlot = function(s)
    local out = {}
    pcall(function() local p = s.Padding; out.pad = { Left = p.Left, Top = p.Top, Right = p.Right, Bottom = p.Bottom } end)
    pcall(function() out.h = s.HorizontalAlignment end)
    pcall(function() out.v = s.VerticalAlignment end)
    pcall(function() local z = s.Size; out.size = { Value = z.Value, SizeRule = z.SizeRule } end)
    return out
end
writeSlot = function(s, o)
    if not (s and s:IsValid()) then return end
    if o.pad then pcall(function() s:SetPadding(o.pad) end) end
    if o.h then pcall(function() s:SetHorizontalAlignment(o.h) end) end
    if o.v then pcall(function() s:SetVerticalAlignment(o.v) end) end
    if o.size then pcall(function() s:SetSize(o.size) end) end
end
UI.readSlot, UI.writeSlot = readSlot, writeSlot

function UI.insertAfter(parent, anchor, child)
    local idx = parent:GetChildIndex(anchor)
    local count = parent:GetChildrenCount()
    local later = {}
    for i = idx + 1, count - 1 do
        local c = parent:GetChildAt(i)
        table.insert(later, { w = c, slot = readSlot(c.Slot) })
    end
    for _, e in ipairs(later) do parent:RemoveChild(e.w) end
    local slot = parent:AddChild(child)
    writeSlot(slot, readSlot(anchor.Slot))
    for _, e in ipairs(later) do writeSlot(parent:AddChild(e.w), e.slot) end
    return slot, idx + 1
end

----------------------------------------------------------------- menu buttons
-- Adds a game-styled button right after the menu's Settings button. With opts.pair, DLT
-- buttons share one row (keeps the main menu from overflowing the screen); works whichever
-- DLT mod injects first, since each mod runs in its own Lua state.
local DLT_LABELS = { MODS = true, MULTIPLAYER = true, Mods = true, Multiplayer = true }

local function labelOf(w)
    local t
    pcall(function() t = w:GetChildAt(0):GetText():ToString() end)
    return t
end

function UI.addMenuButton(menu, anchorName, text, opts)
    opts = opts or {}
    local anchor = menu[anchorName]
    if not (anchor and anchor:IsValid()) then return nil end
    local parent = anchor:GetParent()
    if not (parent and parent:IsValid()) then return nil end
    UI.setTemplate(anchor)
    local label = anchor:GetChildAt(0)
    pcall(function()
        local t = label:GetText():ToString()
        text = (t == t:upper()) and text:upper() or text
    end)
    local btn = UI.button(menu.WidgetTree, text)
    local baseSize = 24
    pcall(function() baseSize = label.Font.Size end)
    UI.setFont(btn.__label, label.Font, nil)

    local idx = parent:GetChildIndex(anchor)
    local nextW = parent:GetChildAt(idx + 1)
    local nextClass = ""
    pcall(function() nextClass = nextW:GetClass():GetFName():ToString() end)

    if opts.pair and nextClass == "HorizontalBox" then
        -- a DLT row already exists: join it
        local s = UI.add(nextW, btn, true)
        UI.pad(s, 8, 0, 0, 0)
    elseif opts.pair and nextClass == "Button_Default_C" and DLT_LABELS[labelOf(nextW) or ""] then
        -- another DLT button sits there alone: replace it with a row holding both
        local row = UI.new(UI.C.HBox, menu.WidgetTree)
        local slotInfo = readSlot(nextW.Slot)
        local later = {}
        local count = parent:GetChildrenCount()
        for i = idx + 2, count - 1 do
            local c = parent:GetChildAt(i)
            later[#later + 1] = { w = c, slot = readSlot(c.Slot) }
        end
        for _, e in ipairs(later) do parent:RemoveChild(e.w) end
        parent:RemoveChild(nextW)
        writeSlot(parent:AddChild(row), slotInfo)
        UI.add(row, nextW, true)
        UI.pad(UI.add(row, btn, true), 8, 0, 0, 0)
        for _, e in ipairs(later) do writeSlot(parent:AddChild(e.w), e.slot) end
    elseif nextClass == "Button_Default_C" and (labelOf(nextW) or ""):upper() == "MODS" and text:upper() ~= "MODS" then
        -- keep Mods directly under Settings, other DLT buttons after it
        UI.insertAfter(parent, nextW, btn)
    else
        UI.insertAfter(parent, anchor, btn)
    end

    -- paired labels get a smaller font so both fit in one row
    if opts.pair then
        local row = btn:GetParent()
        local isRow = false
        pcall(function() isRow = row:GetClass():GetFName():ToString() == "HorizontalBox" end)
        if isRow then
            -- fixed order (MODS left, MULTIPLAYER right) whichever mod injected first
            local kids = {}
            for i = 0, row:GetChildrenCount() - 1 do kids[#kids + 1] = row:GetChildAt(i) end
            table.sort(kids, function(a, b)
                local la, lb = (labelOf(a) or ""):upper(), (labelOf(b) or ""):upper()
                return (la == "MODS" and 0 or 1) < (lb == "MODS" and 0 or 1)
            end)
            for _, k in ipairs(kids) do row:RemoveChild(k) end
            -- same size for every button in the row, from the game's (unchanged) Settings label
            local size = math.floor(baseSize * 0.62)
            for i, k in ipairs(kids) do
                local s = UI.add(row, k, true)
                UI.pad(s, i > 1 and 8 or 0, 0, 0, 0)
                pcall(function()
                    local l = k:GetChildAt(0)
                    UI.setFont(l, label.Font, size)
                    l:SetJustification(1) -- ETextJustify::Center
                    -- the game's 100 px side padding is wider than half a row; keep labels centred
                    local ls = l.Slot
                    local p = ls.Padding
                    ls:SetPadding({ Left = 12, Top = p.Top, Right = 12, Bottom = p.Bottom })
                    ls:SetHorizontalAlignment(2) -- Center
                    ls:SetVerticalAlignment(2)
                end)
            end
        end
    end
    UI.centerMenuGroup(parent)
    return btn
end

-- Re-centres a menu's button column vertically after buttons were added. The main menu's column
-- stretches from a fixed top margin to the bottom (Discord row pinned to the bottom); the pause
-- menu's is a fixed 500x500 box the extra buttons overflow. Both become auto-sized and centred.
function UI.centerMenuGroup(group)
    if not (group and group:IsValid()) then return end
    pcall(function()
        local s = group.Slot
        if not (s and s:IsValid() and s:GetClass():GetFName():ToString() == "CanvasPanelSlot") then return end
        local a, al, o = s:GetAnchors(), s:GetAlignment(), s:GetOffsets()
        s:SetAnchors({ Minimum = { X = a.Minimum.X, Y = 0.5 }, Maximum = { X = a.Maximum.X, Y = 0.5 } })
        s:SetAlignment({ X = al.X, Y = 0.5 })
        s:SetOffsets({ Left = o.Left, Top = 0, Right = o.Right, Bottom = o.Bottom })
        s:SetAutoSize(true)
    end)
end

-- Runs fn(menu) as soon as a menu widget of classPath has its widget tree: in a post-hook on the
-- menu's own Construct (before it is first drawn), with a per-frame poll as a fallback. fn must be
-- safe to call twice for one menu (callers keep a per-instance "done" table).
function UI.onMenuReady(classPath, anchorName, fn)
    local function ready(menu)
        if not Core.valid(menu) then return false end
        local a = menu[anchorName]
        if not Core.valid(a) then return false end
        return Core.valid(a:GetParent())
    end
    local function try(menu)
        local okR, r = pcall(ready, menu)
        if not (okR and r) then return false end
        local ok, err = pcall(fn, menu)
        if not ok then log("menu inject failed: %s", tostring(err)) end
        return true
    end
    local hooked = false
    Core.onNew(classPath, function(menu)
        if not hooked then
            hooked = true -- the class is loaded now, so its Construct can be hooked
            local ok, err = pcall(RegisterHook, classPath .. ":Construct", function(ctx)
                local m
                pcall(function() m = ctx:get() end)
                try(m)
            end)
            if not ok then log("Construct hook unavailable (%s), polling", tostring(err)) end
        end
        local n, h, gen = 0, nil, UI.gen
        h = LoopInGameThreadWithDelay(10, function()
            n = n + 1
            if gen ~= UI.gen then CancelDelayedAction(h); return end
            local valid = false
            pcall(function() valid = menu:IsValid() end)
            if not valid or n > 300 or try(menu) then CancelDelayedAction(h) end
        end)
    end)
end

-- Rounds a slider value to its step and formats it: step >= 1 -> "4", step 0.1 -> "0.5".
function UI.stepValue(v, step)
    v = tonumber(v) or 0
    step = tonumber(step) or 0
    local decimals = 0
    if step > 0 and step < 1 then
        local s = string.format("%.6f", step):gsub("0+$", "")
        decimals = #(s:match("%.(%d*)$") or "")
    end
    if step > 0 then v = math.floor(v / step + 0.5) * step end
    local str = string.format("%." .. decimals .. "f", v)
    local num = tonumber(str)
    if decimals == 0 then num = math.tointeger(num) or num end
    return num, str
end

-- Note: UMG colors are LINEAR. sRGB 18/255 ≈ linear 0.006.
function UI.border(tree, color, padding)
    local b = UI.new(UI.C.Border, tree)
    b:SetBrushColor(color or { R = 0.006, G = 0.006, B = 0.007, A = 0.97 })
    if padding then b:SetPadding({ Left = padding, Top = padding, Right = padding, Bottom = padding }) end
    return b
end

function UI.pad(slot, l, t, r, b)
    if slot and slot:IsValid() then slot:SetPadding({ Left = l or 0, Top = t or 0, Right = r or l or 0, Bottom = b or t or 0 }) end
    return slot
end

-- Adds child to a box and returns the slot. fill = true makes it take remaining width/height.
function UI.add(box, child, fill)
    local slot = box:AddChild(child)
    if fill and slot and slot:IsValid() and slot.SetSize then
        pcall(function() slot:SetSize({ Value = 1.0, SizeRule = 1 }) end)
    end
    return slot
end

-- Full-screen dimmed backdrop behind a window.
function UI.backdrop(root, tree, alpha)
    local b = UI.border(tree, { R = 0, G = 0, B = 0, A = alpha or 0.72 })
    local slot = root:AddChildToCanvas(b)
    slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
    slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
    return b
end

-- Places a child on the root canvas centred, with a fixed size.
function UI.center(root, child, w, h)
    local slot = root:AddChildToCanvas(child)
    slot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
    slot:SetAlignment({ X = 0.5, Y = 0.5 })
    slot:SetPosition({ X = 0, Y = 0 })
    slot:SetSize({ X = w, Y = h })
    return slot
end

----------------------------------------------------------------- game theme
-- Copies the exact look of the game's own Settings screen: a hidden SettingsUI_C instance
-- provides the slider, dropdown, normal button and green primary ("Apply and close") styles.
local theme = nil
UI.COLOR = {
    white = { R = 1, G = 1, B = 1, A = 1 },
    dim   = { R = 0.55, G = 0.55, B = 0.55, A = 1 },
    panel = { R = 0.0, G = 0.0, B = 0.0, A = 0.55 },
}

function UI.theme()
    if theme and theme.src and theme.src:IsValid() then return theme end
    theme = {}
    local pc = Core.playerController()
    local cls = class("/Game/UI/MainMenu/Settings/SettingsUI.SettingsUI_C")
    if pc and cls then
        local ok, w = pcall(function() return Core.wbl():Create(pc, cls, pc) end)
        if ok and w and w:IsValid() then
            theme.src = w
            theme.primary = w.ApplyButton
            theme.button = w.Button_Default_C
            theme.slider = w.FOVSlider
            theme.combo = w.GraphicsSelect
            theme.value = w.FOVText
        end
    end
    if not theme.src then log("game theme unavailable, using fallback look") end
    return theme
end

local function copyButton(b, src, label, size)
    if not (src and src:IsValid()) then return end
    pcall(function() b:SetStyle(src.WidgetStyle) end)
    pcall(function() b:SetBackgroundColor(src.BackgroundColor) end)
    pcall(function() b:SetColorAndOpacity(src.ColorAndOpacity) end)
    local sl = src:GetChildAt(0)
    if label and sl and sl:IsValid() then
        UI.setFont(label, sl.Font, size)
        pcall(function() label:SetColorAndOpacity(sl.ColorAndOpacity) end)
        pcall(function() label:SetJustification(1) end) -- ETextJustify::Center
    end
end

-- kind: "primary" (the game's green button) or "normal" (dark). size = label font size.
function UI.gameButton(tree, label, kind, size, padX, padY)
    local b = UI.button(tree, label, size, padX or 22, padY or 8)
    if not b then return nil end
    local th = UI.theme()
    copyButton(b, kind == "primary" and th.primary or th.button, b.__label, size)
    return b
end

function UI.gameSlider(tree, min, max, step, value)
    local s = UI.new(UI.C.Slider, tree)
    local th = UI.theme()
    if th.slider and th.slider:IsValid() then
        pcall(function() s.WidgetStyle = th.slider.WidgetStyle end)
        pcall(function() s:SetSliderBarColor(th.slider.SliderBarColor) end)
        pcall(function() s:SetSliderHandleColor(th.slider.SliderHandleColor) end)
        pcall(function() s.IndentHandle = th.slider.IndentHandle end)
    end
    s:SetMinValue(min); s:SetMaxValue(max); s:SetStepSize(step); s:SetValue(value)
    return s
end

function UI.gameCombo(tree, options, selected)
    local c = UI.new(UI.C.Combo, tree)
    local th = UI.theme()
    if th.combo and th.combo:IsValid() then
        for _, prop in ipairs({ "WidgetStyle", "ItemStyle", "Font", "ForegroundColor", "ContentPadding" }) do
            pcall(function() c[prop] = th.combo[prop] end)
        end
    end
    for _, o in ipairs(options) do c:AddOption(o) end
    c:SetSelectedOption(selected)
    return c
end

-- Text box in the dropdown's dark look.
function UI.gameTextBox(tree, text, hint)
    local t = UI.new(UI.C.EditText, tree)
    pcall(function()
        local st = t.WidgetStyle
        local dark = { SpecifiedColor = { R = 0.03, G = 0.03, B = 0.03, A = 1 }, ColorUseRule = 0 }
        st.BackgroundImageNormal.TintColor = dark
        st.BackgroundImageHovered.TintColor = { SpecifiedColor = { R = 0.05, G = 0.05, B = 0.05, A = 1 }, ColorUseRule = 0 }
        st.BackgroundImageFocused.TintColor = { SpecifiedColor = { R = 0.06, G = 0.06, B = 0.06, A = 1 }, ColorUseRule = 0 }
        st.ForegroundColor = { SpecifiedColor = UI.COLOR.white, ColorUseRule = 0 }
        local th = UI.theme()
        if th.combo and th.combo:IsValid() then st.TextStyle.Font = th.combo.Font end
        t.WidgetStyle = st
    end)
    pcall(function() t:SetForegroundColor(UI.COLOR.white) end)
    t:SetText(FText(text or ""))
    if hint then pcall(function() t:SetHintText(FText(hint)) end) end
    return t
end

-- Full-screen game-style backdrop: blurred scene plus a light dim, like the game's menus.
function UI.blurBackdrop(root, tree, strength, dim)
    local blur = UI.new("/Script/UMG.BackgroundBlur", tree)
    if blur then
        pcall(function() blur:SetBlurStrength(strength or 6) end)
        local s = root:AddChildToCanvas(blur)
        s:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
        s:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
    end
    return UI.backdrop(root, tree, dim or 0.35)
end

-- Hides the game's main/pause menu while a mod screen is open (the game does the same
-- with its own Settings screen). Returns a function that shows them again.
function UI.hideGameMenus()
    local hidden = {}
    for _, cls in ipairs({ "UI_MainMenu_C", "UI_PauseMenu_C" }) do
        for _, w in ipairs(FindAllOf(cls) or {}) do
            local ok, vis = pcall(function() return w:IsVisible() end)
            if w:IsValid() and ok and vis then
                pcall(function() w:SetVisibility(2) end) -- Hidden
                hidden[#hidden + 1] = w
            end
        end
    end
    local gen = UI.gen
    return function()
        if gen ~= UI.gen then return end -- those menus died with their world
        for _, w in ipairs(hidden) do pcall(function() if w:IsValid() then w:SetVisibility(4) end end) end
    end
end

-- Places a child on the canvas at a fixed anchor/offset (top-left "Back" button etc.).
function UI.place(root, child, ax, ay, x, y, w, h, alignX, alignY)
    local s = root:AddChildToCanvas(child)
    s:SetAnchors({ Minimum = { X = ax, Y = ay }, Maximum = { X = ax, Y = ay } })
    s:SetAlignment({ X = alignX or ax, Y = alignY or ay })
    s:SetPosition({ X = x, Y = y })
    if w then s:SetSize({ X = w, Y = h }) else s:SetAutoSize(true) end
    return s
end

----------------------------------------------------------------- full-screen messages
-- Centred title + line on the blurred scene, the game's menu look. Used for "Joining ..." while a
-- save transfers/loads. Returns { set(title, line), close() }. zorder defaults to 300 (above menus).
function UI.overlay(title, line, zorder)
    local root = UI.createRoot()
    if not root then return nil end
    local tree = root.tree
    UI.theme()
    UI.blurBackdrop(root.root, tree, 10, 0.6)
    local v = UI.new(UI.C.VBox, tree)
    local sb = UI.new(UI.C.SizeBox, tree); sb:SetWidthOverride(1100); sb:AddChild(v)
    UI.place(root.root, sb, 0.5, 0.5, 0, 0, nil, nil, 0.5, 0.5)
    local function txt(s, size, color)
        local t = UI.text(tree, s, size, color)
        pcall(function() t:SetJustification(1); t:SetAutoWrapText(true) end)
        UI.add(v, t)
        return t
    end
    local t1 = txt(title or "", 56, UI.COLOR.white)
    local t2 = txt(line or "", 26, UI.COLOR.dim)
    pcall(function() t2.Slot:SetPadding({ Left = 0, Top = 12, Right = 0, Bottom = 0 }) end)
    root.widget:AddToViewport(zorder or 300)
    local h, gen = {}, UI.gen
    local function alive()
        if gen ~= UI.gen then return false end
        local ok, v = pcall(function() return root.widget:IsValid() end)
        return ok and v
    end
    function h.set(a, b)
        if not alive() then return end
        pcall(function()
            if a then t1:SetText(FText(a)) end
            if b then t2:SetText(FText(b)) end
        end)
    end
    function h.close() if alive() then pcall(function() root.widget:RemoveFromParent() end) end end
    h.valid = alive
    return h
end

-- Message box in the same style with one green button (e.g. "Session ended"). onClose optional.
function UI.notice(title, body, buttonLabel, onClose)
    local root = UI.createRoot()
    if not root then return nil end
    local tree = root.tree
    UI.theme()
    local restore = UI.hideGameMenus()
    UI.blurBackdrop(root.root, tree, 6, 0.45)
    local v = UI.new(UI.C.VBox, tree)
    local sb = UI.new(UI.C.SizeBox, tree); sb:SetWidthOverride(900); sb:AddChild(v)
    UI.place(root.root, sb, 0.5, 0.5, 0, 0, nil, nil, 0.5, 0.5)
    local function txt(s, size, color, top)
        local t = UI.text(tree, s, size, color)
        pcall(function() t:SetJustification(1); t:SetAutoWrapText(true) end)
        UI.pad(UI.add(v, t), 0, top or 0, 0, 0)
    end
    txt(title, 52, UI.COLOR.white)
    if body and body ~= "" then txt(body, 26, UI.COLOR.white, 14) end
    local ok = UI.gameButton(tree, buttonLabel or "OK", "primary", 34, 26, 6)
    local s = UI.pad(UI.add(v, ok), 0, 28, 0, 0)
    pcall(function() s:SetHorizontalAlignment(2) end)
    root.widget:AddToViewport(250)
    local p = UI.poller()
    local gen = UI.gen
    local function close()
        p:clear()
        if gen == UI.gen then pcall(function() if root.widget:IsValid() then root.widget:RemoveFromParent() end end) end
        restore()
        if onClose then pcall(onClose) end
    end
    p:onClick(ok, close)
    p:start()
    pcall(function()
        local pc = Core.playerController()
        Core.wbl():SetInputMode_UIOnlyEx(pc, root.widget, 0, false)
        pc.bShowMouseCursor = true
    end)
    return { close = close }
end

----------------------------------------------------------------- toast
-- Small notice near the screen centre that does not take input: a round icon and one line of text, on a dark
-- rounded panel. icon "x" = red circle with an X (refused / occupied), "i" = grey circle with an i. Goes away after
-- `seconds` (default 2.5) or on close(). Returns { close(), valid() } or nil.
local function roundBrush(border, radius)
    -- in place on the widget's own brush: RoundedBox, fixed corner radius, or half-height (a circle on a square box)
    pcall(function()
        local b = border.Background
        b.DrawAs = 4 -- ESlateBrushDrawType::RoundedBox
        local o = b.OutlineSettings
        if radius then
            o.RoundingType = 0 -- FixedRadius
            o.CornerRadii = { X = radius, Y = radius, Z = radius, W = radius }
        else
            o.RoundingType = 1 -- HalfHeightRadius
        end
    end)
end
function UI.toast(icon, text, seconds)
    local root = UI.createRoot()
    if not root then return nil end
    local tree = root.tree
    local panel = UI.border(tree, { R = 0.006, G = 0.006, B = 0.007, A = 0.9 })
    roundBrush(panel, 12)
    pcall(function() panel:SetBrushColor({ R = 0.006, G = 0.006, B = 0.007, A = 0.9 }) end)
    pcall(function() panel:SetPadding({ Left = 14, Top = 10, Right = 24, Bottom = 10 }) end)
    local row = UI.new(UI.C.HBox, tree)
    panel:SetContent(row)
    if icon then
        local box = UI.new(UI.C.SizeBox, tree)
        box:SetWidthOverride(36); box:SetHeightOverride(36)
        local red = { R = 0.62, G = 0.03, B = 0.03, A = 1 }
        local circle = UI.border(tree, icon == "x" and red or { R = 0.25, G = 0.25, B = 0.25, A = 1 })
        roundBrush(circle, nil)
        pcall(function() circle:SetBrushColor(icon == "x" and red or { R = 0.25, G = 0.25, B = 0.25, A = 1 }) end)
        pcall(function() circle:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
        pcall(function() circle:SetHorizontalAlignment(2); circle:SetVerticalAlignment(2) end) -- centre the glyph
        local g = UI.text(tree, icon == "x" and "X" or "i", 20, UI.COLOR.white)
        pcall(function() g:SetJustification(1) end)
        circle:SetContent(g)
        box:SetContent(circle)
        local s = UI.add(row, box)
        pcall(function() s:SetVerticalAlignment(2) end)
    end
    local t = UI.text(tree, text or "", 24, UI.COLOR.white)
    pcall(function() t:SetShadowOffset({ X = 1, Y = 1 }) end)
    local s2 = UI.add(row, t)
    pcall(function() s2:SetVerticalAlignment(2) end)
    UI.pad(s2, icon and 14 or 0, 0, 0, 0)
    UI.place(root.root, panel, 0.5, 0.5, 0, 0, nil, nil, 0.5, 0.5) -- dead centre of the screen
    pcall(function() root.widget:SetVisibility(3) end) -- HitTestInvisible: clicks go through
    root.widget:AddToViewport(270)
    local gen, closed = UI.gen, false
    local h = {}
    function h.valid()
        if closed or gen ~= UI.gen then return false end
        local ok, v = pcall(function() return root.widget:IsValid() end)
        return ok and v
    end
    function h.close()
        if h.valid() then pcall(function() root.widget:RemoveFromParent() end) end
        closed = true
    end
    ExecuteWithDelay(math.floor((seconds or 2.5) * 1000), function() ExecuteInGameThread(function() h.close() end) end)
    return h
end

----------------------------------------------------------------- polling
-- UI.Poller watches widgets while a window is open and fires Lua callbacks.
local Poller = {}
Poller.__index = Poller

function UI.poller(intervalMs)
    return setmetatable({ watches = {}, handle = nil, interval = intervalMs or 33 }, Poller)
end

function Poller:onClick(button, fn)
    table.insert(self.watches, { kind = "click", w = button, fn = fn, pressed = false, gen = UI.gen })
end

function Poller:onValue(widget, getter, fn)
    -- The first tick only records the value: widgets can report a different value
    -- before Slate has built them, which would look like a user change.
    table.insert(self.watches, { kind = "value", w = widget, get = getter, fn = fn, primed = false, gen = UI.gen })
end

-- One watch; returns false when its widget is gone (the watch is then dropped).
local function tickWatch(w)
    if w.gen ~= UI.gen or not w.w then return false end -- made in an older world: never touch it
    local alive = false
    pcall(function() alive = w.w:IsValid() end)
    if not alive then return false end
    if w.kind == "click" then
        local okP, p = pcall(function() return w.w:IsPressed() end)
        if not okP then return false end
        local hovered = false
        if w.pressed and not p then pcall(function() hovered = w.w:IsHovered() end) end
        w.pressed = p
        if hovered then
            local ok, err = pcall(w.fn)
            if not ok then log("click handler error: %s", tostring(err)) end
        end
    else
        local ok, v = pcall(w.get, w.w)
        if ok and not w.primed then
            w.primed = true
            w.last = v
        elseif ok and v ~= w.last then
            w.last = v
            local ok2, err = pcall(w.fn, v)
            if not ok2 then log("value handler error: %s", tostring(err)) end
        end
    end
    return true
end

function Poller:tick()
    if self.gen ~= UI.gen then self:clear(); return end
    local list, keep = self.watches, {}
    for _, w in ipairs(list) do
        -- a handler may rebuild the window (new watch list), close it, or start a map load
        if self.watches ~= list or self.gen ~= UI.gen then return end
        if tickWatch(w) then keep[#keep + 1] = w end
    end
    if self.watches == list then
        self.watches = keep
        if #keep == 0 and #list > 0 then self:stop() end -- every widget it watched is gone
    end
end

local pollers = setmetatable({}, { __mode = "k" })
function Poller:start()
    self.gen = UI.gen
    if self.handle then return end
    pollers[self] = true
    self.handle = LoopInGameThreadWithDelay(self.interval, function() self:tick() end)
end

function Poller:stop()
    if self.handle then CancelDelayedAction(self.handle); self.handle = nil end
end

function Poller:clear() self:stop(); self.watches = {} end

-- Common getters
UI.get = {
    slider   = function(w) return math.floor(w:GetValue() * 1000 + 0.5) / 1000 end,
    checkbox = function(w) return w:IsChecked() end,
    combo    = function(w) return w:GetSelectedOption():ToString() end,
    text     = function(w) return w:GetText():ToString() end,
}

----------------------------------------------------------------- world changes
-- Right before a map load: stop every poller, forget cached game widgets, tell listeners.
function UI.worldChanging(why)
    UI.gen = UI.gen + 1
    if Core.worldChanged then pcall(Core.worldChanged) end
    if Core.resetNew then pcall(Core.resetNew) end
    for p in pairs(pollers) do pcall(function() p:clear() end) end
    template, theme = nil, nil
    for _, fn in ipairs(worldListeners) do
        local ok, err = pcall(fn)
        if not ok then log("world-change listener error: %s", tostring(err)) end
    end
    log("world changing (%s), UI generation %d", tostring(why or "LoadMap"), UI.gen)
end
do
    local ok, err = pcall(RegisterLoadMapPreHook, function(_, _, url)
        -- the map being opened (UI.nextMap, "" if unreadable): listeners can tell a trip to the main menu apart
        UI.nextMap = ""
        pcall(function()
            local u = url
            if type(u) == "userdata" and u.get then u = u:get() end
            local m = u.Map
            if type(m) ~= "string" then m = m:ToString() end
            UI.nextMap = tostring(m or "")
        end)
        UI.worldChanging("LoadMap")
    end)
    if not ok then log("RegisterLoadMapPreHook unavailable: %s", tostring(err)) end
    -- and right after it: anything Core cached during the load itself is dropped untouched too
    pcall(RegisterLoadMapPostHook, function() if Core.worldChanged then pcall(Core.worldChanged) end end)
end

return UI
