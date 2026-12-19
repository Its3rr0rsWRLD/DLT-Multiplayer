-- First load of each save with DLT Multiplayer: an "experimental, back up first" notice.
--   * At once (before anything can change the save): a safety copy of the save's files goes to
--     <game folder>\Save Backups\<slot> <date>\  -- always, whatever the player picks.
--   * "Back up" also has the game write the loaded save as a new slot "<name>-backup" (shows in the save list).
--     The game writes it itself: the slot name is stored inside Slot.sav, so renaming a copy would corrupt it.
-- Asked once per save (DLT_Data/backup_asked.txt). Not shown to joiners (their slot is a copy of the host's).
local Core = require("DLT.core")
local UI = require("DLT.ui")
local log = Core.logger("DLT_MP.backup")

local B = {}
-- repeats fn every ms on the game thread until it returns true (UE4SS loops don't stop on a return value)
local function poll(ms, fn)
    local function step() ExecuteInGameThread(function()
        local ok, done = pcall(fn)
        if not (ok and done) then
            if not ok then log("poll error: %s", tostring(done)); return end
            ExecuteWithDelay(ms, step)
        end
    end) end
    ExecuteWithDelay(ms, step)
end
local MP
local ASKED = Core.DATA .. "backup_asked.txt"
local FILES = { "Slot.sav", "Player.sav", "Level.sav" }
local COL = { white = { R = 1, G = 1, B = 1, A = 1 }, dim = { R = 0.55, G = 0.55, B = 0.55, A = 1 }, red = { R = 0.8, G = 0.25, B = 0.2, A = 1 } }

local function asked(slot)
    for line in (Core.readFile(ASKED) or ""):gmatch("[^\r\n]+") do if line == slot then return true end end
    return false
end
local function markAsked(slot)
    local t = Core.readFile(ASKED) or ""
    Core.writeFile(ASKED, t .. slot .. "\n")
end

-- writes a file, creating its folders (Lua io can't make folders; SteamCore's helper can)
local function writeAll(path, data)
    local f = io.open(path, "wb") -- quiet first try: fails only while the folder doesn't exist yet
    if f then f:close(); return Core.writeFile(path, data) end
    local su = StaticFindObject("/Script/SteamCore.Default__SteamUtilities")
    pcall(function() su:WriteBytesToFile(true, path, { string.byte(" ") }) end)
    return Core.writeFile(path, data)
end

-- safety copy into <game folder>\Save Backups (Lua paths start in Binaries\Win64)
function B.safetyCopy(slot)
    local src = MP.saveDir() .. slot .. "\\"
    local stamp = os.date("%Y-%m-%d %H-%M")
    local dst = "../../../Save Backups/" .. slot .. " " .. stamp .. "/"
    local n = 0
    for _, f in ipairs(FILES) do
        local data = Core.readFile(src .. f)
        if data and writeAll(dst .. f, data) then n = n + 1 end
    end
    log("safety copy of %s: %d/%d files -> Save Backups\\%s %s", slot, n, #FILES, slot, stamp)
    return n == #FILES
end

-- the game saves the loaded world as "<name>-backup" (then goes back to the player's own slot)
function B.saveAsBackup(slot, done)
    local tag = slot:match("(_DLT_V%d+)$") or ""
    local base = slot:sub(1, #slot - #tag)
    local name = base .. "-backup" .. tag
    local i = 2
    while Core.readFile(MP.saveDir() .. name .. "\\Slot.sav") do name = base .. "-backup" .. i .. tag; i = i + 1 end
    local pc, gi, gm = Core.playerController(), FindFirstOf("DrugGI_C"), Core.gameManager()
    local ems = StaticFindObject("/Script/EasyMultiSave.Default__EMSFunctionLibrary")
    local function setSlot(n)
        pcall(function() gi.SaveSlotName = n end)
        pcall(function() ems:SetCurrentSaveGameName(pc, n) end)
    end
    setSlot(name)
    local ok, err = pcall(function() gm:SaveGame() end)
    log("backup save as %s: %s", name, ok and "started" or tostring(err))
    local tries = 0
    poll(500, function()
        tries = tries + 1
        local there = Core.readFile(MP.saveDir() .. name .. "\\Slot.sav") ~= nil
        if not there and tries < 20 then return false end
        setSlot(slot) -- every later save goes to the player's own slot again
        log("backup save %s %s; current slot back to %s", name, there and "written" or "NOT written", slot)
        if done then pcall(done, there, name) end
        return true
    end)
end

local box
local function closeBox()
    if not box then return end
    local b = box; box = nil
    pcall(function() b.poller:clear() end)
    if b.gen == UI.gen then pcall(function() b.root.widget:RemoveFromParent() end) end
    pcall(function()
        local pc = Core.playerController()
        Core.wbl():SetInputMode_GameOnly(pc, false)
        pc.bShowMouseCursor = false
    end)
end

function B.show(slot)
    if box then return end
    local root = UI.createRoot()
    if not root then return end
    local tree = root.tree
    UI.theme()
    box = { root = root, poller = UI.poller(), gen = UI.gen }
    UI.blurBackdrop(root.root, tree, 6, 0.55)
    local v = UI.new(UI.C.VBox, tree)
    local sb = UI.new(UI.C.SizeBox, tree); sb:SetWidthOverride(900); sb:AddChild(v)
    UI.place(root.root, sb, 0.5, 0.5, 0, 0, nil, nil, 0.5, 0.5)
    local function line(text, size, color)
        local t = UI.text(tree, text, size, color)
        pcall(function() t:SetJustification(1); t:SetAutoWrapText(true) end)
        return UI.add(v, t)
    end
    line("Back up this save?", 52, COL.white)
    UI.pad(line("DLT Multiplayer is experimental, and bugs could damage or lose save data. Back up this save before you play.",
        24, COL.white), 0, 14, 0, 10)
    local status = UI.text(tree, "", 20, COL.dim)
    pcall(function() status:SetJustification(1); status:SetAutoWrapText(true) end)
    local row = UI.new(UI.C.HBox, tree)
    local rs = UI.pad(UI.add(v, row), 0, 18, 0, 10)
    pcall(function() rs:SetHorizontalAlignment(2) end)
    local yes = UI.gameButton(tree, "Back up", "primary", 34, 26, 6)
    local no = UI.gameButton(tree, "No thanks", "normal", 34, 26, 6)
    UI.add(row, yes)
    UI.pad(UI.add(row, no), 16, 0, 0, 0)
    UI.add(v, status)
    UI.pad(line("A safety copy is also kept in the game folder, under Save Backups.", 16, COL.dim), 0, 10, 0, 0)
    local busy = false
    box.poller:onClick(yes, function()
        if busy then return end
        busy = true
        status:SetText(FText("Backing up..."))
        B.saveAsBackup(slot, function(ok, name)
            if not box then return end
            if ok then
                status:SetText(FText("Backed up. It's in your save list as " .. name:gsub("_DLT_V%d+$", "") .. "."))
                ExecuteWithDelay(1800, function() ExecuteInGameThread(closeBox) end)
            else
                busy = false
                status:SetText(FText("The backup save couldn't be written. Your safety copy is in Save Backups."))
            end
        end)
    end)
    box.poller:onClick(no, function() if not busy then closeBox() end end)
    root.widget:AddToViewport(220)
    pcall(function()
        local pc = Core.playerController()
        Core.wbl():SetInputMode_UIOnlyEx(pc, root.widget, 0, false)
        pc.bShowMouseCursor = true
    end)
    box.poller:start()
    log("asked about backing up %s", slot)
end

-- a world loaded: first time for this save?
local function onWorld()
    if MP.role == "client" or MP.loading then return end
    if MP.dev and not Core.readFile(Core.DATA .. "backuptest.txt") then return end -- test pairs run unattended
    -- the game instance's slot is the one this session loaded (EasyMultiSave's stored name can be stale)
    local slot
    pcall(function() slot = FindFirstOf("DrugGI_C").SaveSlotName:ToString() end)
    if not slot or slot == "" or not Core.readFile(MP.saveDir() .. slot .. "\\Slot.sav") then slot = Core.saveSlot() end
    if not slot or slot == "" or slot:find("%-backup%d*_DLT_V%d+$") or asked(slot) then return end
    if not Core.readFile(MP.saveDir() .. slot .. "\\Slot.sav") then return end
    markAsked(slot)
    pcall(B.safetyCopy, slot) -- the files on disk are still the save as it was before this session
    -- UI only once the world has fully settled (a widget made mid-load broke the level and crashed, test 00:06)
    local started, readyAt = os.clock(), nil
    poll(500, function()
        if MP.loading then return false end
        local W = package.loaded["world"]
        local ready = W and W.isReady and W.isReady()
        if ready and not readyAt then readyAt = os.clock() end
        if readyAt and os.clock() - readyAt >= 2 then pcall(B.show, slot); return true end
        if os.clock() - started > 90 then log("world never got ready; no notice for %s (safety copy kept)", slot); return true end
        return false
    end)
end

function B.init(mp)
    MP = mp
    Core.onNew("/Game/BP/Player/GameManager/GameManager.GameManager_C", function()
        ExecuteWithDelay(500, function() ExecuteInGameThread(function()
            local ok, err = pcall(onWorld)
            if not ok then log("error: %s", tostring(err)) end
        end) end)
    end)
    UI.onWorldChange(function() if box then pcall(function() box.poller:clear() end); box = nil end end)
    RegisterConsoleCommandGlobalHandler("dlt_mp_dev_backup", function(_, p)
        ExecuteInGameThread(function()
            local slot = Core.saveSlot()
            if p[1] == "show" then B.show(slot)
            elseif p[1] == "save" then B.saveAsBackup(slot)
            elseif p[1] == "copy" then B.safetyCopy(slot) end
        end)
        return true
    end)
    log("first-load backup notice on")
end

return B
