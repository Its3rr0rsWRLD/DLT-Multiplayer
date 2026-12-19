-- Multiplayer screen: host / invite / join by code / friends hosting / players / recent events.
-- Styled after the game's own Settings screen (blurred scene, white labels, game buttons).
local Core = require("DLT.core")
local UI = require("DLT.ui")
local T = require("transport")
local log = Core.logger("DLT_MP.panel")

local Panel = {}
local MP, S
local win = nil
local APP_ID = 2450700

-- loop bodies: an error is logged the first 3 times (then every 500th), not every tick
local function guarded(name, fn)
    local errs = 0
    return function()
        local ok, err = pcall(fn)
        if not ok then
            errs = errs + 1
            if errs <= 3 or errs % 500 == 0 then log("%s error #%d: %s", name, errs, tostring(err)) end
        end
    end
end

local COL = {
    white  = UI.COLOR.white,
    dim    = { R = 0.45, G = 0.45, B = 0.45, A = 1 },
    green  = { R = 0.05, G = 0.45, B = 0.01, A = 1 },
    yellow = { R = 0.80, G = 0.55, B = 0.0, A = 1 }, -- game's Feedback-button yellow, as text
}

----------------------------------------------------------------- friends hosting
local gameIdRegistered = false
local function friendsHosting()
    local out = {}
    if not gameIdRegistered then
        gameIdRegistered = true
        pcall(function()
            RegisterCustomProperty({ Name = "Id64", Type = PropertyTypes.Int64Property,
                BelongsToClass = "/Script/SteamCore.SteamGameID", OffsetInternal = 0 })
        end)
    end
    pcall(function()
        T.registerSteamId()
        local fr = FindFirstOf("Friends")
        local flags = { 3 } -- Immediate
        local n = fr:GetFriendCount(flags)
        for i = 0, math.min(n, 300) - 1 do
            local id = fr:GetFriendByIndex(i, flags)
            local gid, ip, port, qport, lobby = {}, {}, {}, {}, {}
            local playing = fr:GetFriendGamePlayed(id, gid, ip, port, qport, lobby)
            if playing and lobby.Id64 and lobby.Id64 ~= 0 and gid.Id64 and (gid.Id64 & 0xFFFFFF) == APP_ID then
                table.insert(out, { name = fr:GetFriendPersonaName(id):ToString(), lobby = T.peerOf(lobby) })
            end
        end
    end)
    return out
end
local friendsCache, friendsAt = {}, -100

----------------------------------------------------------------- helpers
local function sizeBox(tree, child, w, h)
    local sb = UI.new(UI.C.SizeBox, tree)
    if w then sb:SetWidthOverride(w) end
    if h then sb:SetHeightOverride(h) end
    sb:AddChild(child)
    return sb
end

local function heading(tree, box, text)
    UI.pad(UI.add(box, UI.text(tree, text, 30, COL.white)), 0, 18, 0, 6)
end

-- label on the left, widget (or text) on the right, like the game's settings rows
local function row(tree, box, label, right, rightColor)
    local h = UI.new(UI.C.HBox, tree)
    UI.pad(UI.add(box, h), 0, 3, 0, 3)
    local l = UI.add(h, UI.text(tree, label, 26, COL.white), true)
    pcall(function() l:SetVerticalAlignment(2) end)
    if right then
        local w = type(right) == "string" and UI.text(tree, right, 26, rightColor or COL.dim) or right
        local s = UI.add(h, w)
        pcall(function() s:SetVerticalAlignment(2) end)
    end
    return h
end

-- Clipboard: this build reflects no clipboard function (no ClipboardCopy in the engine dump), so a tiny script goes
-- to DLT_Data and is opened through KismetSystemLibrary.LaunchURL (file:// = the shell's default handler, wscript,
-- a GUI program: no console window). The script runs clip.exe with a hidden window (WScript.Shell.Run style 0).
local function absPath(rel)
    local p
    pcall(function() p = Core.ksl():ConvertToAbsolutePath(rel):ToString() end)
    if not (p and p:match("^%a:")) then
        local src = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
        local base = src:match("^(.-)[\\/]ue4ss[\\/]")
        if base then p = base .. "/" .. rel end
    end
    return p and (p:gsub("\\", "/")) or nil
end
local function copyToClipboard(text)
    text = tostring(text or ""):gsub("[^%w%-]", "") -- codes only: nothing the shell could read as syntax
    if text == "" then return false end
    local rel = Core.DATA .. "copy_code.vbs"
    -- exactly the code, nothing after it (clip.exe via cmd left a trailing space, user 2026-12-18): .NET SetText
    local vbs = 'CreateObject("WScript.Shell").Run "powershell -NoProfile -STA -WindowStyle Hidden -Command ""Add-Type -A System.Windows.Forms; [Windows.Forms.Clipboard]::SetText(\'' .. text .. '\')""", 0, True\r\n'
    if not Core.writeFile(rel, vbs) then log("copy: could not write %s", rel); return false end
    local full = absPath(rel)
    if not full then log("copy: no absolute path for %s", rel); return false end
    local ok, err = pcall(function() Core.ksl():LaunchURL("file:///" .. full) end)
    log("copy: lobby code to the clipboard via %s (%s)", full, ok and "launched" or tostring(err))
    return ok
end
Panel.copyToClipboard = copyToClipboard

-- "Max players  [-] 4 [+]" (2-8): the lobby member limit; joins past it are refused
local function maxPlayersRow(tree, body, refresh)
    local h = UI.new(UI.C.HBox, tree)
    UI.pad(UI.add(body, h), 0, 10, 0, 4)
    local l = UI.add(h, UI.text(tree, "Max players", 26, COL.white), true)
    pcall(function() l:SetVerticalAlignment(2) end)
    local minus = UI.gameButton(tree, "-", "normal", 26, 16, 2)
    local val = UI.text(tree, tostring(MP.maxPlayers()), 30, COL.white)
    local plus = UI.gameButton(tree, "+", "normal", 26, 16, 2)
    local s1 = UI.add(h, minus); pcall(function() s1:SetVerticalAlignment(2) end)
    local vb = sizeBox(tree, val, 56, nil)
    pcall(function() val:SetJustification(1) end)
    local s2 = UI.add(h, vb); pcall(function() s2:SetVerticalAlignment(2) end)
    local s3 = UI.add(h, plus); pcall(function() s3:SetVerticalAlignment(2) end)
    win.poller:onClick(minus, function() MP.setMaxPlayers(MP.maxPlayers() - 1); refresh() end)
    win.poller:onClick(plus, function() MP.setMaxPlayers(MP.maxPlayers() + 1); refresh() end)
end

-- The window's widgets die with their world: forget them without touching them.
local function forget()
    if not win then return end
    pcall(function() win.poller:clear() end)
    if win.loop then pcall(CancelDelayedAction, win.loop) end
    win = nil
end

local function close()
    if not win then return end
    if win.gen ~= UI.gen then forget(); return end
    win.poller:clear()
    if win.loop then CancelDelayedAction(win.loop) end
    pcall(function() if win.root.widget:IsValid() then win.root.widget:RemoveFromParent() end end)
    if win.restoreMenus then win.restoreMenus() end
    win = nil
    pcall(function()
        local pc = Core.playerController()
        if Core.gameManager() then
            Core.wbl():SetInputMode_GameOnly(pc, false)
            pc.bShowMouseCursor = false
        end
    end)
end

----------------------------------------------------------------- content
local function build()
    local tree, body = win.root.tree, win.body
    body:ClearChildren()
    win.poller:clear()
    win.poller:onClick(win.back, close)
    win.poller:onClick(win.done, close)

    win.status:SetText(FText(MP.status))

    local function refreshSoon()
        ExecuteWithDelay(150, function() ExecuteInGameThread(function() if win then build() end end) end)
    end
    local actions = UI.new(UI.C.HBox, tree)
    UI.pad(UI.add(body, actions), 0, 6, 0, 4)
    local function action(label, kind, fn)
        local b = UI.gameButton(tree, label, kind, 28, 24, 6)
        UI.pad(UI.add(actions, b), 0, 0, 12, 0)
        win.poller:onClick(b, function() fn(); refreshSoon() end)
    end

    if not MP.role then
        if Core.gameManager() then
            action("Host your empire", "primary", function() MP.host() end)
            maxPlayersRow(tree, body, refreshSoon)
        else
            UI.add(actions, UI.text(tree, "Load your save to host, or join a friend below.", 22, COL.dim))
        end

        heading(tree, body, "Join a friend")
        UI.pad(UI.add(body, UI.text(tree, "Type the 6-character code your friend sees on their Multiplayer screen.", 18, COL.dim)), 0, 0, 0, 6)
        local box = UI.gameTextBox(tree, win.code or "", "e.g. K7M2QX")
        local jb = UI.gameButton(tree, "Join", "normal", 26, 22, 4)
        local jrow = UI.new(UI.C.HBox, tree)
        UI.add(body, jrow)
        local bs = UI.add(jrow, sizeBox(tree, box, 260, nil))
        pcall(function() bs:SetVerticalAlignment(2) end)
        UI.pad(UI.add(jrow, jb), 12, 0, 0, 0)
        local joinErr = win.joinError or MP.joinError
        if joinErr then
            UI.pad(UI.add(body, UI.text(tree, joinErr, 20, COL.yellow)), 0, 6, 0, 0)
        end
        win.poller:onValue(box, UI.get.text, function(v) win.code = v end)
        win.poller:onClick(jb, function()
            -- checked before anything starts, so a typo never opens (and closes) a session
            win.code = tostring(win.code or ""):upper()
            local code, err = MP.checkCode(win.code)
            win.joinError, MP.joinError = err, nil
            if code then MP.join(code) end
            refreshSoon()
        end)

        heading(tree, body, "Friends hosting")
        if os.clock() - friendsAt > 10 then friendsCache, friendsAt = friendsHosting(), os.clock() end
        if #friendsCache == 0 then UI.add(body, UI.text(tree, "No friends are hosting right now.", 22, COL.dim)) end
        for _, f in ipairs(friendsCache) do
            local b = UI.gameButton(tree, "Join", "normal", 22, 18, 3)
            row(tree, body, f.name, b)
            win.poller:onClick(b, function() MP.join(f.lobby); refreshSoon() end)
        end
    else
        if MP.role == "host" then
            if MP.lobby then action("Invite friends", "primary", MP.invite) end
            action("End session", "normal", MP.leave)
        else
            action("Leave", "normal", MP.leave)
        end
        if MP.role == "host" and MP.code then
            -- the code, big and centred, like a game title card
            local card = UI.new(UI.C.VBox, tree)
            UI.pad(UI.add(body, card), 0, 22, 0, 10)
            local function centred(w, t, b)
                local s = UI.add(card, w)
                pcall(function() s:SetHorizontalAlignment(2) end)
                UI.pad(s, 0, t or 0, 0, b or 0)
            end
            centred(UI.text(tree, "LOBBY CODE", 22, COL.dim))
            local spaced = MP.code:gsub(".", "%0 "):sub(1, -2)
            centred(UI.text(tree, MP.lobby and spaced or "- - - - - -", 84, MP.lobby and COL.white or COL.dim), 2, 2)
            if MP.lobby then
                -- Copy button (game button look); "Copied!" for a few seconds after a click
                local copied = win.copiedAt and os.clock() - win.copiedAt < 3
                local cb = UI.gameButton(tree, copied and "Copied!" or "Copy code", copied and "primary" or "normal", 24, 20, 4)
                centred(cb, 4, 8)
                win.poller:onClick(cb, function()
                    if copyToClipboard(MP.code) then win.copiedAt = os.clock() end
                    refreshSoon()
                    -- back to "Copy code" afterwards
                    ExecuteWithDelay(3200, function() ExecuteInGameThread(function() if win then build() end end) end)
                end)
            end
            centred(UI.text(tree, MP.lobby and "Friends type this code under Multiplayer > Join a friend."
                or "Creating the Steam lobby...", 18, COL.dim))
            maxPlayersRow(tree, body, refreshSoon)
        elseif MP.role == "client" and MP.localJoin then
            UI.pad(UI.add(body, UI.text(tree, "Same Steam account as the host: connected through this PC.", 18, COL.dim)), 0, 10, 0, 0)
        end
        heading(tree, body, "Players")
        row(tree, body, MP.myName .. " (you)", MP.role == "host" and "Host" or "")
        for peer, p in pairs(MP.peers) do
            local tag = peer == MP.hostId and "Host" or (p.ready and "In game" or "Joining...")
            row(tree, body, p.name or peer, tag)
        end
    end

    -- session log only while in a session
    if MP.role and #MP.events > 0 then
        heading(tree, body, "Recent")
        for i = 1, math.min(4, #MP.events) do UI.add(body, UI.text(tree, MP.events[i], 18, COL.dim)) end
    end
    win.poller:start()
end

local function open()
    if win then
        local alive = false
        if win.gen == UI.gen then pcall(function() alive = win.root.widget:IsValid() end) end
        close()
        if alive then return end -- toggle off; otherwise the old window died with a level change
    end
    if MP.loading then return end -- a level is loading: nothing to draw on
    local root = UI.createRoot()
    if not root then return end
    local tree = root.tree
    UI.theme()
    win = { root = root, poller = UI.poller(), gen = UI.gen }
    win.restoreMenus = UI.hideGameMenus()
    UI.blurBackdrop(root.root, tree, 6, 0.35)

    win.back = UI.gameButton(tree, "Back", "normal", 18, 10, 3)
    UI.place(root.root, win.back, 0, 0, 8, 8)

    local col = UI.new(UI.C.VBox, tree)
    local cs = root.root:AddChildToCanvas(sizeBox(tree, col, 900, nil))
    cs:SetAnchors({ Minimum = { X = 0.5, Y = 0 }, Maximum = { X = 0.5, Y = 1 } })
    cs:SetAlignment({ X = 0.5, Y = 0 })
    cs:SetOffsets({ Left = 0, Top = 40, Right = 900, Bottom = 130 })
    UI.add(col, UI.text(tree, "Multiplayer", 52, COL.white))
    win.status = UI.text(tree, MP.status, 24, COL.dim)
    UI.pad(UI.add(col, win.status), 0, 2, 0, 8)
    local scroll = UI.new(UI.C.Scroll, tree)
    UI.add(col, scroll, true)
    win.body = UI.new(UI.C.VBox, tree)
    scroll:AddChild(win.body)

    win.done = UI.gameButton(tree, "Done", "primary", 36, 24, 6)
    UI.place(root.root, win.done, 0.5, 1, 0, -24, nil, nil, 0.5, 1)

    root.widget:AddToViewport(110)
    pcall(function()
        local pc = Core.playerController()
        Core.wbl():SetInputMode_UIOnlyEx(pc, root.widget, 0, false)
        pc.bShowMouseCursor = true
    end)
    build()
    local last = ""
    win.loop = LoopInGameThreadWithDelay(1000, guarded("panel refresh", function()
        if not win then return end
        if win.gen ~= UI.gen then forget(); return end
        if MP.loading then return end
        local sig = tostring(MP.status) .. tostring(MP.role) .. tostring(MP.eventSeq) .. tostring(MP.joinError) .. tostring(MP.lobby)
        for peer, p in pairs(MP.peers) do sig = sig .. tostring(peer) .. tostring(p.ready) end
        if sig ~= last then last = sig; build() end
    end))
end
Panel.open, Panel.close = open, close
function Panel.isOpen()
    if not win or win.gen ~= UI.gen then return false end
    local ok, v = pcall(function() return win.root.widget:IsValid() end)
    return ok and v == true
end

----------------------------------------------------------------- menu buttons
local MENUS = {
    { class = "/Game/UI/MainMenu/UI_MainMenu.UI_MainMenu_C", anchor = "Button_Settings" },
    { class = "/Game/UI/Menu/UI_PauseMenu.UI_PauseMenu_C",  anchor = "SettingsButton" },
}
local menuButtons = {}

local function inject(menu, anchorName)
    local key = menu:GetFullName()
    if menuButtons[key] then return end
    local isMain = menu:GetClass():GetFName():ToString() == "UI_MainMenu_C"
    local btn = UI.addMenuButton(menu, anchorName, "Multiplayer", { pair = isMain })
    if not btn then return end
    local p = UI.poller()
    p:onClick(btn, function()
        -- leave the pause menu first so the screen gets input
        pcall(function() if not isMain then menu:ContinueGame() end end)
        ExecuteWithDelay(100, function() ExecuteInGameThread(open) end)
    end)
    p:start()
    menuButtons[key] = { button = btn, poller = p, gen = UI.gen }
    log("Multiplayer button added to %s", menu:GetClass():GetFName():ToString())
end

local function setupMenuButtons()
    -- inject as the menu is constructed (pairing with the Mods button works in either order)
    for _, m in ipairs(MENUS) do
        UI.onMenuReady(m.class, m.anchor, function(menu) inject(menu, m.anchor) end)
    end
    LoopInGameThreadWithDelay(2000, guarded("menu buttons", function()
        for k, v in pairs(menuButtons) do
            local alive = false
            if v.gen == UI.gen then pcall(function() alive = v.button:IsValid() end) end
            if not alive then pcall(function() v.poller:clear() end); menuButtons[k] = nil end
        end
    end))
    -- a map load kills every menu button and the window: drop them before they are freed
    UI.onWorldChange(function()
        for k, v in pairs(menuButtons) do pcall(function() v.poller:clear() end); menuButtons[k] = nil end
        forget()
    end)
end

function Panel.init(mp, settings)
    MP, S = mp, settings
    -- dev command dlt_mp_join_code fills the code box the way a player would
    MP.setCode = function(v) if win then win.code = tostring(v or ""):upper(); win.joinError = nil end end
    -- what the Copy button does (dev command dlt_mp_copy): copy, then "Copied!" on the button
    MP.copyCode = function(code)
        local ok = copyToClipboard(code)
        if ok and win and win.gen == UI.gen then win.copiedAt = os.clock(); pcall(build) end
        return ok
    end
    setupMenuButtons()
    local keyName = S.get("menuKey") or "F7"
    -- Polled on the game thread, not RegisterKeyBind: UE4SS runs keybind callbacks on its own event-loop thread,
    -- and any Lua there (even queueing ExecuteInGameThread, now a Lua table insert) runs in this Lua state at the
    -- same time as the game thread's loops and hooks (heap corruption). IsInputKeyDown only sees keys while the
    -- game window has focus, like RegisterKeyBind.
    if Key[keyName] then
        local fkey, down = { KeyName = FName(keyName) }, false
        local function isDown(pc) return pc:IsInputKeyDown(fkey) end
        LoopInGameThreadWithDelay(50, function()
            local pc = Core.playerController()
            if not pc then down = false; return end
            local ok, d = pcall(isDown, pc)
            d = ok and d == true
            if d and not down then pcall(open) end
            down = d
        end)
        log("panel key: %s (polled)", keyName)
    end
    RegisterConsoleCommandGlobalHandler("dlt_mp_panel", function() ExecuteInGameThread(open); return true end)
end

return Panel
