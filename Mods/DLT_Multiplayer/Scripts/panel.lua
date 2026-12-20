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
                table.insert(out, { name = fr:GetFriendPersonaName(id):ToString(), lobby = T.peerOf(lobby), id = T.peerOf(id) })
            end
        end
    end)
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end) -- steady order between refreshes
    return out
end
local FRIENDS_EVERY = 5 -- seconds: the list re-scans by itself while the screen is open (user 2026-12-19)
local friendsCache, friendsAt = {}, -100
local function wall() return os.time() end

----------------------------------------------------------------- Steam avatars
-- SteamCore's GetMediumFriendAvatar gives the 64x64 avatar as a texture once Steam has it (nil while it is
-- still downloading: the 5 s refresh asks again). Shown at 40x40 with slightly rounded corners, in front of
-- the name. Without a picture yet: a dark rounded square with the name's first letter, same size.
local AVATAR = 40
local avatars = {} -- steam id string -> UTexture2D
local function avatarTex(id)
    if not id then return nil end
    local t = avatars[id]
    if t then
        local ok, v = pcall(function() return t:IsValid() end)
        if ok and v then return t end
        avatars[id] = nil
    end
    pcall(function()
        T.registerSteamId()
        local tex = FindFirstOf("Friends"):GetMediumFriendAvatar(T.sid(id))
        if tex and type(tex) == "userdata" and tex:IsValid() then avatars[id] = tex end
    end)
    return avatars[id]
end
local function avatarWidget(tree, id, name)
    local sb = UI.new(UI.C.SizeBox, tree)
    sb:SetWidthOverride(AVATAR)
    sb:SetHeightOverride(AVATAR)
    local tex = avatarTex(id)
    local shown = false
    if tex then
        pcall(function()
            local img = UI.new("/Script/UMG.Image", tree)
            local b = img.Brush
            b.DrawAs = 4 -- RoundedBox: draws the texture with rounded corners
            b.OutlineSettings.RoundingType = 0
            b.OutlineSettings.CornerRadii = { X = 6, Y = 6, Z = 6, W = 6 }
            b.OutlineSettings.Width = 0
            img:SetBrushFromTexture(tex, false)
            img:SetDesiredSizeOverride({ X = AVATAR, Y = AVATAR })
            sb:SetContent(img)
            shown = true
        end)
    end
    if not shown then
        local ph = UI.border(tree, { R = 0.13, G = 0.13, B = 0.13, A = 1 })
        UI.roundBrush(ph, 6)
        pcall(function() ph:SetBrushColor({ R = 0.13, G = 0.13, B = 0.13, A = 1 }) end)
        pcall(function() ph:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
        pcall(function() ph:SetHorizontalAlignment(2); ph:SetVerticalAlignment(2) end)
        local g = UI.text(tree, tostring(name or "?"):sub(1, 1):upper(), 20, COL.dim)
        pcall(function() g:SetJustification(1) end)
        ph:SetContent(g)
        sb:SetContent(ph)
    end
    return sb, shown
end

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

-- row() with the player's Steam avatar in front of the name; returns the row and whether the picture showed
local function avatarRow(tree, box, id, label, right, rightColor)
    local h = UI.new(UI.C.HBox, tree)
    UI.pad(UI.add(box, h), 0, 4, 0, 4)
    local av, shown = avatarWidget(tree, id, label)
    local sa = UI.add(h, av)
    pcall(function() sa:SetVerticalAlignment(2) end)
    local l = UI.add(h, UI.text(tree, label, 26, COL.white), true)
    pcall(function() l:SetVerticalAlignment(2) end)
    UI.pad(l, 14, 0, 0, 0)
    if right then
        local w = type(right) == "string" and UI.text(tree, right, 26, rightColor or COL.dim) or right
        local s = UI.add(h, w)
        pcall(function() s:SetVerticalAlignment(2) end)
    end
    return h, shown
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
    if win.fpoller then pcall(function() win.fpoller:clear() end) end
    if win.loop then pcall(CancelDelayedAction, win.loop) end
    win = nil
end

local function close()
    if not win then return end
    if win.gen ~= UI.gen then forget(); return end
    win.poller:clear()
    if win.fpoller then win.fpoller:clear() end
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

----------------------------------------------------------------- friends hosting list
-- (re)draws only the "Friends hosting" rows; rescan = ask Steam again first
local function idsSig(list)
    local s = {}
    for _, f in ipairs(list) do s[#s + 1] = tostring(f.id) .. ":" .. tostring(f.lobby) .. ":" .. tostring(f.name) end
    return table.concat(s, "|")
end
function Panel.fillFriends(rescan)
    if not (win and win.friendsBox and win.gen == UI.gen) then return end
    if rescan then friendsCache, friendsAt = friendsHosting(), wall() end
    local tree, box = win.root.tree, win.friendsBox
    pcall(function() box:ClearChildren() end)
    if win.fpoller then win.fpoller:clear() else win.fpoller = UI.poller() end
    win.friendsMissing = {}
    if #friendsCache == 0 then
        UI.add(box, UI.text(tree, "No friends are hosting right now. This list updates by itself.", 22, COL.dim))
    end
    for _, f in ipairs(friendsCache) do
        local b = UI.gameButton(tree, "Join", "normal", 22, 18, 3)
        local _, shown = avatarRow(tree, box, f.id, f.name, b)
        if not shown and f.id then win.friendsMissing[#win.friendsMissing + 1] = f.id end
        win.fpoller:onClick(b, function()
            MP.join(f.lobby)
            ExecuteWithDelay(150, function() ExecuteInGameThread(function() if win and Panel.rebuild then Panel.rebuild() end end) end)
        end)
    end
    win.fpoller:start()
    win.friendsSig = idsSig(friendsCache)
end

-- true when Steam now has a picture for one of these ids (so the rows showing a letter can be redrawn)
local function anyAvatarArrived(ids)
    for _, id in ipairs(ids or {}) do if avatarTex(id) then return true end end
    return false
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
        -- its own box and click watcher: the 5 s re-scan redraws only this list, never the code box being typed in
        win.friendsBox = UI.new(UI.C.VBox, tree)
        UI.add(body, win.friendsBox)
        Panel.fillFriends(wall() - friendsAt >= FRIENDS_EVERY)
    else
        win.friendsBox = nil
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
        win.missingIds = {}
        local function prow(id, label, tag)
            local _, shown = avatarRow(tree, body, id, label, tag)
            if not shown and id then win.missingIds[#win.missingIds + 1] = id end
        end
        local selfId = MP.me and tostring(MP.me):match("^%d+$") and MP.me or nil
        prow(selfId, MP.myName .. " (you)", MP.role == "host" and "Host" or "")
        for peer, p in pairs(MP.peers) do
            local tag = peer == MP.hostId and "Host" or (p.ready and "In game" or "Joining...")
            local right = tag
            -- host: a Kick button per player. First click arms it ("Kick? Click again"), a second click within 4 s
            -- kicks (no accidental kicks); the status shows in the button itself.
            if MP.role == "host" and peer ~= MP.hostId and MP.kick then
                win.kickArm = win.kickArm or {}
                local armed = win.kickArm[peer] and os.time() - win.kickArm[peer] <= 4
                local h = UI.new(UI.C.HBox, tree)
                local st = UI.add(h, UI.text(tree, tag, 26, COL.dim))
                pcall(function() st:SetVerticalAlignment(2) end)
                local kb = UI.gameButton(tree, armed and "Click again to kick" or "Kick", armed and "primary" or "normal", 20, 14, 3)
                local ks = UI.pad(UI.add(h, kb), 16, 0, 0, 0)
                pcall(function() ks:SetVerticalAlignment(2) end)
                win.poller:onClick(kb, function()
                    if win.kickArm[peer] and os.time() - win.kickArm[peer] <= 4 then
                        win.kickArm[peer] = nil
                        MP.kick(peer)
                    else
                        win.kickArm[peer] = os.time()
                        -- back to "Kick" if not confirmed
                        ExecuteWithDelay(4100, function() ExecuteInGameThread(function() if Panel.rebuild then Panel.rebuild() end end) end)
                    end
                    if Panel.rebuild then Panel.rebuild() end
                end)
                right = h
            end
            prow(tostring(peer):match("^%d+$") and peer or nil, p.name or peer, right)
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
        if sig ~= last then last = sig; build(); return end
        -- every 5 s: re-ask Steam who is hosting (no reopening the screen) and redraw that list when it
        -- changed or a missing avatar has arrived; in a session, redraw for avatars that came in late
        local t = wall()
        if t - (win.avatarCheckAt or 0) < FRIENDS_EVERY then return end
        win.avatarCheckAt = t
        if not MP.role and win.friendsBox then
            friendsCache, friendsAt = friendsHosting(), t
            if idsSig(friendsCache) ~= win.friendsSig or anyAvatarArrived(win.friendsMissing) then Panel.fillFriends(false) end
        elseif MP.role and anyAvatarArrived(win.missingIds) then
            build()
        end
    end))
end
Panel.open, Panel.close = open, close
Panel.rebuild = function() if win and win.gen == UI.gen then build() end end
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
