-- Chat: Enter opens a text box at the bottom left (only when no game menu/UI is open), Enter sends, Esc cancels.
-- Messages show in a small feed above it in the game's style and fade after a while. The host relays to everyone.
-- Keys while typing come from DLTHelper's DLTH_KeyDown (the game's own input sees nothing while a text box has
-- focus); opening uses the game's IsInputKeyDown, polled on the game thread like the panel key.
local Core = require("DLT.core")
local UI = require("DLT.ui")
local log = Core.logger("DLT_MP.chat")

local Chat = {}
local MP
local VK_RETURN, VK_ESCAPE = 0x0D, 0x1B
local FEED_MAX, FEED_SECONDS, MAX_LEN = 7, 12, 160

local feed = {}        -- { who, text, at, mine }
local feedUI = nil     -- { root, gen }
local box = nil        -- { root, edit, gen, openedAt }

local function now() return os.clock() end
local function helperKeys() return type(DLTH_KeyDown) == "function" end
local function keyDown(vk)
    local ok, d = pcall(DLTH_KeyDown, vk)
    return ok and d == true
end
local function inSession() return MP and MP.role ~= nil and MP.net ~= nil and not MP.loading end

----------------------------------------------------------------- feed
local function closeFeed()
    if feedUI and feedUI.gen == UI.gen then pcall(function() feedUI.root.widget:RemoveFromParent() end) end
    feedUI = nil
end
local function drawFeed()
    closeFeed()
    local t, keep = now(), {}
    for _, m in ipairs(feed) do if t - m.at < FEED_SECONDS or box then keep[#keep + 1] = m end end
    feed = keep
    if #feed == 0 then return end
    local root = UI.createRoot()
    if not root then return end
    local tree = root.tree
    local col = UI.new(UI.C.VBox, tree)
    for i = math.max(1, #feed - FEED_MAX + 1), #feed do
        local m = feed[i]
        local line = UI.border(tree, { R = 0.006, G = 0.006, B = 0.007, A = 0.55 })
        pcall(function() line:SetPadding({ Left = 10, Top = 4, Right = 12, Bottom = 4 }) end)
        local row = UI.new(UI.C.HBox, tree)
        line:SetContent(row)
        if m.who == nil then
            -- system line (joined / left): the text alone, softer than a player's message
            local body = UI.text(tree, m.text, 18, { R = 0.72, G = 0.74, B = 0.78, A = 1 })
            pcall(function() body:SetShadowOffset({ X = 1, Y = 1 }) end)
            UI.add(row, body)
        else
            local name = UI.text(tree, m.who .. ": ", 18, m.mine and { R = 0.55, G = 0.85, B = 0.35, A = 1 } or { R = 0.95, G = 0.78, B = 0.25, A = 1 })
            local body = UI.text(tree, m.text, 18, UI.COLOR.white)
            pcall(function() name:SetShadowOffset({ X = 1, Y = 1 }); body:SetShadowOffset({ X = 1, Y = 1 }) end)
            UI.add(row, name); UI.add(row, body)
        end
        local s = UI.add(col, line)
        UI.pad(s, 0, 2, 0, 2)
    end
    UI.place(root.root, col, 0, 1, 24, box and -92 or -40, nil, nil, 0, 1) -- bottom left, above the chat box
    pcall(function() root.widget:SetVisibility(3) end) -- clicks go through
    root.widget:AddToViewport(260)
    feedUI = { root = root, gen = UI.gen }
end
local function add(who, text, mine)
    feed[#feed + 1] = { who = who, text = text, at = now(), mine = mine }
    while #feed > 30 do table.remove(feed, 1) end
    pcall(drawFeed)
end

----------------------------------------------------------------- the text box
local function closeBox(send)
    if not box then return end
    local b = box
    box = nil
    local text = ""
    pcall(function() text = b.edit:GetText():ToString() end)
    if b.gen == UI.gen then pcall(function() b.root.widget:RemoveFromParent() end) end
    pcall(function()
        local pc = Core.playerController()
        Core.wbl():SetInputMode_GameOnly(pc, false)
        pc.bShowMouseCursor = false
    end)
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if send and text ~= "" then
        if #text > MAX_LEN then text = text:sub(1, MAX_LEN) end
        local me = MP.myName or "You"
        add(me, text, true)
        local m = { t = "chat", n = me, s = text }
        if MP.role == "host" then MP.broadcast(m, true) else MP.send(MP.hostId, m, true) end
    end
    pcall(drawFeed)
end

-- nothing of the game's own is open (phone, shelf, station screens, menus show the mouse cursor)
local function gameUIOpen(pc)
    local cur = false
    pcall(function() cur = pc.bShowMouseCursor == true end)
    if cur then return true end
    if MP.panelIsOpen then local ok, o = pcall(MP.panelIsOpen); if ok and o then return true end end
    return false
end

local function openBox()
    if box or not inSession() then return end
    local pc = Core.playerController()
    if not pc or gameUIOpen(pc) then return end
    local root = UI.createRoot()
    if not root then return end
    local tree = root.tree
    local panel = UI.border(tree, { R = 0.006, G = 0.006, B = 0.007, A = 0.85 })
    pcall(function() panel:SetPadding({ Left = 8, Top = 6, Right = 8, Bottom = 6 }) end)
    local size = UI.new(UI.C.SizeBox, tree)
    size:SetWidthOverride(560)
    -- font 18: with the game's large combo font the hint was cut off (user 2026-12-19)
    local edit = UI.gameTextBox(tree, "", "Say something...  (Enter: send, Esc: cancel)", 18)
    size:SetContent(edit)
    panel:SetContent(size)
    UI.place(root.root, panel, 0, 1, 24, -40, nil, nil, 0, 1)
    root.widget:AddToViewport(261)
    box = { root = root, edit = edit, gen = UI.gen, openedAt = now(), refocus = 0 }
    -- Focus goes to the text box ITSELF (focusing the root widget left nothing focused: typing did nothing, user
    -- 2026-12-19), each step on its own so one failing call can't skip the others. The loop re-focuses it if the
    -- game takes the keyboard back while the box is open.
    pcall(function() Core.wbl():SetInputMode_UIOnlyEx(pc, edit, 0, false) end)
    pcall(function() pc.bShowMouseCursor = false end)
    pcall(function() edit:SetKeyboardFocus() end)
    pcall(function() edit:SetUserFocus(pc) end)
    pcall(drawFeed)
end

-- the box is open but doesn't have the keyboard (the game or a widget took it): give it back
local function keepFocus()
    if not box or now() - box.refocus < 0.25 then return end
    local has = true
    pcall(function() has = box.edit:HasKeyboardFocus() end)
    if has then return end
    box.refocus = now()
    local pc = Core.playerController()
    if not pc then return end
    pcall(function() Core.wbl():SetInputMode_UIOnlyEx(pc, box.edit, 0, false) end)
    pcall(function() box.edit:SetKeyboardFocus() end)
    pcall(function() box.edit:SetUserFocus(pc) end)
end

----------------------------------------------------------------- network
local function onChat(from, m)
    if type(m) ~= "table" or type(m.s) ~= "string" then return end
    local text = m.s:sub(1, MAX_LEN)
    local who = type(m.n) == "string" and m.n:sub(1, 32) or "Player"
    -- host: relay to the other players
    if MP.role == "host" and from ~= MP.me then pcall(MP.broadcast, m, true, from) end
    if from == MP.me then return end
    add(who, text, false)
end

-- a system line in the chat feed ("Owen joined the game", "Owen left the game")
function Chat.system(text) log("system line: %s", tostring(text)); add(nil, text, false) end

function Chat.init(mp)
    MP = mp
    MP.on("chat", onChat)
    MP.chatSystem = Chat.system
    -- host -> the other players: someone finished joining (the host shows its own line in main.lua)
    MP.on("pjoin", function(from, m)
        if from == MP.hostId and type(m.n) == "string" and m.n ~= "" then Chat.system(m.n .. " joined the game") end
    end)
    -- test pairs only: dlt_mp_dev_chat <text> sends a chat line as if typed (screenshots, tests)
    if MP.dev then
        RegisterConsoleCommandGlobalHandler("dlt_mp_dev_chat", function(_, p)
            local text = table.concat(p, " ")
            ExecuteInGameThread(function()
                if not inSession() or text == "" then return end
                local me = MP.myName or "You"
                add(me, text, true)
                local m = { t = "chat", n = me, s = text }
                if MP.role == "host" then MP.broadcast(m, true) else MP.send(MP.hostId, m, true) end
            end)
            return true
        end)
    end
    if not helperKeys() then
        log("chat needs DLTHelper (DLTH_KeyDown): not available, chat off")
        return Chat
    end
    local enterWas, escWas, gameEnterWas = true, true, true
    local fEnter = { KeyName = FName("Enter") }
    LoopInGameThreadWithDelay(40, function()
        if box then
            if box.gen ~= UI.gen or not inSession() then box = nil; return end
            local e, x = keyDown(VK_RETURN), keyDown(VK_ESCAPE)
            -- (the Enter that opened the box is still held for a moment: wait for a release first)
            if e and not enterWas and now() - box.openedAt > 0.15 then pcall(closeBox, true)
            elseif x and not escWas then pcall(closeBox, false) end
            enterWas, escWas = e, x
            pcall(keepFocus)
            return
        end
        if feedUI and #feed > 0 and now() - feed[#feed].at > FEED_SECONDS then pcall(drawFeed) end
        if not inSession() then gameEnterWas = true; return end
        local pc = Core.playerController()
        if not pc then return end
        local ok, d = pcall(function() return pc:IsInputKeyDown(fEnter) end)
        d = ok and d == true
        if d and not gameEnterWas and not MP.trailer then pcall(openBox); enterWas = true end
        gameEnterWas = d
    end)
    UI.onWorldChange(function() box = nil; feedUI = nil end)
    log("chat ready (Enter)")
    return Chat
end

return Chat
