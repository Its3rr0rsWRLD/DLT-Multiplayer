-- stations.lua - shared station state for DLT_Multiplayer (weed plots, drying racks, meth tables, trays, shelves).
--
-- ONE action pipeline per level authority (World.isAuthority(level); fallback: the host):
--  * STATE: the authority streams every changed station of its level with a VERSION number (one counter per
--    authority, strictly increasing): at once after any action, and ~1/s as a safety net.
--  * ACTIONS (St.ACT): every interaction is an action kind with explicit rules -
--      plant, water, harvest, plot_touch, rack_hang, rack_take, st_set, st_take. (Shelves/containers: world.lua.)
--    On a non-authority the game's own code runs first (PREDICT: the item lands on / leaves his own hotbar),
--    then the action goes to the authority as a REQUEST with an id. The authority handles requests strictly in
--    arrival order (reliable ordered channel), checks each against ITS station (validate), applies it (apply),
--    bumps the station's version, answers ok/deny with its new state + version, and streams the state.
--  * A player with requests in flight for a station ignores incoming state for it; afterwards it ignores any
--    state older than the last answer's version. So the stream can never undo a pending prediction.
--  * ROLLBACK (deny or no answer in 10 s): a take removes exactly the items THAT request gave (recorded by
--    object at the hook, each item belongs to one request only); a put re-syncs to the authority's state.
--  * The authority's own interactions need no request: its game already did them; it streams at once.
--  * Receivers apply state through the game's own functions (OnLoadPlot, OnSetStrain/OnSetDryness,
--    SetMethColor...) and copy the plant's visible parts (seeds, plant scale), only when the local value is off by
--    more than a tolerance, so the local tick keeps things smooth between updates.
-- The ACT table has the shape of MP.action (validate / apply / take=rollback by items); switching is a few lines.
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.st")

local St = { applying = false, debug = false, trace = false }
local MP, S, World

local function now() return os.clock() end
local function valid(o) return o ~= nil and type(o) == "userdata" and o.IsValid ~= nil and o:IsValid() end
-- valid AND not already destroyed (a destroyed child actor stays IsValid until garbage collection)
local function alive(o)
    if not valid(o) then return false end
    local ok, r = pcall(function() return Core.ksl():IsValid(o) end)
    if ok and r == false then return false end
    local ok2, d = pcall(function() return o:IsActorBeingDestroyed() end)
    if ok2 and d == true then return false end
    return true
end
St.alive = alive
local function str(v)
    if v == nil then return "" end
    if type(v) == "string" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    return ok and s or tostring(v)
end
local function num(v) if type(v) == "number" then return v end; return tonumber(v) or 0 end
local function r4(v) return math.floor(num(v) * 10000 + 0.5) / 10000 end
local function far(a, b, tol) return math.abs(num(a) - num(b)) > tol end
local function pathOf(obj)
    if not valid(obj) then return nil end
    local full = obj:GetFullName()
    return full:match("^%S+%s+(.+)$") or full
end
local function copy(t)
    if type(t) ~= "table" then return t end
    local o = {}
    for k, v in pairs(t) do o[k] = copy(v) end
    return o
end
local function tr(fmt, ...) if St.trace then log("[trace] " .. fmt, ...) end end
-- cached per world by Core.find (no local cache: a handle kept across worlds crashes on IsValid)
local function resolve(path)
    if not path or path == "" then return nil end
    return Core.load(path, (path:gsub("%.[^%./]+$", "")))
end
-- value of a hook parameter (nil if unreadable)
local function pget(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    if ok then return v end
    return nil
end
-- an out "Success?" parameter: true unless it says false
local function succeeded(p) local v = pget(p); if type(v) == "boolean" then return v end; return true end

----------------------------------------------------------------- strain (FWeedStrainStruct) codec
local SF = {
    name = "StrainName_4_3B456B904D7F89FADF48B5B45811F9EC",
    gs   = "GrowthSpeed_8_B6E6D29143DFA21EA7512CA460DFC14A",
    y    = "Yield_11_B6F9353540A600F451C5B5ACEFF35595",
    wu   = "WaterUsage_32_40AA5D0D454F145FADFE2F857B739451",
    thc  = "THCcontent_25_EF63A0FB4BCB57EDC6D876AFD0D872A2",
    cbd  = "CBDcontent_26_D3451F3B466832EBF2C25CA597BF7025",
    v    = "Value_13_55DD873C4688365FB87703B5C78A41EA",
    col  = "Colortint_16_86020D1C41A2994E15E65D8475A28889",
    mat  = "Material_19_8610C1184E8DBED9C89802814EB4DA56",
    gid  = "GeneticID_29_82C5C2B84D67CDBF0A11118928B2BD21",
    q    = "OffspringQuality_35_CB514BB8459A933F834C9884BD77E8C1",
}
St.SF = SF

-- struct userdata -> plain table (JSON-safe)
-- lightRead: only the strain's identity (what strainId compares). The stream's every-second comparison reads every
-- station; a full strain is ~12 property reads plus a path lookup per bud, 12 per drying rack, and made single
-- stations cost 10-20 ms (test.9 work, 2026-12-20). The full read happens when a station is actually sent.
local lightRead = false
local function readStrain(s)
    if s == nil then return nil end
    local t = {}
    if lightRead then
        pcall(function() t.n = str(s[SF.name]) end)
        pcall(function() t.g = str(s[SF.gid]) end)
        pcall(function() t.q = math.tointeger(num(s[SF.q])) or 0 end)
        return t
    end
    pcall(function() t.n = str(s[SF.name]) end)
    pcall(function() t.gs = num(s[SF.gs]) end)
    pcall(function() t.y = math.tointeger(num(s[SF.y])) or 0 end)
    pcall(function() t.wu = num(s[SF.wu]) end)
    pcall(function() t.thc = num(s[SF.thc]) end)
    pcall(function() t.cbd = num(s[SF.cbd]) end)
    pcall(function() t.v = math.tointeger(num(s[SF.v])) or 0 end)
    pcall(function()
        local c = s[SF.col]
        local sc = c.SpecifiedColor
        t.c = { num(sc.R), num(sc.G), num(sc.B), num(sc.A), num(c.ColorUseRule) }
    end)
    pcall(function() t.m = pathOf(s[SF.mat]) end)
    pcall(function() t.g = str(s[SF.gid]) end)
    pcall(function() t.q = math.tointeger(num(s[SF.q])) or 0 end)
    return t
end
St.readStrain = readStrain

-- identity of a strain (empty strain = "")
local function strainId(t)
    if not t then return "" end
    return (t.n or "") .. "|" .. (t.g or "") .. "|" .. tostring(t.q or 0)
end
St.strainId = strainId

-- plain table -> table UE4SS can write into a FWeedStrainStruct property/param
local function makeStrain(t)
    t = t or {}
    local c = t.c or { 1, 1, 1, 1, 0 }
    return {
        [SF.name] = FText(t.n or ""),
        [SF.gs] = t.gs or 0,
        [SF.y] = math.tointeger(t.y or 0) or 0,
        [SF.wu] = t.wu or 0,
        [SF.thc] = t.thc or 0,
        [SF.cbd] = t.cbd or 0,
        [SF.v] = math.tointeger(t.v or 0) or 0,
        [SF.col] = { SpecifiedColor = { R = c[1], G = c[2], B = c[3], A = c[4] }, ColorUseRule = math.tointeger(c[5] or 0) or 0 },
        [SF.mat] = resolve(t.m),
        [SF.gid] = t.g or "",
        [SF.q] = math.tointeger(t.q or 0) or 0,
    }
end
St.makeStrain = makeStrain

----------------------------------------------------------------- hotbar
local HOTBAR_ACTORS = "Actors_4_55AAC2234773BCDFF49A6EA44BB324A6"
function St.hotbarItems()
    local out, gm, ksl = {}, Core.gameManager(), Core.ksl()
    if not gm then return out end
    pcall(function()
        Core.forEach(gm.HotbarSlots, function(_, elem)
            pcall(function()
                Core.forEach(elem:get()[HOTBAR_ACTORS], function(_, sp)
                    local o = ksl:Conv_SoftObjectReferenceToObject(sp:get())
                    if valid(o) then out[o:GetAddress()] = o end
                end)
            end)
        end)
    end)
    return out
end

----------------------------------------------------------------- station kinds
local WG = {
    stage = "IsGrowing?_12_6F76939A4DD73B27660770A993B06F1A",
    prog  = "Progress_4_8669ECAC4D6631FAAC70499A19F50424",
    water = "Water_5_5F1D4F14442F3B2E29A65784C0B32244",
    strain = "Strain_8_FFFAD3EC43B99FF1CF3EBDBA42925CAC",
}
local DS = {
    started = "Started?_1_AAED83774AA9EB91CA72DA833A17C34E",
    prog    = "Progress_4_A866AA5D476B2AF37650D2952AA54CDD",
    upkeep  = "Upkeep_13_948D9EC24DC0BB4E384FA88131A069A1",
    ing     = "StartingIngredients_8_181DD1794C7906FE8C68DFAA33F5936A",
}

local function readStationInfo(info)
    local t = { s = false, p = 0, u = 0, i = {} }
    pcall(function() t.s = info[DS.started] == true end)
    pcall(function() t.p = r4(info[DS.prog]) end)
    pcall(function() t.u = r4(info[DS.upkeep]) end)
    pcall(function()
        Core.forEach(info[DS.ing], function(_, e) t.i[#t.i + 1] = pathOf(e:get()) or "" end)
    end)
    return t
end
local function makeStationInfo(t)
    local ing = {}
    for _, p in ipairs(t.i or {}) do local c = resolve(p); if c then ing[#ing + 1] = c end end
    return { [DS.started] = t.s == true, [DS.prog] = t.p or 0, [DS.upkeep] = t.u or 0, [DS.ing] = ing }
end
local function sameList(a, b)
    a, b = a or {}, b or {}
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local RACK_COMPS = { "ChildActor", "ChildActor1", "ChildActor2", "ChildActor3", "ChildActor4", "ChildActor5",
    "ChildActor6", "ChildActor7", "ChildActor8", "ChildActor9" }
local function rackComps(actor)
    local out = {}
    for _, n in ipairs(RACK_COMPS) do
        local ok, c = pcall(function() return actor[n] end)
        if not ok or not valid(c) then break end
        out[#out + 1] = c
    end
    return out
end

local K = {}
St.kinds = K

-- Tolerances for "is the local value far enough off to correct it" (units as the game stores them).
local TOL = { plotP = 0.02, plotW = 0.03, dry = 0.05, meth = 0.02, vg = 0.04 }
St.TOL = TOL

-- The plant's visible parts, copied from the station's owner so every screen shows the same stage
-- (seed in the dirt, sprout, plant size). Per component: visible, hidden in game, rel. location XYZ, rel. scale XYZ.
local VIS_COMPS = { W = "Weed", S = "Seeds", SS = "SeedScene" }
local function readVis(a)
    local out = {}
    for tag, name in pairs(VIS_COMPS) do
        pcall(function()
            local c = a[name]
            if not valid(c) then return end
            local l, s = c.RelativeLocation, c.RelativeScale3D
            out[tag] = { c.bVisible == true, c.bHiddenInGame == true, r4(l.X), r4(l.Y), r4(l.Z), r4(s.X), r4(s.Y), r4(s.Z) }
        end)
    end
    return out
end
local function writeVis(a, vis)
    if type(vis) ~= "table" then return end
    for tag, name in pairs(VIS_COMPS) do
        local v = vis[tag]
        if type(v) == "table" then
            pcall(function()
                local c = a[name]
                if not valid(c) then return end
                if (c.bVisible == true) ~= (v[1] == true) then c:SetVisibility(v[1] == true, false) end
                if (c.bHiddenInGame == true) ~= (v[2] == true) then c:SetHiddenInGame(v[2] == true, false) end
                local l, s = c.RelativeLocation, c.RelativeScale3D
                if far(l.X, v[3], 0.5) or far(l.Y, v[4], 0.5) or far(l.Z, v[5], 0.5) then
                    c:K2_SetRelativeLocation({ X = v[3], Y = v[4], Z = v[5] }, false, {}, false)
                end
                -- (never the plant mesh's scale: it is always 1, its size is a material value - see plantRule)
                if tag ~= "W" and (far(s.X, v[6], 0.01) or far(s.Y, v[7], 0.01) or far(s.Z, v[8], 0.01)) then
                    c:SetRelativeScale3D({ X = v[6], Y = v[7], Z = v[8] })
                end
            end)
        end
    end
end
local function visDiffers(a, b)
    a, b = a or {}, b or {}
    for tag in pairs(VIS_COMPS) do
        local x, y = a[tag], b[tag]
        if x and y and (x[1] ~= y[1] or x[2] ~= y[2] or far(x[5], y[5], 0.5) or far(x[8], y[8], 0.03)) then return true end
    end
    return false
end
St.readVis = readVis

-- The seed in the dirt: the game hides it with a timeline that only runs on the machine that planted. A copied plot
-- kept it forever, and the owner kept sending "seed visible" back (user test 2026-12-18 20:20). Rule on every
-- machine: once the plant is past SEED_GONE growth (or no longer in the growing stage), the seed is hidden.
local SEED_GONE = 0.04
local function seedRule(a, g, p)
    if g == 0 or (g == 1 and (p or 0) < SEED_GONE) then return end -- (stage 0: just planted / empty, leave it)
    pcall(function()
        local c = a.Seeds
        if valid(c) and c.bVisible == true then c:SetVisibility(false, false) end
    end)
end
St.seedRule = seedRule

-- The plant itself (user test 2026-12-19 17:47): after a harvest the game hides the plant mesh ("Weed"), and only
-- the planter's own grow timeline shows it again. Copied visibility (writeVis) carried that "hidden" state between
-- players, and after a level reload the owner's freshly loaded pots read as hidden / zero-size too, so both screens
-- kept invisible (but still harvestable) plants, also after replanting. Rule on every machine, applied on the owner
-- before it reads (so a bad state is never sent) and on everyone after copying (so one never sticks): a pot past the
-- seed stage, or fully grown, shows its plant mesh at the size its growth says.
local PLOT_REFRESH = { "UpdatePlantSize", "SetIdleBasedOnGrowthState", "SetLeafMat", "UpdateDirtcolor", "updateCollisionSize" }
-- HOW THE GAME SIZES A PLANT (from its blueprint bytecode, 2026-12-19): the plant mesh component ("Weed") always
-- keeps scale 1 (the class default); the size is the material parameter "Scale", set by SetGrowthScale(x), which
-- also stores x in VisualGrowth. UpdatePlantSize() = SetGrowthScale(GrowthProgress). The grow animation (FInterpTo
-- VisualGrowth -> GrowthProgress, then SetGrowthScale) only runs on the machine that planted. So on everyone else the
-- material stayed at its old size: writing VisualGrowth directly (as this file did) changes the number, not the
-- picture. Earlier mod versions also squeezed the mesh component (1% at planting, then 15% - Brady's "stuck at
-- 10%" plants); that is undone here. Rule on every machine, every second for every pot (St.refreshPlants):
--   mesh component scale 1, visible; the material size = the growth (1 when grown, nothing when empty).
local plantFixLogged = 0
-- The pot's "Pollen" particles: the blueprint turns them on when the plant is grown (stage 2) and only HarvestWeed turns
-- them off. A harvest on the other machine left them on here over an empty pot (host's screen, 2026-12-19 21:14).
local pollenLogged = 0
local pollenSet = {}   -- [pot address] = what this rule last set (acts only on a change: never restarts the effect)
local function pollenRule(a, g)
    pcall(function()
        local pc = a.Pollen
        if not valid(pc) then return end
        local want = g == 2
        local key = a:GetAddress()
        if pollenSet[key] == want then return end
        pollenSet[key] = want
        local on = pc:IsActive() == true
        if on ~= want then
            if want then pc:Activate(false) else pc:Deactivate() end
            if pollenLogged < 20 then pollenLogged = pollenLogged + 1; log("plant rule: pollen %s (stage %s)", want and "on" or "off", tostring(g)) end
        end
    end)
end
local function plantRule(a, g, p)
    p = p or 0
    pollenRule(a, g)
    if g ~= 1 and g ~= 2 then return false end
    local fixed = false
    pcall(function()
        local want = (g == 2) and 1.0 or math.max(0, math.min(1, p))
        local w = a.Weed
        if valid(w) then
            local sc = w.RelativeScale3D
            if sc and math.abs((tonumber(sc.X) or 1) - 1) > 0.01 then
                w:SetRelativeScale3D({ X = 1, Y = 1, Z = 1 }); fixed = true
            end
            if g == 2 or p >= SEED_GONE then
                if w.bVisible ~= true then w:SetVisibility(true, false); fixed = true end
                if w.bHiddenInGame == true then w:SetHiddenInGame(false, false); fixed = true end
            end
        end
        local vgNow = tonumber(num(a.VisualGrowth)) or 0
        if math.abs(vgNow - want) > 0.01 or fixed then
            a:SetGrowthScale(want) -- the material size (and VisualGrowth), like the planter's own animation
            pcall(function() a:updateCollisionSize() end)
            if math.abs(vgNow - want) > 0.1 or fixed then
                fixed = true
                if plantFixLogged < 20 then
                    plantFixLogged = plantFixLogged + 1
                    log("plant rule: plant size %.2f -> %.2f (stage %d)%s", vgNow, want, g, fixed and "" or "")
                end
            end
        end
    end)
    return fixed
end
St.plantRule = plantRule

local function plotLoad(a, g, p, w, s)
    a:OnLoadPlot({ [WG.stage] = g, [WG.prog] = p, [WG.water] = w, [WG.strain] = makeStrain(s) })
end
K.plot = {
    classes = { "BP_Object_WeedPlot_C", "BP_Weedbucket_C" },
    hookClass = "/Game/BP/Drugs/Weed/BP_Object_WeedPlot.BP_Object_WeedPlot_C",
    read = function(a)
        local t = { k = "plot" }
        t.g = math.tointeger(num(a.GrowthStage)) or 0
        t.p = r4(a.GrowthProgress)
        t.w = r4(a.WaterAmount)
        t.sw = a.SprinklerWatered == true
        t.b = a["GrowthBoost?"] == true
        t.s = readStrain(a.Strain)
        t.vg = r4(a.VisualGrowth)
        seedRule(a, t.g, math.max(t.p or 0, t.vg or 0)) -- (the owner's own copy too, before its parts are read)
        if plantRule(a, t.g, t.p) then t.vg = r4(a.VisualGrowth) end -- never send a hidden / shrunk grown plant
        t.vi = readVis(a)
        return t
    end,
    -- GrowthBoost? comes from boost zones each machine computes itself: sent, never a reason to correct
    differs = function(a, b)
        return a.g ~= b.g or strainId(a.s) ~= strainId(b.s) or a.sw ~= b.sw
            or far(a.p, b.p, TOL.plotP) or far(a.w, b.w, TOL.plotW) or far(a.vg, b.vg, TOL.vg) or visDiffers(a.vi, b.vi)
    end,
    apply = function(a, t)
        local g0 = math.tointeger(num(a.GrowthStage)) or 0
        -- someone else watered this pot (its water rises here): the watering effect, like the waterer sees
        local w0 = tonumber(num(a.WaterAmount)) or 0
        local _ = w0 -- (the watering effect comes from the waterer's own st_fx message, see St.sendFx)
        -- a plant that jumps straight from empty to grown only shows once it went through the growing stage
        if t.g == 2 and g0 ~= 2 then
            plotLoad(a, 1, 0.999, t.w, t.s)
            pcall(function() a.VisualGrowth = 0.999 end)
            for _, fn in ipairs(PLOT_REFRESH) do pcall(function() a[fn](a) end) end
        end
        if t.g == g0 and t.g ~= 0 and strainId(readStrain(a.Strain)) == strainId(t.s) then
            -- same stage: only the numbers; the game's own growth visuals keep running untouched
            pcall(function() a.GrowthProgress = t.p end)
            pcall(function() a.WaterAmount = t.w end)
        else
            plotLoad(a, t.g, t.p, t.w, t.s)
        end
        pcall(function() a.SprinklerWatered = t.sw == true end)
        pcall(function() a["GrowthBoost?"] = t.b == true end)
        local vg = t.vg or t.p
        -- a just-planted pot: the planter's VisualGrowth can still hold the previous plant's size for a moment
        -- (the partner saw a half-grown plant flash before the seed, user test 20:55): a new plant starts at its progress
        if t.g == 1 and (t.p or 0) < 0.05 then vg = t.p or 0 end
        if g0 ~= t.g or far(a.VisualGrowth, vg, TOL.vg / 2) then
            pcall(function() a.VisualGrowth = vg end)
            for _, fn in ipairs(PLOT_REFRESH) do pcall(function() a[fn](a) end) end
        else
            pcall(function() a:UpdateDirtcolor() end)
        end
        -- last: the owner's visible seed / plant parts (OnLoadPlot has no seed stage). A just-planted pot: the
        -- planter's plant mesh still has the previous plant's size until its grow timeline runs (the partner saw
        -- a half-grown plant flash, user 22:08), so only the seed parts are copied then.
        local vi = t.vi
        if t.g == 1 and (t.p or 0) < SEED_GONE and type(vi) == "table" then
            vi = { S = vi.S, SS = vi.SS }
            -- (the plant starts at its own tiny growth through the game's material size, not a squeezed mesh)
            pcall(function() a:SetGrowthScale(t.p or 0) end)
        end
        writeVis(a, vi)
        seedRule(a, t.g, math.max(t.p or 0, t.vg or 0))
        plantRule(a, t.g, t.p)
    end,
}

local DRYWEED = "/Game/BP/Drugs/Weed/Drying/BP_DryingWeed.BP_DryingWeed_C"
-- The rack's "Drying weeds" array is the truth (the game updates it at once); the hanging child actors are only
-- the visuals and the game removes a collected one a few frames later (measured: a read right after
-- CollectDriedWeed still shows it). So counts, validation and takes use the array (t.a); slots (t.w) are visuals.
local DW = { d = "Dryness_2_6AE5565E43E009064CE500B82C7ACBFC", s = "Strain_5_ECFF740E480B84C402E0C5983EBB409D" }
local function readRackArray(a)
    local out = {}
    pcall(function()
        Core.forEach(a["Drying weeds"], function(_, e)
            local x = e:get()
            out[#out + 1] = { d = r4(x[DW.d]), s = readStrain(x[DW.s]) }
        end)
    end)
    return out
end
K.rack = {
    classes = { "BP_DryingRack_Base_C", "BP_DryingRack_Lvl2_C" },
    hookClass = "/Game/BP/Drugs/Weed/Drying/BP_DryingRack_Base.BP_DryingRack_Base_C",
    read = function(a)
        local t = { k = "rack", w = {} }
        for i, c in ipairs(rackComps(a)) do
            local ch = c.ChildActor
            if alive(ch) then t.w[i] = { d = r4(ch.Dryness), s = readStrain(ch.Strain) } else t.w[i] = false end
        end
        t.a = readRackArray(a)
        return t
    end,
    differs = function(a, b)
        local x, y = a.a or {}, b.a or {}
        if #x ~= #y then return true end
        for i = 1, #x do
            if strainId(x[i].s) ~= strainId(y[i].s) or far(x[i].d, y[i].d, TOL.dry) then return true end
        end
        if #a.w ~= #b.w then return true end
        for i = 1, #a.w do
            if (a.w[i] == false) ~= (b.w[i] == false) then return true end
        end
        return false
    end,
    apply = function(a, t)
        local cls = resolve(DRYWEED)
        local list = {}
        if t.a then
            for _, x in ipairs(t.a) do list[#list + 1] = { [DW.d] = x.d, [DW.s] = makeStrain(x.s) } end
        end
        for i, c in ipairs(rackComps(a)) do
            local want, ch = t.w[i], c.ChildActor
            if not want then
                if alive(ch) then c:SetChildActorClass(nil) end
            else
                local fresh = false
                if not alive(ch) then c:SetChildActorClass(cls); ch = c.ChildActor; fresh = true end
                if valid(ch) then
                    if fresh or strainId(readStrain(ch.Strain)) ~= strainId(want.s) then ch:OnSetStrain(makeStrain(want.s)) end
                    if fresh or far(ch.Dryness, want.d, TOL.dry / 2) then ch:OnSetDryness(want.d) end
                end
                if not t.a then list[#list + 1] = { [DW.d] = want.d, [DW.s] = makeStrain(want.s) } end
            end
        end
        -- the array of what hangs on the rack (its collect/harvest functions use it): from t.a, never from the
        -- child actors (one being removed by the game would come back)
        pcall(function() a["Drying weeds"] = list end)
    end,
}

local function infoDiffers(a, b)
    return a.s ~= b.s or not sameList(a.i, b.i) or far(a.p, b.p, TOL.meth) or far(a.u, b.u, TOL.meth)
end

K.meth = {
    classes = { "Object_Drugstation_MethTable_C", "Object_Drugstation_MethTable_Tier2_C", "Object_Drugstation_MethTable_Tier3_C" },
    hookClass = "/Game/BP/BuildingItems/DrugStations/Meth/Object_Drugstation_MethTable.Object_Drugstation_MethTable_C",
    read = function(a)
        local t = readStationInfo(a.DrugStationInfo)
        t.k = "meth"
        return t
    end,
    differs = infoDiffers,
    apply = function(a, t)
        a.DrugStationInfo = makeStationInfo(t)
        pcall(function() a:SetMethColor() end)
    end,
}

local function trayRead(kind, a)
    local t = readStationInfo(a.StationInfo)
    t.k = kind
    t.pa = r4(a.ProgressAmount)
    t.mc = pathOf(a.MethClass) or ""
    return t
end
local function trayDiffers(a, b) return infoDiffers(a, b) or a.mc ~= b.mc or far(a.pa, b.pa, TOL.meth) end
local function trayApply(a, t)
    a.StationInfo = makeStationInfo(t)
    a.ProgressAmount = t.pa or 0
    pcall(function() a.MethClass = resolve(t.mc) end)
end

K.cool = {
    classes = { "BP_CoolingTray_C", "BP_CoolingTray_Advanced_C", "BP_CoolingTray_Advanced2_C" },
    hookClass = "/Game/BP/BuildingItems/DrugStations/Meth/BP_CoolingTray.BP_CoolingTray_C",
    read = function(a) return trayRead("cool", a) end,
    differs = trayDiffers,
    apply = function(a, t) trayApply(a, t); pcall(function() a:SetColor(t.pa or 0) end) end,
}

K.cryst = {
    classes = { "BP_methCrystallizationTray_C" },
    hookClass = "/Game/BP/BuildingItems/DrugStations/Meth/BP_methCrystallizationTray.BP_methCrystallizationTray_C",
    read = function(a) return trayRead("cryst", a) end,
    differs = trayDiffers,
    apply = function(a, t) trayApply(a, t); pcall(function() a:SetMethColor() end) end,
}

local KIND_ORDER = { "plot", "rack", "meth", "cool", "cryst" }
St.KIND_ORDER = KIND_ORDER

-- Every station actor in the world: list of { actor, kind }
function St.scan()
    local out, seen = {}, {}
    for _, kn in ipairs(KIND_ORDER) do
        for _, cn in ipairs(K[kn].classes) do
            for _, a in ipairs(FindAllOf(cn) or {}) do
                if valid(a) then
                    local addr = a:GetAddress()
                    if not seen[addr] then
                        seen[addr] = true
                        local cd = false
                        pcall(function() cd = a:GetFName():ToString():find("^Default__") ~= nil end)
                        if not cd then out[#out + 1] = { actor = a, kind = kn } end
                    end
                end
            end
        end
    end
    return out
end

-- AUTOMATIC FIELDS (2026-12-19, see autosync.lua): besides each kind's own read/apply (which also drives the
-- visuals), every game (Blueprint) field of the station travels as the engine's own text (t.x, via DLTHelper's
-- DLTH_Snapshot) and is written with the engine's own import before the kind's apply. No field can be forgotten
-- (the pot's Strain, light/sprinkler, a rack's whole weeds array with each bud's drying time, a meth station's
-- StationInfo...). Skipped: fields world.lua owns (placement), the local grow animation, pointers (C++ skips them).
local GEN_SKIP = { SavedMeshMats = true, ObjectAdditionalExtent = true, DailyExpenses = true, StoredTransform = true,
    TraceActorTags = true, ObjectGridSize = true, MovementGridDistance = true, VisualGrowth = true }
local GREC, GSEP = "\30", "\31"
local function genRead(actor)
    if type(DLTH_Snapshot) ~= "function" then return nil end
    local s
    pcall(function() s = DLTH_Snapshot(actor:GetAddress(), "text") end)
    if type(s) ~= "string" or s == "" then return nil end
    local keep = {}
    for rec in (s .. GREC):gmatch("(.-)" .. GREC) do
        local name = rec:match("^(.-)" .. GSEP)
        if name and not GEN_SKIP[name] and not name:find("^Timeline") and not name:find("__Direction_") and not name:find("_Alpha_") then
            keep[#keep + 1] = rec
        end
    end
    return table.concat(keep, GREC)
end
local genFails = {}
local function genApply(actor, x)
    if type(x) ~= "string" or x == "" or type(DLTH_ImportMany) ~= "function" then return end
    local _, failed = DLTH_ImportMany(actor:GetAddress(), x)
    if failed and failed ~= "" and not genFails[failed] then genFails[failed] = true; log("automatic fields refused: %s", failed) end
end
-- STATION CHECKER: the level's authority sends a fingerprint of every station's fields every 5 s ("st_h"); the
-- others compare and log the exact station + field that differ ("OUT OF SYNC station <key>: <fields>"). Fields
-- that count up on both machines between updates (growth, water, light, drying/cooking progress) are not compared
-- as text; a rack's bud count is compared instead. A difference is logged only when it is seen twice in a row
-- (an update can be on its way). Console: dlt_mp_st sync
local CHECK_SKIP = { GrowthProgress = true, GrowthStep = true, WaterAmount = true, LightAmount = true, ProgressAmount = true,
    UpkeepUsage = true, weeds = true, ["Drying weeds"] = true, StationInfo = true } -- the rack's field is "Drying weeds"
    -- (each bud's drying time counts up on both games; its bud COUNT is compared instead)
local function fieldHashes(actor)
    local out = {}
    if type(DLTH_Snapshot) ~= "function" then return out end
    local s
    pcall(function() s = DLTH_Snapshot(actor:GetAddress(), "hash") end)
    if type(s) ~= "string" then return out end
    for rec in (s .. GREC):gmatch("(.-)" .. GREC) do
        local name, h = rec:match("^(.-)" .. GSEP .. "(.*)$")
        if name and not GEN_SKIP[name] and not CHECK_SKIP[name] and not name:find("^Timeline") and not name:find("_Alpha_")
            and not name:find("__Direction_") then out[name] = h end
    end
    return out
end
St.check = { sent = 0, compared = 0, diffs = {}, seen = {} }
-- the automatic fields minus the ones that count up every second on both machines (growth, water, drying...):
-- comparing the whole text re-sent EVERY station EVERY second (test.8 lag, 2026-12-19 22:09). The kinds' own
-- differs() still compare those values with their tolerances, and every station is re-sent every 15 s anyway.
local stableMemo, stableN = {}, 0
local function stable(x)
    if type(x) ~= "string" then return x end
    local s = stableMemo[x]
    if s then return s end
    if stableN >= 2000 then stableMemo, stableN = {}, 0 end
    stableN = stableN + 1
    local keep = {}
    for rec in (x .. GREC):gmatch("(.-)" .. GREC) do
        local name = rec:match("^(.-)" .. GSEP)
        if name and not CHECK_SKIP[name] then keep[#keep + 1] = rec end
    end
    s = table.concat(keep, GREC)
    stableMemo[x] = s
    return s
end
local function differs(kind, a, b)
    if K[kind].differs(a, b) then return true end
    -- automatic fields only when both reads carry them (the every-second reads don't: see St.read)
    if a and b and a.x and b.x then return stable(a.x) ~= stable(b.x) end
    return false
end
St.genRead = function(actor) return genRead(actor) end

-- full = also the automatic fields (t.x). Exporting them for every station every second took 50-100 ms per pass
-- on the host (test.8 lag spikes, 2026-12-19 22:15), so the every-second reads are the kinds' own cheap reads and
-- t.x is added only when a station is sent, plus a few stations per second in turn (flush).
function St.read(actor, kind, full, light)
    lightRead = light == true
    local ok, t = pcall(K[kind].read, actor)
    lightRead = false
    if ok then
        if t and full then pcall(function() t.x = genRead(actor) end) end
        return t
    end
    log("read %s failed: %s", kind, tostring(t))
    return nil
end

-- Run fn as a remote change: our hooks and hostonly.lua's money/XP gate ignore what the game does inside.
local function applyGuarded(fn)
    local mpWas = MP and MP.applying
    St.applying = true
    if MP then MP.applying = true end
    local ok, err = pcall(fn)
    if MP then MP.applying = mpWas end
    St.applying = false
    return ok, err
end
St.applyGuarded = applyGuarded
function St.apply(actor, kind, t)
    local ok, err = applyGuarded(function()
        if t and t.x then genApply(actor, t.x) end -- every game field first, then the kind's own apply + visuals
        K[kind].apply(actor, t)
    end)
    if not ok then log("apply %s failed: %s", kind, tostring(err)) end
    return ok
end

----------------------------------------------------------------- identity
-- Placed objects are keyed by World.idOf (netId), anything else (e.g. meth trays) by actor FName, which is
-- identical on host and joiner right after the joiner loads the host's save.
-- Child actors (planter plots, shelf sections) are keyed "<parent key>/<child actor component name>".
local function rootKey(a)
    if World and World.idOf then
        local ok, id = pcall(World.idOf, a)
        if ok and id ~= nil then return tostring(id) end
        local base = resolve("/Game/BP/BuildingItems/Object_base.Object_base_C")
        local isObj = true
        pcall(function() isObj = a:IsA(base) end)
        if isObj then return nil end
    end
    local ok, n = pcall(function() return a:GetFName():ToString() end)
    return ok and n or nil
end

function St.keyOf(a)
    local parent
    pcall(function() parent = a:GetParentActor() end)
    if valid(parent) then
        local pk = rootKey(parent)
        if not pk then return nil end
        local cn = "?"
        pcall(function() cn = a:GetParentComponent():GetFName():ToString() end)
        return pk .. "/" .. cn
    end
    return rootKey(a)
end

-- key -> { actor, kind } for the current world. Rebuilt every 5 s, or at once when a key is missing
-- (at most twice a second): no full FindAllOf scan per stream tick.
local index, indexTime = {}, -100
local function reindex(force)
    if not force and now() - indexTime < 20 then return index end -- a full scan of every station class (~20 ms on a test save); a missing key forces one
    if force and now() - indexTime < 0.5 then return index end
    indexTime = now()
    index = {}
    for _, e in ipairs(St.scan()) do
        local k = St.keyOf(e.actor)
        if k then index[k] = e end
    end
    return index
end
St.reindex = reindex
local function find(key)
    local e = reindex()[key]
    if e and valid(e.actor) then return e end
    e = reindex(true)[key]
    if e and valid(e.actor) then return e end
    return nil
end
St.find = find

----------------------------------------------------------------- authority and routing
local function level()
    if World and World.level then
        local ok, l = pcall(World.level)
        if ok then return l or "" end
    end
    return (MP and MP.myArea and MP.myArea()) or ""
end
St.level = level

function St.isAuthority(lv)
    if not (MP and MP.role) then return false end
    if World and World.isAuthority then
        local ok, r = pcall(World.isAuthority, lv)
        if ok and r ~= nil then return r == true end
    end
    return MP.role == "host"
end
function St.ownerOf(lv)
    if World and World.levelOwner then
        local ok, r = pcall(World.levelOwner, lv)
        if ok and r then return r end
    end
    return MP.hostId
end

-- Only while actually playing in a world (never on the main menu or during a level load).
local function active()
    return MP ~= nil and MP.role ~= nil and not MP.loading and (MP.role == "host" or MP.inWorld == true)
end

----------------------------------------------------------------- state stream (authority -> level), versioned
local A                -- MP.action
local function ekey(key) return "st:" .. key end
local sent = {}        -- authority: [key] = { t = last sent state, at = time }
local audience = {}    -- authority: peers in my level -> last seen
local known = {}       -- requester: [key] = last local state I know of (rack array/slots, plot)
local recheck = {}     -- authority: [key] = time to look again after my own action (timelines finish later)
local stats = { sent = 0, applied = 0, requests = 0, answered = 0, denied = 0, revoked = 0, skipped = 0, merged = 0 }
St.stats = stats

local function othersInLevel(lv)
    local n, set = 0, {}
    for peer, p in pairs(MP.peers or {}) do
        if peer ~= MP.me and (p.area == lv or (p.pos and p.pos.area == lv)) then n = n + 1; set[peer] = true end
    end
    return n, set
end

local function sendStates(u, vv, to)
    local m = { t = "st", lv = level(), u = u, v = vv, au = MP.me }
    if to then MP.route(to, m) else MP.toAll(m) end
end

-- Authority: stream one station right now (after an action), with a new version.
local function publish(key, e, to)
    local t = St.read(e.actor, e.kind, true)
    if not t then return end
    local v = A.stamp(ekey(key))
    sent[key] = { t = t, at = now() }
    stats.sent = stats.sent + 1
    sendStates({ [key] = t }, { [key] = v }, to)
    tr("publish %s v%d%s", key, v, to and (" to " .. tostring(to)) or "")
end

local BATCH = 24
-- slice, slices: only every slices-th station, starting at slice (1-based). The stations' own every-second reads
-- cost 15-30 ms per pass on the host (Lua property reads, ~30 stations: test.9 work, 2026-12-20), so the pass is
-- split over four 250 ms ticks. A full send (new player) still covers every slice.
local fullLeft = 0
local prof = { read = 0, send = 0, out = 0, sends = 0, worstMs = 0, worst = "" } -- the last flush call's timing
local function flush(full, slice, slices)
    local lv = level()
    if not St.isAuthority(lv) then return end
    local n, set = othersInLevel(lv)
    -- someone new in the level: send everything (a player counts as gone after 10 s away)
    for peer in pairs(set) do
        if not audience[peer] then full = true end
        audience[peer] = now()
    end
    for peer, seen in pairs(audience) do if now() - seen > 10 then audience[peer] = nil end end
    if n == 0 then sent = {}; return end
    if slices then
        if full then fullLeft = slices end
        full = fullLeft > 0
        if fullLeft > 0 then fullLeft = fullLeft - 1 end
    end
    local keys = {}
    for key in pairs(reindex()) do keys[#keys + 1] = key end
    table.sort(keys)
    local u, vv, count = {}, {}, 0
    local function out()
        if count > 0 then sendStates(u, vv); stats.sent = stats.sent + count end
        u, vv, count = {}, {}, 0
    end
    prof = { read = 0, send = 0, out = 0, sends = 0, worstMs = 0, worst = "" }
    local budget = slices and 1 or 4 -- stations whose automatic fields are compared this pass (in turn, see St.read)
    local idx = reindex()
    for i, key in ipairs(keys) do
        local e = idx[key]
        if e and valid(e.actor) and (not slices or (i - 1) % slices == slice - 1) then
            local c0 = os.clock()
            local t = St.read(e.actor, e.kind, false, true) -- light: strains as identity only
            local last = sent[key]
            -- the safety resend: 45 s (was 15 s: a full read + send of every station; the checker and the
            -- automatic-field rotation catch drift now)
            local send = t and (full or not last or differs(e.kind, last.t, t) or now() - last.at > 45)
            if t and not send and budget > 0 and now() - (last.xAt or 0) >= 5 then
                budget = budget - 1
                last.xAt = now()
                local x = genRead(e.actor)
                if stable(x) ~= stable(last.t.x) then send = true; t.x = x end
            end
            if send then
                local x = t.x
                t = St.read(e.actor, e.kind, true) or t -- the full state goes out (whole strains + automatic fields)
                if x and not t.x then t.x = x end
                if not t.x then t.x = genRead(e.actor) end
                u[key] = t; vv[key] = A.stamp(ekey(key)); count = count + 1
                sent[key] = { t = t, at = now() }
                if count >= BATCH then out() end
                prof.sends = prof.sends + 1
            end
            local ms = (os.clock() - c0) * 1000
            if send then prof.send = prof.send + ms else prof.read = prof.read + ms end
            if ms > prof.worstMs then prof.worstMs, prof.worst = ms, e.kind .. " " .. key .. (send and " (sent)" or "") end
        end
    end
    local s0 = os.clock()
    out()
    prof.out = (os.clock() - s0) * 1000
end
St.flush = flush

local function remember(key, e) known[key] = St.read(e.actor, e.kind) end
local appliedX = {} -- receiver: [key] = automatic fields last written here

-- Receiver: write a station state if the local one is off by more than the tolerance.
local function applyState(key, t)
    local e = find(key)
    if not (e and e.kind == t.k) then return end
    local cur = St.read(e.actor, e.kind)
    -- the automatic fields: written when they changed since the last state applied here
    local xNew = t.x ~= nil and stable(t.x) ~= stable(appliedX[key])
    if cur and (differs(e.kind, cur, t) or xNew) then
        if t.x then appliedX[key] = t.x end
        St.apply(e.actor, e.kind, t)
        stats.applied = stats.applied + 1
        tr("applied %s %s", e.kind, key)
    end
    remember(key, e)
end

local function onState(from, m)
    if m.lv ~= level() or St.isAuthority(m.lv) or type(m.u) ~= "table" then return end
    for key, t in pairs(m.u) do
        local ek = ekey(key)
        if A.isPending(ek) then
            stats.skipped = stats.skipped + 1 -- my own request on it is in flight: its answer brings the state
        elseif A.newer(ek, type(m.v) == "table" and m.v[key] or nil, m.au or from) then
            applyState(key, t)
        end
    end
end

-- A requester whose action was denied asks for the station's current state.
local function onPull(from, m)
    if m.lv ~= level() or not St.isAuthority(m.lv) then return end
    local e = find(m.key)
    if e then publish(m.key, e, from) end
end

-- station checker (see CHECK_SKIP above): authority side
local function budCount(e)
    if e.kind ~= "rack" then return nil end
    local t = St.read(e.actor, "rack")
    return t and type(t.a) == "table" and #t.a or nil
end
-- a few stations per second in turn (a burst over every station cost tens of ms on a big save)
local checkQueue = {}
local function sendChecks()
    local lv = level()
    if othersInLevel(lv) == 0 then return end
    if #checkQueue == 0 then
        for key in pairs(reindex()) do checkQueue[#checkQueue + 1] = key end
        if #checkQueue == 0 then return end
    end
    local h, n = {}, 0
    while #checkQueue > 0 and n < 2 do -- 2 per call: each one is a full field export
        local key = table.remove(checkQueue)
        local e = reindex()[key]
        if e and valid(e.actor) then h[key] = { f = fieldHashes(e.actor), n = budCount(e) }; n = n + 1 end
    end
    if n == 0 then return end
    St.check.sent = St.check.sent + 1
    MP.toAll({ t = "st_h", lv = lv, h = h })
end
-- the other side: compare
local function onChecks(from, m)
    if m.lv ~= level() or St.isAuthority(m.lv) or type(m.h) ~= "table" then return end
    local diffs = {}
    for key, w in pairs(m.h) do
        local e = find(key)
        if not e then
            diffs[key] = "missing here"
        elseif not A.isPending(ekey(key)) then
            local mine, bad = fieldHashes(e.actor), {}
            for name, hv in pairs(w.f or {}) do if mine[name] ~= hv then bad[#bad + 1] = name end end
            local n = budCount(e)
            if w.n and n ~= w.n then bad[#bad + 1] = string.format("buds %s vs %s", tostring(n), tostring(w.n)) end
            if #bad > 0 then table.sort(bad); diffs[key] = table.concat(bad, ", ") end
        end
    end
    St.check.compared = St.check.compared + 1
    -- each message carries a few stations: only those are updated (seen twice in a row = logged)
    for key in pairs(m.h) do
        local d = diffs[key]
        if d then
            if St.check.seen[key] == d and St.check.diffs[key] ~= d then
                log("OUT OF SYNC station %s: %s", key, d)
                St.check.diffs[key] = d
            end
        else
            St.check.diffs[key] = nil
        end
        St.check.seen[key] = d
    end
end
St.sendChecks, St.onChecks = sendChecks, onChecks

----------------------------------------------------------------- items a take gave me (for an exact rollback)
-- UE4SS calls Lua hooks on Blueprint functions AFTER the function ran, so a take can't be stopped up front:
-- the item is already on my hotbar. Each request records the items IT produced, by object: new hotbar items
-- since the last 100 ms snapshot (plus pickups spawned next to the station) that no other request owns.
local lastHotbar = {}
local assigned = {}    -- [item address] = time it was given to a request
function St.snapshotHotbar() lastHotbar = St.hotbarItems() end
local spawned = {}
function St.trackSpawn(o)
    local t = now()
    spawned[#spawned + 1] = { o = o, t = t }
    while #spawned > 0 and spawned[1].t < t - 3 do table.remove(spawned, 1) end
end

-- Remove items a take gave this player (through the game's own hotbar function).
function St.revoke(items)
    local gm, n = Core.gameManager(), 0
    for _, o in ipairs(items or {}) do
        if valid(o) then
            local ok = pcall(function() gm:DropItemInHotbarSlot(o, true) end)
            if not ok or (o:IsValid() and St.hotbarItems()[o:GetAddress()]) then pcall(function() gm:DeleteItemFromHotbar(o, {}) end) end
            pcall(function() if o:IsValid() then o:K2_DestroyActor() end end)
            n = n + 1
        end
    end
    St.snapshotHotbar()
    return n
end

local function grab(token, actor)
    local max = token.max or 99
    local got = {}
    for addr, o in pairs(St.hotbarItems()) do
        if #token.items >= max then break end
        if not token.base[addr] and not assigned[addr] then
            token.items[#token.items + 1] = o; got[#got + 1] = o; assigned[addr] = now()
        end
    end
    local loc
    if valid(actor) then pcall(function() loc = actor:K2_GetActorLocation() end) end
    for _, s in ipairs(spawned) do
        if #token.items >= max then break end
        if s.t >= token.t0 - 0.3 and valid(s.o) and not assigned[s.o:GetAddress()] then
            local near = loc == nil
            pcall(function()
                local l = s.o:K2_GetActorLocation()
                near = (l.X - loc.X) ^ 2 + (l.Y - loc.Y) ^ 2 + (l.Z - loc.Z) ^ 2 < 400 * 400
            end)
            if near then token.items[#token.items + 1] = s.o; got[#got + 1] = s.o; assigned[s.o:GetAddress()] = now() end
        end
    end
    -- the authority already said no: whatever shows up now goes straight back
    if token.denied and #got > 0 then
        stats.revoked = stats.revoked + St.revoke(got)
        log("late item(s) of a denied %s removed", tostring(token.act))
    end
end

----------------------------------------------------------------- actions (MP.action kinds)
-- Requester-side tokens: [n] = { act, key, items = {objects}, take, max, denied }.
local tokens, tokenN = {}, 0

-- index in the rack array of the bud a take wants (same strain, driest first); nil = none left
local function findBud(cur, a)
    local best, bd
    for i, x in ipairs(cur.a or {}) do
        if (not a.sid or strainId(x.s) == a.sid) and (not best or num(x.d) > bd) then best, bd = i, num(x.d) end
    end
    return best
end
-- the hanging bud to take down for it (the requester's slot if it still hangs there)
local function budSlot(cur, a)
    local function ok(x) return x and (not a.sid or strainId(x.s) == a.sid) end
    if a.slot and ok(cur.w[a.slot]) then return a.slot end
    for i, x in ipairs(cur.w) do if ok(x) then return i end end
    for i, x in ipairs(cur.w) do if x then return i end end
    return nil
end
local function rackCapacity(cur)
    local n = #cur.w
    return n > 0 and n or 6
end
-- "cur already shows the result of the take that produced s" (the product is gone)
K.meth.taken = function(cur, s) return cur.s == s.s and not far(cur.p, s.p, 0.05) end
local function trayTaken(cur, s) return cur.mc == s.mc and cur.s == s.s and not far(cur.pa, s.pa, 0.05) end
K.cool.taken, K.cryst.taken = trayTaken, trayTaken

-- The watering effect for a partner's watering: the can's own water-stream particles (template read from any
-- watering can in the level) above the pot, plus the game's watering sound, for ~1.5 s.
local WATER_SOUND = "/Game/Sounds/FX/Sound_FX_watering.Sound_FX_watering"
function St.sendFx(fx, key)
    if not (MP and MP.role and MP.toAll and key) then return end
    pcall(MP.toAll, { t = "st_fx", fx = fx, key = key }, nil, false)
end
function St.waterSound(actor)
    local gps, gm = Core.gameplayStatics(), Core.gameManager()
    if not (gps and gm and valid(actor)) then return end
    local tNow = os.clock()
    if St.waterSoundAt and tNow - St.waterSoundAt < 0.6 then return end -- one watering wets several pots at once
    St.waterSoundAt = tNow
    local loc = actor:K2_GetActorLocation()
    local snd = StaticFindObject(WATER_SOUND)
    if not (snd and snd:IsValid()) and LoadAsset then snd = LoadAsset(WATER_SOUND) end
    if snd and snd:IsValid() then gps:PlaySoundAtLocation(gm, snd, { X = loc.X, Y = loc.Y, Z = loc.Z + 25 }, { Pitch = 0, Yaw = 0, Roll = 0 }, 1, 1, 0, nil, nil, nil) end
end
local waterTpl
function St.waterFx(actor, opt)
    if not valid(actor) then return end
    local gps, gm = Core.gameplayStatics(), Core.gameManager()
    if not (gps and gm) then return end
    local loc = actor:K2_GetActorLocation()
    local at = { X = loc.X, Y = loc.Y, Z = loc.Z + 25 }
    local tNow = os.clock()
    local playSound = not St.waterSoundAt or tNow - St.waterSoundAt > 0.6 -- one watering wets several pots at once
    if playSound then St.waterSoundAt = tNow end
    if playSound then pcall(function()
        local snd = StaticFindObject(WATER_SOUND)
        if not (snd and snd:IsValid()) and LoadAsset then snd = LoadAsset(WATER_SOUND) end
        if snd and snd:IsValid() then gps:PlaySoundAtLocation(gm, snd, at, { Pitch = 0, Yaw = 0, Roll = 0 }, 1, 1, 0, nil, nil, nil) end
    end) end
    if not (waterTpl and waterTpl:IsValid()) then
        waterTpl = nil
        -- the watering can has no world particles (the waterer's blue drops are on-screen only): the game's own
        -- precision-sprinkler spray is the effect shown over the pot for the partner
        pcall(function()
            local p = "/Game/Assets/FX/FX_SprinklerPrecision.FX_SprinklerPrecision"
            local t = StaticFindObject(p)
            if not (t and t:IsValid()) and LoadAsset then t = LoadAsset(p) end
            if t and t:IsValid() then waterTpl = t end
        end)
    end
    if not (waterTpl and waterTpl:IsValid()) then
        waterTpl = nil
        pcall(function()
            local pscls = StaticFindObject("/Script/Engine.ParticleSystemComponent")
            for _, can in ipairs(FindAllOf("PickupItem_WateringCan_C") or {}) do
                if valid(can) then
                    local c = can:GetComponentByClass(pscls)
                    if c and c:IsValid() and c.Template and c.Template:IsValid() then waterTpl = c.Template; break end
                end
            end
        end)
    end
    log("watering effect at %s: sound + %s", tostring(actor:GetFName():ToString()), waterTpl and "water particles" or "NO particle template (no can in the level)")
    if not waterTpl then return end
    local okS, errS = pcall(function()
        local tpl, rot = waterTpl, St.WATER_ROT or { Pitch = 0, Yaw = 0, Roll = 0 }
        if opt and opt.tpl then
            local t2 = StaticFindObject(opt.tpl)
            if not (t2 and t2:IsValid()) and LoadAsset then t2 = LoadAsset(opt.tpl) end
            if t2 and t2:IsValid() then tpl = t2 end
        end
        if opt and opt.rot then rot = opt.rot end
        if opt and opt.dz then at.Z = loc.Z + opt.dz end
        local psc = gps:SpawnEmitterAtLocation(gm, tpl, at, rot, { X = 1, Y = 1, Z = 1 }, true, 0, true)
        log("water emitter: %s at %.0f,%.0f,%.0f", (psc and psc:IsValid()) and psc:GetFName():ToString() or "NONE", at.X, at.Y, at.Z)
        if psc and psc:IsValid() then
            ExecuteWithDelay(1500, function() ExecuteInGameThread(function()
                pcall(function() if psc:IsValid() then psc:DeactivateSystem() end end)
            end) end)
        end
    end)
    if not okS then log("water emitter spawn failed: %s", tostring(errS)) end
end

-- Rules per action: validate(cur, args, e) on the authority against ITS station, apply(actor, cur, args, e).
-- take = true: the requester got items; a deny/timeout removes exactly those (rollback).
local RULES = {
    plant = { kind = "plot",
        validate = function(cur) if cur.g ~= 0 then return false, "That pot is already planted" end; return true end,
        apply = function(actor, _, a) K.plot.apply(actor, a.st) end },
    water = { kind = "plot", quiet = true,
        validate = function() return true end,
        apply = function(actor, _, a)
            -- someone else watered (my pot's water rises here): show it like the game does for the one watering
            local before = tonumber(num(actor.WaterAmount)) or 0
            pcall(function() actor.WaterAmount = a.w end)
            pcall(function() actor:UpdateDirtcolor() end)
            local _ = before -- (effect: St.sendFx from the waterer)
        end },
    harvest = { kind = "plot", take = true,
        validate = function(cur)
            if cur.g == 2 or (cur.g == 1 and num(cur.p) >= 0.98) then return true end
            return false, "Someone already harvested that plant"
        end,
        apply = function(actor, _, a) K.plot.apply(actor, a.st) end },
    -- after a plant/water: the requester's plant visuals and water settled (seed placed, timelines done)
    plot_touch = { kind = "plot", quiet = true,
        validate = function(cur, a)
            if cur.g == a.st.g and strainId(cur.s) == strainId(a.st.s) then return true end
            return false, "plot changed"
        end,
        apply = function(actor, cur, a) local t = copy(a.st); t.p = cur.p; K.plot.apply(actor, t) end },
    -- Count sanity (user 2026-12-19 21:07: one hanging bud gave Owen 4 when clicked fast): every take removes one
    -- bud from the rack's real contents (its array) on the owner, so takes never outnumber the buds.
    rack_take = { kind = "rack", take = true,
        -- Count-based: the owner handles take requests one at a time (that is the queue), each take removes exactly
        -- one bud, and a take is refused only when no bud is left. A rack with 6 buds gives 6 takes, however fast
        -- or by how many players. (test.6-9 also refused a take whose exact hanging spot was empty on the owner:
        -- the two games can draw the buds in different spots, so Brady's own takes were refused and rolled back,
        -- "Someone else took that bud", 2026-12-20 18:17.)
        validate = function(cur)
            if #(cur.a or {}) == 0 then return false, "The rack is empty" end
            return true
        end,
        apply = function(actor, cur, a)
            local t = copy(cur)
            table.remove(t.a, findBud(cur, a) or #t.a)
            local slot = budSlot(cur, a)
            if not slot or t.w[slot] == false then
                -- that spot is already empty here: clear another visible bud, so the picture matches the count
                slot = nil
                for i = #t.w, 1, -1 do if t.w[i] then slot = i; break end end
            end
            if slot then t.w[slot] = false end
            -- the visible buds never outnumber the real ones
            local shown = {}
            for i, x in ipairs(t.w) do if x then shown[#shown + 1] = i end end
            for k = #shown, #t.a + 1, -1 do t.w[shown[k]] = false end
            K.rack.apply(actor, t)
        end },
    rack_hang = { kind = "rack",
        validate = function(cur)
            if #(cur.a or {}) < rackCapacity(cur) then return true end
            return false, "The rack is full"
        end,
        apply = function(actor, cur, a)
            local t, i = copy(cur), nil
            t.a = t.a or {}
            t.a[#t.a + 1] = { d = a.d or 0, s = a.s }
            if a.slot and cur.w[a.slot] == false then i = a.slot end
            if not i then for j, x in ipairs(cur.w) do if not x then i = j; break end end end
            if i then t.w[i] = { d = a.d or 0, s = a.s } end
            K.rack.apply(actor, t)
        end },
    st_set = { -- meth table / trays: start, refuel, put product in
        validate = function() return true end,
        apply = function(actor, _, a, e) K[e.kind].apply(actor, a.st) end },
    st_take = { take = true, -- meth table / trays: take the product
        validate = function(cur, a, e)
            if K[e.kind].taken(cur, a.st) then return false, "Someone else took it" end
            return true
        end,
        apply = function(actor, _, a, e) K[e.kind].apply(actor, a.st) end },
}
St.RULES = RULES

local function stationFor(args, kind)
    if args.lv ~= level() then return nil, "not in that place any more" end
    local e = find(args.key)
    if not e or e.kind ~= (kind or args.k) then return nil, "station not found" end
    return e
end

local function rollbackOp(name, args, reason, token, ctx)
    stats.denied = stats.denied + 1
    if token then
        token.denied = true
        if token.take and not ctx.levelGone then
            local n = St.revoke(token.items)
            stats.revoked = stats.revoked + n
            log("%s on %s undone (%s): removed %d item(s)", name, tostring(args.key), tostring(reason), n)
        elseif not token.take then
            log("%s on %s refused (%s); taking the owner's state", name, tostring(args.key), tostring(reason))
        end
    end
    -- the answer to a deny carries no state: ask for it (my prediction is gone, so the stream may write again)
    if not ctx.levelGone then MP.route(St.ownerOf(args.lv), { t = "st_pull", key = args.key, lv = args.lv }) end
end

local function defineActions()
    for name, r in pairs(RULES) do
        A.define("st." .. name, {
            authority = function(args) return St.ownerOf(args.lv) end,
            entity = function(args) return ekey(args.key) end,
            timeout = 6000,
            quiet = r.quiet,
            validate = function(args)
                local e, why = stationFor(args, r.kind)
                if not e then return false, why end
                local cur = St.read(e.actor, e.kind)
                if not cur then return false, "station unreadable" end
                return r.validate(cur, args, e)
            end,
            apply = function(args, from)
                local e = assert(stationFor(args, r.kind))
                local cur = St.read(e.actor, e.kind)
                local ok, err = applyGuarded(function() r.apply(e.actor, cur, args, e) end)
                if not ok then error(err) end
                local s = St.read(e.actor, e.kind)
                sent[args.key] = { t = s, at = now() } -- the delta carries it to everyone
                tr("applied request %s on %s from %s", name, args.key, tostring(from))
                return { s = s }
            end,
            delta = function(args, result) return { key = args.key, lv = args.lv, s = result and result.s } end,
            onDelta = function(d, ctx)
                if type(d) ~= "table" or type(d.s) ~= "table" or d.lv ~= level() or St.isAuthority(d.lv) then return end
                -- my own answer while I still have later requests on this station: the last answer brings the state
                if ctx.own and A.isPending(ctx.entity) then return end
                applyState(d.key, d.s)
            end,
            predict = function(args) return tokens[args.n] end, -- the game already did it; the token holds its items
            rollback = function(args, reason, token, ctx) rollbackOp(name, args, reason, token, ctx) end,
            commit = function(args) tokens[args.n] = nil end,
        })
    end
end

-- Requester: send one action for a station I just used.
local function request(kind, key, name, args, token)
    args.key, args.lv, args.k = key, level(), kind
    tokenN = tokenN + 1
    args.n = tokenN
    token.act, token.key = name, key
    tokens[tokenN] = token
    stats.requests = stats.requests + 1
    tr("request %s #%d on %s (%d items)", name, tokenN, key, #token.items)
    A.run("st." .. name, args, function(ok, why)
        stats.answered = stats.answered + 1
        tr("answer %s #%d: %s %s", name, args.n, ok and "ok" or "DENIED", tostring(why or ""))
        -- (a denied take's token stays 3 s more: an item the game hands out late is still found and removed)
        if not ok then
            local n = args.n
            ExecuteWithDelay(3000, function() ExecuteInGameThread(function() tokens[n] = nil end) end)
        end
    end)
end

----------------------------------------------------------------- what each hooked game function means
-- on[fn](actor, key, params...) -> list of { action, args, take = bool, max = items expected, items = known items }
local function setOn(kind) return function(a) return { { "st_set", { st = K[kind].read(a) } } } end end
local function takeOn(kind) return function(a) return { { "st_take", { st = K[kind].read(a) }, take = true } } end end

-- Rack takes/hangs are counted from the rack's array (what the game changed), so a nested call of the same
-- interaction adds nothing and two quick clicks in one frame are still two requests (measured: a time
-- window merged real clicks and let buds through twice).
local function rackTake(a, key, pStrain, pOk)
    if not succeeded(pOk) then return nil end
    local s = readStrain(pget(pStrain))
    local sid = (s and s.n and s.n ~= "") and strainId(s) or nil
    local before, after = known[key], K.rack.read(a)
    known[key] = after
    local n = (before and before.a) and (#before.a - #after.a) or 1
    local slot
    if before and before.w then
        for i, x in ipairs(before.w) do if x and not after.w[i] then slot = i; break end end
    end
    local out = {}
    for i = 1, n do out[#out + 1] = { "rack_take", { sid = sid, slot = i == 1 and slot or nil }, take = true, max = 1 } end
    return out
end

K.plot.on = {
    StartGrowth = function(a, key, _, pOk)
        if not succeeded(pOk) then return nil end
        local st = K.plot.read(a); known[key] = st
        return { { "plant", { st = st }, touch = true } }
    end,
    WaterPlot = function(a, key) St.sendFx("water", key); local st = K.plot.read(a); known[key] = st; return { { "water", { w = st.w }, touch = true } } end,
    OnWaterPlot = function(a, key) St.sendFx("water", key); local st = K.plot.read(a); known[key] = st; return { { "water", { w = st.w }, touch = true } } end,
    HarvestFunc = function(a, key, pOk)
        if not succeeded(pOk) then return nil end
        local before, st = known[key], K.plot.read(a)
        known[key] = st
        if before and before.g == 0 and st.g == 0 then return nil end -- nothing was harvested by this call
        return { { "harvest", { st = st }, take = true } }
    end,
}
K.rack.on = {
    CollectDriedWeed = rackTake,
    HarvestDriedWeed = rackTake,
    AddWeedToRack = function(a, key, pStrain, pOk)
        if not succeeded(pOk) then return nil end
        local before, after = known[key], K.rack.read(a)
        known[key] = after
        local n = (before and before.a) and (#after.a - #before.a) or 1
        local slot, s
        if before and before.w then
            for i, x in ipairs(after.w) do if x and not before.w[i] then slot = i; s = x.s; break end end
        end
        s = s or readStrain(pget(pStrain))
        local out = {}
        for i = 1, n do out[#out + 1] = { "rack_hang", { s = s, d = 0, slot = i == 1 and slot or nil } } end
        return out
    end,
}
K.meth.on = { StartTable = setOn("meth"), RefuelTable = setOn("meth"), HarvestProduct = takeOn("meth") }
K.cool.on = { StartCooling = setOn("cool"), PickupCooledProduct = takeOn("cool") }
K.cryst.on = { StartCrystallization = setOn("cryst"), ["Harvest Meth"] = takeOn("cryst") }

-- after a plant/water: send the plot again once its timelines settled (seed placed, water filled)
local function touch(key)
    if not active() or St.isAuthority(level()) then return end
    local e = find(key)
    if not (e and e.kind == "plot") then return end
    local t = St.read(e.actor, "plot")
    local last = known[key]
    if not t or (last and not K.plot.differs(last, t)) then return end
    known[key] = t
    request("plot", key, "plot_touch", { st = t }, { items = {} })
end
local function scheduleTouch(key)
    for _, ms in ipairs({ 400, 1500 }) do
        ExecuteWithDelay(ms, function() ExecuteInGameThread(function() pcall(touch, key) end) end)
    end
end

local busy = {} -- [key#action] = time: nested game functions of ONE interaction make one request
local function onHook(kind, fn, a, ...)
    local key = St.keyOf(a)
    if not key then return end
    local lv = level()
    if St.isAuthority(lv) then
        -- my own action: my game already did it; everyone gets it now, and again once timelines settled
        local e = find(key)
        if e then publish(key, e); recheck[key] = now() + 0.4 end
        return
    end
    local h = K[kind].on and K[kind].on[fn]
    if not h then return end
    local list = h(a, key, ...)
    for _, op in ipairs(list or {}) do
        local name, args = op[1], op[2]
        local bk = key .. "#" .. name
        -- takes and racks/shelves count what changed (never merged); water/plant fired twice in one call are one
        if not op.take and kind == "plot" and busy[bk] and now() - busy[bk] < 0.03 then
            stats.merged = stats.merged + 1
            tr("%s inside the same interaction: merged", fn)
        else
            busy[bk] = now()
            local token = { items = op.items or {}, take = op.take == true, max = op.max }
            if op.take and not op.items then
                token.base, token.t0 = lastHotbar, now()
                grab(token, a)
                if #token.items < (op.max or 1) then
                    for _, ms in ipairs({ 150, 500 }) do
                        ExecuteWithDelay(ms, function()
                            ExecuteInGameThread(function()
                                if #token.items < (op.max or 1) then pcall(grab, token, a) end
                            end)
                        end)
                    end
                end
            end
            request(kind, key, name, args, token)
            if op.touch then scheduleTouch(key) end
        end
    end
end

local hookedPaths = {}
local function hookKind(kind)
    local def = K[kind]
    local cls = StaticFindObject(def.hookClass)
    if not valid(cls) then return false end
    local all = true
    for fn in pairs(def.on or {}) do
        local path = def.hookClass .. ":" .. fn
        if not hookedPaths[path] then
            local ok, err = pcall(RegisterHook, path, function(self, ...)
                if not active() or St.applying or (MP and MP.applying) then return end
                local okH, errH = pcall(onHook, kind, fn, self:get(), ...)
                if not okH then log("hook %s: %s", fn, tostring(errH)) end
            end)
            if ok then hookedPaths[path] = true else all = false; log("hook %s failed: %s", path, tostring(err)) end
        end
    end
    return all
end
St.hookKind = hookKind

local allHooked = false
local function ensureHooks()
    if allHooked then return end
    local done = true
    for _, kn in ipairs(KIND_ORDER) do if not hookKind(kn) then done = false end end
    allHooked = done
end
St.ensureHooks = ensureHooks

----------------------------------------------------------------- module interface (called by main.lua)
local lastLevel = nil
local function reset()
    sent, audience, known, recheck, busy = {}, {}, {}, {}, {}
    lastLevel = nil
    -- drop every reference to actors of the old world (pending requests are rolled back by MP.action)
    index, indexTime, lastHotbar, spawned, assigned = {}, -100, {}, {}, {}
end
pcall(function() require("DLT.ui").onWorldChange(function() reset() end) end)

-- Without MP.action (should not happen: main.lua loads actions.lua first) keep the stream working.
local function shim()
    local versions, seen = {}, {}
    return {
        define = function() end,
        run = function(kind) log("MP.action missing: %s not sent", tostring(kind)) end,
        stamp = function(k) versions[k] = (versions[k] or 0) + 1; return versions[k] end,
        newer = function(k, v, au)
            if v == nil then return true end
            local s = seen[k]
            if s and s.au == au and v <= s.v then return false end
            seen[k] = { v = v, au = au }; return true
        end,
        isPending = function() return false end,
    }
end

function St.init(mp, settings)
    MP, S = mp, settings
    local okW, w = pcall(require, "world")
    if okW and type(w) == "table" then World = w; log("using world.lua for ids and level authority") end
    A = MP.action
    if not A then log("MP.action not loaded: station actions disabled"); A = shim() end
    defineActions()
    MP.on("st", onState)
-- effects: the player who did it tells everyone (no state to compare: a watering is an event)
MP.on("st_fx", function(from, m)
    if from == MP.me or type(m) ~= "table" then return end
    if MP.role == "host" and MP.toAll then pcall(MP.toAll, m, from, false) end -- (relay to the other joiners)
    local e = find(m.key)
    if e and valid(e.actor) and m.fx == "water" then
        -- the pot's own watering, run by the game here like for the waterer (its built-in animation), guarded so
        -- our hooks don't send it back; the water amount is still corrected by the normal state sync after it.
        -- Plus the can's watering sound (the can plays it, not the pot).
        local okW, errW = applyGuarded(function() e.actor:WaterPlot() end)
        if not okW then log("remote watering on %s failed: %s", tostring(m.key), tostring(errW)) end
        pcall(St.waterSound, e.actor)
    end
end)
-- dev: the watering effect on the pot nearest the player (to look at it in a screenshot)
pcall(RegisterConsoleCommandGlobalHandler, "dlt_mp_dev_waterfx", function(_, p)
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not gm then return end
        local me = gm:K2_GetActorLocation()
        if p and tonumber(p[5]) and tonumber(p[6]) then me = { X = tonumber(p[5]), Y = tonumber(p[6]), Z = 0 } end
        local best, bd
        for _, cn in ipairs({ "BP_Object_WeedPlot_C", "BP_Weedbucket_C" }) do
            for _, a in ipairs(FindAllOf(cn) or {}) do
                if valid(a) then
                    local l = a:K2_GetActorLocation()
                    local d = (l.X - me.X) ^ 2 + (l.Y - me.Y) ^ 2
                    if not bd or d < bd then best, bd = a, d end
                end
            end
        end
        if best then
            -- args: [FX asset name or -] [pitch] [roll] [height above the pot]
            local opt = {}
            if p and p[1] and p[1] ~= "-" then opt.tpl = "/Game/Assets/FX/" .. p[1] .. "." .. p[1] end
            if p and p[2] then opt.rot = { Pitch = tonumber(p[2]) or 0, Yaw = 0, Roll = tonumber(p[3]) or 0 } end
            if p and p[4] then opt.dz = tonumber(p[4]) end
            log("dev waterfx on %s (%.0f cm away) %s", best:GetFName():ToString(), math.sqrt(bd), table.concat(p or {}, " "))
            St.waterSoundAt = nil
            if p and p[1] == "game" then
                -- what a partner's watering now does here (see st_fx)
                local okW, errW = applyGuarded(function() best:WaterPlot() end)
                log("dev: game WaterPlot on %s: %s", best:GetFName():ToString(), okW and "ok" or tostring(errW))
                pcall(St.waterSound, best)
            else
                pcall(St.waterFx, best, opt)
            end
        end
    end)
    return true
end)
    MP.on("st_pull", onPull)
    MP.on("st_h", onChecks)
    MP.stations = St
    if Core.readFile(Core.DATA .. "stations_off.txt") then log("disabled by DLT_Data/stations_off.txt"); return end
    local spawnHooked, lastGm = false, nil
    St.registerCommands()
    -- the authority's state stream and checker, a quarter of the stations per 250 ms tick (timed: anything over
    -- 4 ms is logged)
    local slice = 0
    LoopInGameThreadWithDelay(250, MP.guard("stations stream", function()
        if not active() or not St.isAuthority(level()) then return end
        slice = slice % 4 + 1
        local t0 = os.clock()
        flush(false, slice, 4)
        if slice == 1 then sendChecks() end
        local ms = (os.clock() - t0) * 1000
        if ms > 4 then
            St.slow = (St.slow or 0) + 1
            if St.slow <= 20 or St.slow % 100 == 0 then
                local p = prof
                log("station slice took %.1f ms (#%d): compare %.1f, %d sent %.1f, out %.1f, worst %s %.1f ms",
                    ms, St.slow, p.read, p.sends, p.send, p.out, p.worst, p.worstMs)
            end
        end
    end))
    LoopInGameThreadWithDelay(1000, MP.guard("stations", function()
        if not active() then return end
        local gm = Core.gameManager()
        if not gm then return end
        local ga = gm:GetAddress()
        if ga ~= lastGm then lastGm = ga; reset() end -- a new world
        ensureHooks()
        if not spawnHooked then
            spawnHooked = true
            Core.onNew("/Game/BP/PickupItems/PickupItem_Base.PickupItem_Base_C", function(o)
                if active() then pcall(St.trackSpawn, o) end
            end)
        end
        local lv = level()
        if lv ~= lastLevel then reset(); lastLevel = lv; reindex(true) end
        if St.isAuthority(lv) then
            -- the state stream runs in quarter slices on its own 250 ms loop (below)
        else
            -- racks: remember what hangs there (takes/hangs are counted against it)
            for key, e in pairs(reindex()) do
                if valid(e.actor) and e.kind == "rack" and not known[key] and not A.isPending(ekey(key)) then
                    known[key] = St.read(e.actor, "rack")
                end
            end
        end
        local t = now()
        for addr, at in pairs(assigned) do if t - at > 30 then assigned[addr] = nil end end
    end))
    -- growing plants keep growing on every screen (user 2026-12-19 19:43): the synced progress turned into the
    -- plant's size, on every machine (only the planter's game animates it by itself). A quarter of the pots per
    -- 250 ms tick: all of them in one pass cost tens of ms each second (lag spikes on both games, test.8).
    local plantSlice = 0
    LoopInGameThreadWithDelay(250, MP.guard("stations plants", function()
        if not active() or lastGm == nil then return end
        plantSlice = plantSlice % 4 + 1
        local t0 = os.clock()
        local keys = {}
        for key, e in pairs(reindex()) do if e.kind == "plot" then keys[#keys + 1] = key end end
        table.sort(keys)
        local idx = reindex()
        for i, key in ipairs(keys) do
            local e = idx[key]
            if (i - 1) % 4 == plantSlice - 1 and e and valid(e.actor) then
                pcall(function()
                    local a = e.actor
                    local g = math.tointeger(num(a.GrowthStage)) or 0
                    if g == 1 or g == 2 then plantRule(a, g, tonumber(num(a.GrowthProgress)) or 0)
                    else pollenRule(a, g) end -- empty pot: no leftover particles
                end)
            end
        end
        local ms = (os.clock() - t0) * 1000
        if ms > 4 then
            St.slowPlants = (St.slowPlants or 0) + 1
            if St.slowPlants <= 20 or St.slowPlants % 100 == 0 then log("plant slice took %.1f ms (#%d)", ms, St.slowPlants) end
        end
    end))
    LoopInGameThreadWithDelay(100, MP.guard("stations recheck", function()
        if not active() or lastGm == nil then return end
        St.snapshotHotbar()
        local t = now()
        for key, at in pairs(recheck) do
            if t >= at then
                recheck[key] = nil
                local e = find(key)
                local last = sent[key]
                if e and St.isAuthority(level()) then
                    local cur = St.read(e.actor, e.kind)
                    if cur and (not last or differs(e.kind, last.t, cur)) then publish(key, e) end
                end
            end
        end
    end))
    log("stations sync ready (action pipeline)")
end

function St.onSessionStart() reset() end
function St.onSessionEnd() reset(); tokens = {} end
function St.onLevelLoaded() reset() end
function St.onJoinerReady() audience = {} end

-- Dev: "dlt_mp_st" logs counters; "dlt_mp_st dump" every station state; "dlt_mp_st trace" toggles request logging.
function St.registerCommands()
    RegisterConsoleCommandGlobalHandler("dlt_mp_st", function(_, p)
        ExecuteInGameThread(function()
            if p[1] == "trace" then St.trace = not St.trace; log("trace %s", tostring(St.trace)) end
            log("stations: level=%s authority=%s owner=%s sent=%d applied=%d requests=%d answered=%d denied=%d revoked=%d skipped=%d merged=%d",
                level(), tostring(St.isAuthority(level())), tostring(St.ownerOf(level())), stats.sent, stats.applied,
                stats.requests, stats.answered, stats.denied, stats.revoked, stats.skipped, stats.merged)
            if p[1] == "sync" then
                local n = 0
                for key, d in pairs(St.check.diffs) do n = n + 1; log("  out of sync %s: %s", key, d) end
                log("station checker: sent=%d compared=%d out-of-sync stations=%d", St.check.sent, St.check.compared, n)
            end
            if p[1] == "dump" then
                local json = Core.json
                for key, e in pairs(reindex(true)) do log("  %s %s %s", e.kind, key, json.encode(St.read(e.actor, e.kind) or {})) end
            end
        end)
        return true
    end)
end

return St
