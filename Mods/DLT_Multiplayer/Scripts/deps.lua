-- Dependencies: DLT_Multiplayer needs the Mod Manager (DLT_ModSettings).
-- A copy ships inside this mod (bundled\DLT_ModSettings). If the Mod Manager is missing at startup
-- it is installed automatically and a popup on the main menu lets the player keep or remove both.
local Core = require("DLT.core")
local UI = require("DLT.ui")
local log = Core.logger("DLT_MP.deps")

local D = {}
local MODS = "ue4ss/Mods/"
local SELF = "DLT_Multiplayer"
local DEP = "DLT_ModSettings"

local function exists(path) local f = io.open(path, "rb"); if f then f:close(); return true end return false end

-- Writes a file, creating its folders (Lua io can't make folders; SteamCore's helper can).
local function writeAll(path, data)
    local f = io.open(path, "wb") -- quiet first try: fails only if the folder doesn't exist yet
    if f then f:write(data); f:close(); return true end
    local su = StaticFindObject("/Script/SteamCore.Default__SteamUtilities")
    local abs = path
    local ok = pcall(function() su:WriteBytesToFile(true, abs, { string.byte(" ") }) end)
    return ok and Core.writeFile(path, data)
end

local function readManifest(dir)
    local m = Core.readFile(dir .. "manifest.txt")
    local out = {}
    if m then for line in m:gmatch("[^\r\n]+") do if line:match("%S") then out[#out + 1] = line end end end
    return out
end

local function modsTxtSet(name, on)
    local path = MODS .. "mods.txt"
    local txt = Core.readFile(path) or ""
    local line = name .. " : " .. (on and "1" or "0")
    local replaced
    txt, replaced = txt:gsub("[^\r\n]*" .. name .. "%s*:%s*%d", line)
    if replaced == 0 then txt = line .. "\n" .. txt end
    Core.writeFile(path, txt)
end

-- Lua io and UE both resolve relative paths from Binaries\Win64, so no prefix is needed.
local function absBase() return "" end

function D.depInstalled()
    return exists(MODS .. DEP .. "/Scripts/main.lua")
end

-- Copies bundled\DLT_ModSettings into Mods\ and enables it. Returns true when it installed something.
function D.ensure()
    if D.depInstalled() then return false end
    local src = MODS .. SELF .. "/bundled/" .. DEP .. "/"
    local files = readManifest(src)
    if #files == 0 then log("no bundled %s to install", DEP); return false end
    local base = absBase()
    for _, rel in ipairs(files) do
        local data = Core.readFile(src .. rel)
        if not data or not writeAll(base .. MODS .. DEP .. "/" .. rel, data) then
            log("failed to install %s", rel); return false
        end
    end
    writeAll(base .. MODS .. DEP .. "/enabled.txt", "")
    writeAll(base .. MODS .. "DLT_Data/schemas/index.json", Core.readFile(MODS .. "DLT_Data/schemas/index.json") or "[]")
    writeAll(base .. MODS .. "DLT_Data/settings/.keep", "")
    modsTxtSet(DEP, true)
    Core.writeFile(MODS .. SELF .. "/dep_installed.flag", "1")
    log("installed %s automatically (%d files)", DEP, #files)
    return true
end

-- Disables and deletes both mods' files (folders stay empty; UE4SS skips them).
function D.removeBoth()
    for _, name in ipairs({ SELF, DEP }) do
        modsTxtSet(name, false)
        os.remove(MODS .. name .. "/enabled.txt")
        for _, rel in ipairs(readManifest(MODS .. name .. "/")) do os.remove(MODS .. name .. "/" .. rel) end
    end
    log("removed both mods")
end

----------------------------------------------------------------- popup
local popup = nil
local function closePopup()
    if not popup then return end
    popup.poller:clear()
    if popup.gen == UI.gen then
        pcall(function() if popup.root.widget:IsValid() then popup.root.widget:RemoveFromParent() end end)
        if popup.restoreMenus then popup.restoreMenus() end
    end
    popup = nil
end
-- the popup dies with the main menu's world: forget it untouched
UI.onWorldChange(function() if popup then pcall(function() popup.poller:clear() end); popup = nil end end)

local COL = { white = { R = 1, G = 1, B = 1, A = 1 }, dim = { R = 0.45, G = 0.45, B = 0.45, A = 1 } }

function D.showPopup(onRemove)
    if popup then return end
    local root = UI.createRoot()
    if not root then return end
    local tree = root.tree
    popup = { root = root, poller = UI.poller(), gen = UI.gen }
    UI.theme()
    popup.restoreMenus = UI.hideGameMenus()
    UI.blurBackdrop(root.root, tree, 6, 0.45)
    -- centred column in the style of the game's Settings screen
    local v = UI.new(UI.C.VBox, tree)
    local sb = UI.new(UI.C.SizeBox, tree); sb:SetWidthOverride(820); sb:AddChild(v)
    UI.place(root.root, sb, 0.5, 0.5, 0, 0, nil, nil, 0.5, 0.5)
    local function line(text, size, color)
        local t = UI.text(tree, text, size, color)
        pcall(function() t:SetJustification(1); t:SetAutoWrapText(true) end)
        local s = UI.add(v, t)
        return s
    end
    line("Mod Manager required", 52, COL.white)
    UI.pad(line("Multiplayer needs the Mod Manager mod, so we installed it for you. Restart the game once to finish setting it up.",
        26, COL.white), 0, 14, 0, 6)
    UI.pad(line("Don't want them? You can remove both mods instead.", 20, COL.dim), 0, 0, 0, 28)
    local row = UI.new(UI.C.HBox, tree)
    local rs = UI.add(v, row)
    pcall(function() rs:SetHorizontalAlignment(2) end)
    -- (asks for a restart: a Restart now button when DLTHelper can do it)
    if UI.canRestart and UI.canRestart() then
        local rb = UI.restartButton(tree, popup.poller, 34)
        UI.pad(UI.add(row, rb), 0, 0, 16, 0)
        popup.poller:onClick(rb, function() os.remove(MODS .. SELF .. "/dep_installed.flag") end)
    end
    local keep = UI.gameButton(tree, (UI.canRestart and UI.canRestart()) and "Later" or "Keep both", (UI.canRestart and UI.canRestart()) and "normal" or "primary", 34, 26, 6)
    local remove = UI.gameButton(tree, "Remove both", "normal", 34, 26, 6)
    UI.add(row, keep)
    UI.pad(UI.add(row, remove), 16, 0, 0, 0)
    popup.poller:onClick(keep, function()
        os.remove(MODS .. SELF .. "/dep_installed.flag")
        closePopup()
    end)
    popup.poller:onClick(remove, function()
        D.removeBoth()
        os.remove(MODS .. SELF .. "/dep_installed.flag")
        closePopup()
        if onRemove then onRemove() end
    end)
    root.widget:AddToViewport(200)
    popup.poller:start()
end

function D.pendingNotice() return exists(MODS .. SELF .. "/dep_installed.flag") end

return D
