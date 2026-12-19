-- Each joiner's inventory (hotbar) is kept by the host, per Steam account and per host save, and given back when
-- that player joins again. The joiner reports its hotbar whenever it changes (checked every 2 s); items travel as
-- data with their game contents (CustomStruct via DLTHelper), so a bag comes back as the same bag.
-- File (host): DLT_Data/players_<saveslot>.json = { [steamId] = { name, at, items = { { s = slot, c, e } } } }
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.inv")

local Inv = {}
local MP
local HOTBAR_ACTORS = "Actors_4_55AAC2234773BCDFF49A6EA44BB324A6"
local CHECK_MS = 2000

local function World() return package.loaded["world"] end
local function slotName()
    local s = Core.saveSlot() or "noslot"
    return (s ~= "" and s or "noslot"):gsub("[^%w_]", "_")
end
local function fileName() return Core.DATA .. "players_" .. slotName() .. ".json" end

----------------------------------------------------------------- joiner: read / report / restore
-- { { s = slot (0-based), a = actor } } of everything in my hotbar
local function hotbarList(gm)
    local out, ksl = {}, Core.ksl()
    pcall(function()
        Core.forEach(gm.HotbarSlots, function(i, elem)
            pcall(function()
                Core.forEach(elem:get()[HOTBAR_ACTORS], function(_, sp)
                    local o = ksl:Conv_SoftObjectReferenceToObject(sp:get())
                    if o and o:IsValid() then out[#out + 1] = { s = i - 1, a = o } end
                end)
            end)
        end)
    end)
    return out
end
local function describe(list)
    local W, items = World(), {}
    if not (W and W.describeItem) then return items end
    for _, it in ipairs(list) do
        local ok, d = pcall(W.describeItem, it.a)
        if ok and d then d.s = it.s; items[#items + 1] = d end
    end
    return items
end
local lastSig, restoring = nil, false
local function signature(items)
    local parts = {}
    for _, d in ipairs(items) do parts[#parts + 1] = d.s .. ":" .. tostring(d.c) .. ":" .. tostring(d.e and d.e.n or "") .. ":" .. tostring(d.e and d.e.cs and #d.e.cs or 0) end
    return table.concat(parts, "|")
end
local function report(force)
    if MP.role ~= "client" or not MP.inWorld or MP.loading or restoring or not MP.invReady then return end
    local gm = Core.gameManager()
    if not gm then return end
    local items = describe(hotbarList(gm))
    local sig = signature(items)
    if sig == lastSig and not force then return end
    lastSig = sig
    MP.send(MP.hostId, { t = "inv", items = items }, true)
end
Inv.report = report

-- put items back into my hotbar (the game's own pick-up into a slot)
local function restore(items)
    local gm, W = Core.gameManager(), World()
    if not (gm and W and W.spawnLoose) or type(items) ~= "table" then return 0 end
    restoring = true
    local n = 0
    for _, d in ipairs(items) do
        if type(d) == "table" and type(d.c) == "string" then
            local a = W.spawnLoose(d.c, d.e)
            if a then
                -- (only the game's single-item pick-up: never a Lua table of actors into a struct, a known crash)
                local ok, err = pcall(function() gm["Pick Up Item in Hotbar Slot"](gm, a, tonumber(d.s) or 0, {}) end)
                if ok then
                    n = n + 1
                    MP.restoredItems = MP.restoredItems or {}
                    MP.restoredItems[a:GetAddress()] = true -- the join's "remove the host's items" pass skips these
                else
                    log("restore of %s into slot %s failed: %s", tostring(d.c), tostring(d.s), tostring(err))
                    pcall(function() a:K2_DestroyActor() end) -- never left lying under the map
                end
            end
            pcall(W.doneLoose)
        end
    end
    pcall(function() gm:SaveHotbar() end)
    for i = 0, 8 do pcall(function() gm:SetupHotbarVisual(i) end) end
    restoring = false
    log("inventory restored: %d of %d item(s); hotbar now holds %d", n, #items, #hotbarList(gm))
    return n
end

----------------------------------------------------------------- host: store / send back
local store, storeFile, dirtyAt = nil, nil, nil
local function load()
    local f = fileName()
    if store and storeFile == f then return store end
    store, storeFile = Core.readJson(f) or {}, f
    return store
end
local function save()
    if store and storeFile then Core.writeJson(storeFile, store) end
    dirtyAt = nil
end

local function onInv(from, m)
    if MP.role ~= "host" or type(m) ~= "table" or type(m.items) ~= "table" then return end
    local st = load()
    local p = MP.peers[from]
    st[tostring(from)] = { name = p and p.name or tostring(from), at = os.time(), items = m.items }
    dirtyAt = dirtyAt or os.clock() -- written to disk within a few seconds (not on every report)
end
local function onRestore(_, m)
    if MP.role ~= "client" or type(m) ~= "table" then return end
    local items = m.items or {}
    -- after the join's hotbar clean-up (it removes the host's items at +0..10 s)
    ExecuteWithDelay(11000, function() ExecuteInGameThread(function()
        if MP.role ~= "client" or not MP.inWorld then return end
        if #items > 0 then pcall(restore, items) end
        MP.invReady = true
        lastSig = nil
        pcall(report, true)
    end) end)
end

function Inv.onJoinerReady(peer)
    if MP.role ~= "host" then return end
    local rec = load()[tostring(peer)]
    local items = rec and rec.items or {}
    MP.send(peer, { t = "inv_restore", items = items }, true)
    log("%s joined: %d saved item(s) sent back", tostring(rec and rec.name or peer), #items)
end
function Inv.onSessionEnd() if dirtyAt then save() end; MP.invReady = false; lastSig = nil end

function Inv.init(mp)
    MP = mp
    MP.on("inv", onInv)
    MP.on("inv_restore", onRestore)
    LoopInGameThreadWithDelay(CHECK_MS, function()
        if MP.role == "client" then pcall(report, false) end
        if MP.role == "host" and dirtyAt and os.clock() - dirtyAt > 3 then pcall(save) end
    end)
    log("per-player inventories on")
    return Inv
end

return Inv
