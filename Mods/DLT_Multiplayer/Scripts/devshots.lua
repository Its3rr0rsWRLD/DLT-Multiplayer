-- Test pairs only (MP.dev): setting up a test save for store-page screenshots.
--   dlt_dev_estates              list every property: size, price, level map, owned
--   dlt_dev_buyestate <name>     buy one through the game's own map widget (UI_Map_RealEstate.PurchaseEstate)
--   dlt_dev_goto <name>          save, then open that property's map (what the game does when you travel there)
-- <name> is the part after ShopItem_RealEstate_ (e.g. Area_8_Cocaine_3).
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.devshots")

local D = {}
local NAMES = {
    "Area_1_Weed_1", "Area_1_Weed_2", "Area_1_Storage1", "Area_1_Storage2", "Area_2_Mushroom_1", "Area_2_Weed_3",
    "Area_3_Meth_1", "Area_3_Mushroom_2", "Area_4_Meth_2", "Area_4_Mushroom_3", "Area_5_LSD_1", "Level_Area_5_Meth_3",
    "Area_6_Cocaine_1", "Area_6_LSD_2", "Area_7_Cocaine_2", "Area_7_LSD_3", "Area_8_Cocaine_3",
    "Area5/Area5_SmallWarehouse", "Area6/Area6_Largewarehouse", "Area6/Area6_MediumWarehouse", "Area8/Area8_MediumWarehouse",
}

local function classOf(name)
    local dir, short = name:match("^(.-)/(.+)$")
    local base = "ShopItem_RealEstate_" .. (short or name)
    local path = "/Game/BP/ShopItems/RealEstate/" .. (dir and (dir .. "/") or "") .. base
    local full = path .. "." .. base .. "_C"
    local cls = StaticFindObject(full)
    if not (cls and cls:IsValid()) then pcall(LoadAsset, path); cls = StaticFindObject(full) end
    return (cls and cls:IsValid()) and cls or nil, base
end

local function info(cls)
    local cdo = cls:GetCDO()
    local t = { price = 0, sqm = 0, level = "", name = "" }
    pcall(function() t.price = cdo.Price end)
    pcall(function() t.sqm = cdo.SqrMeters end)
    pcall(function() t.level = cdo.Level:ToString() end)
    pcall(function() t.name = cdo.Name:ToString() end)
    return t
end

local function owned(gm, cls)
    local yes = false
    pcall(function()
        Core.forEach(gm.PurchasedRealEstate, function(_, e)
            local c = e:get()
            if c and c:IsValid() and c:GetFullName() == cls:GetFullName() then yes = true end
        end)
    end)
    return yes
end

function D.init(MP)
    if not MP.dev then return D end
    RegisterConsoleCommandGlobalHandler("dlt_dev_estates", function()
        ExecuteInGameThread(function()
            local gm = Core.gameManager()
            for _, n in ipairs(NAMES) do
                local cls = classOf(n)
                if cls then
                    local t = info(cls)
                    log("estate %-28s %-22s %6d m2  $%-9d level=%s owned=%s", n, t.name, t.sqm, t.price, t.level, tostring(gm and owned(gm, cls)))
                else
                    log("estate %s: class not found", n)
                end
            end
        end)
        return true
    end)
    RegisterConsoleCommandGlobalHandler("dlt_dev_buyestate", function(_, p)
        ExecuteInGameThread(function()
            local gm, pc = Core.gameManager(), Core.playerController()
            local cls = classOf(p[1] or "")
            if not (gm and pc and cls) then log("buyestate: no game / class %s", tostring(p[1])); return end
            local wcls = StaticFindObject("/Game/UI/RealEstate/UI_Map_RealEstate.UI_Map_RealEstate_C")
            if not (wcls and wcls:IsValid()) then pcall(LoadAsset, "/Game/UI/RealEstate/UI_Map_RealEstate"); wcls = StaticFindObject("/Game/UI/RealEstate/UI_Map_RealEstate.UI_Map_RealEstate_C") end
            local w
            local ok, err = pcall(function()
                w = Core.wbl():Create(pc, wcls, pc)
                w.Manager = gm
                w.SelectedEstate = cls
                w:PurchaseEstate()
            end)
            log("buyestate %s: %s %s; owned now=%s", p[1], ok and "called" or "failed", tostring(err or ""), tostring(owned(gm, cls)))
            pcall(function() w:RemoveFromParent() end)
        end)
        return true
    end)
    RegisterConsoleCommandGlobalHandler("dlt_dev_goto", function(_, p)
        ExecuteInGameThread(function()
            local gm, pc = Core.gameManager(), Core.playerController()
            local cls = classOf(p[1] or "")
            if not (gm and pc and cls) then log("goto: no game / class %s", tostring(p[1])); return end
            local level = info(cls).level
            if level == "" or level == "None" then log("goto %s: no level map", p[1]); return end
            pcall(function() gm:SaveGame() end)
            ExecuteWithDelay(2500, function() ExecuteInGameThread(function()
                log("goto %s: opening %s", p[1], level)
                pcall(function() Core.gameplayStatics():OpenLevel(Core.playerController(), FName(level), true, "") end)
            end) end)
        end)
        return true
    end)
    -- dlt_dev_tp <forward cm> [right cm] [turn degrees]: step relative to where I face
    RegisterConsoleCommandGlobalHandler("dlt_dev_tp", function(_, p)
        ExecuteInGameThread(function()
            local gm, pc = Core.gameManager(), Core.playerController()
            if not (gm and pc) then return end
            local yaw = 0
            pcall(function() yaw = pc:GetControlRotation().Yaw end)
            local r, f, s = math.rad(yaw), tonumber(p[1]) or 0, tonumber(p[2]) or 0
            local l = gm:K2_GetActorLocation()
            local x = l.X + math.cos(r) * f - math.sin(r) * s
            local y = l.Y + math.sin(r) * f + math.cos(r) * s
            pcall(function() gm:K2_SetActorLocation({ X = x, Y = y, Z = l.Z + 5 }, false, {}, true) end)
            if p[3] then pcall(function() pc:SetControlRotation({ Pitch = 0, Yaw = yaw + tonumber(p[3]), Roll = 0 }) end) end
            log("tp to %.0f %.0f (yaw %.0f)", x, y, yaw + (tonumber(p[3]) or 0))
        end)
        return true
    end)
    -- dlt_dev_time <hour>: set the clock to that hour today
    RegisterConsoleCommandGlobalHandler("dlt_dev_time", function(_, p)
        ExecuteInGameThread(function()
            local gm, TS = Core.gameManager(), package.loaded["timesync"]
            if not (gm and TS and TS.ticksOf) then log("time: not available"); return end
            local DAY, HOUR = 864000000000, 36000000000
            local t = TS.ticksOf(gm.TimeOfDay)
            if not t then log("time: can't read the clock"); return end
            local want = (t // DAY) * DAY + math.floor((tonumber(p[1]) or 12) * HOUR)
            log("time -> %s: %s", tostring(p[1]), tostring(TS.setDateTime(gm, "TimeOfDay", want)))
        end)
        return true
    end)
    -- dlt_dev_grid <class path or short name> <cols> <rows> <dx cm> <dy cm> [forward cm]: a grid of objects in front of
    -- me, rows going away from me, columns to the right, all facing my way
    local SHORT = {
        planter = "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_2x6.BP_WeedPlanter_2x6_C",
        planter24 = "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_2x4.BP_WeedPlanter_2x4_C",
        bucket = "/Game/BP/Drugs/Weed/PlanterBoxes/BP_Weedbucket.BP_Weedbucket_C",
        rack = "/Game/BP/Drugs/Weed/Drying/BP_DryingRack_Lvl2.BP_DryingRack_Lvl2_C",
        chop = "/Game/BP/Drugs/Weed/BP_ChoppingTable_Weed_Tier2.BP_ChoppingTable_Weed_Tier2_C",
        breed = "/Game/BP/Drugs/Weed/Breeding/BP_WeedBreedingTable.BP_WeedBreedingTable_C",
        deal = "/Game/BP/Drugs/BP_DealingTable.BP_DealingTable_C",
    }
    RegisterConsoleCommandGlobalHandler("dlt_dev_grid", function(_, p)
        ExecuteInGameThread(function()
            local gm, pc = Core.gameManager(), Core.playerController()
            if not (gm and pc) then return end
            local path = SHORT[p[1] or ""] or p[1]
            local cls = path and Core.load(path)
            if not (cls and cls:IsValid()) then log("grid: no class %s", tostring(p[1])); return end
            local cols, rows = tonumber(p[2]) or 1, tonumber(p[3]) or 1
            local dx, dy, fwd = tonumber(p[4]) or 200, tonumber(p[5]) or 200, tonumber(p[6]) or 250
            local l, half = gm:K2_GetActorLocation(), 90
            pcall(function() half = gm.CapsuleComponent:GetScaledCapsuleHalfHeight() end)
            local yaw = 0
            pcall(function() yaw = pc:GetControlRotation().Yaw end)
            local r = math.rad(yaw)
            local fx, fy, rx, ry = math.cos(r), math.sin(r), -math.sin(r), math.cos(r)
            local q = { X = 0, Y = 0, Z = math.sin(r / 2), W = math.cos(r / 2) }
            local gps, n = Core.gameplayStatics(), 0
            for row = 0, rows - 1 do
                for col = 0, cols - 1 do
                    local off = (col - (cols - 1) / 2) * dx
                    local x = l.X + fx * (fwd + row * dy) + rx * off
                    local y = l.Y + fy * (fwd + row * dy) + ry * off
                    local xf = { Rotation = q, Translation = { X = x, Y = y, Z = l.Z - half }, Scale3D = { X = 1, Y = 1, Z = 1 } }
                    local ok = pcall(function()
                        local a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0)
                        gps:FinishSpawningActor(a, xf, 0)
                    end)
                    if ok then n = n + 1 end
                end
            end
            log("grid %s: %d spawned", tostring(p[1]), n)
        end)
        return true
    end)
    -- dlt_dev_grow [stage]: plant every empty weed plot with a seed pack and grow it to the end
    RegisterConsoleCommandGlobalHandler("dlt_dev_grow", function(_, p)
        ExecuteInGameThread(function()
            local stage = tonumber(p[1]) or 2
            local seed
            for _, s in ipairs(FindAllOf("BP_Item_CustomSeeds_C") or {}) do if s:IsValid() then seed = s; break end end
            if not seed then -- none here: a fresh pack next to me
                local gm = Core.gameManager()
                local cls = Core.load("/Game/BP/Drugs/Weed/BP_Item_CustomSeeds.BP_Item_CustomSeeds_C")
                local l = gm:K2_GetActorLocation()
                local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z + 50 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
                local gps = Core.gameplayStatics()
                pcall(function() seed = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 2); gps:FinishSpawningActor(seed, xf, 2) end)
                if not (seed and seed:IsValid()) then seed = nil end
            end
            local planted, grown = 0, 0
            for _, plot in ipairs(FindAllOf("BP_Object_WeedPlot_C") or {}) do
                if plot:IsValid() then
                    local g = 0
                    pcall(function() g = plot.GrowthStage end)
                    if g == 0 and seed then
                        pcall(function() local seedCount = seed.Amount; if seedCount and seedCount < 3 then seed.Amount = 30 end end)
                        local ok = pcall(function() plot:PlantSeed(seed, {}) end)
                        if ok then planted = planted + 1 end
                    end
                    pcall(function()
                        plot.WaterAmount = 100
                        plot.GrowthProgress = 1.0
                        plot.VisualGrowth = 1.0
                        plot.GrowthStage = stage
                    end)
                    pcall(function() plot:SetGrowthScale(1.0) end)
                    pcall(function() plot:GrowthVisualEvent() end)
                    pcall(function() plot:UpdateDirtcolor() end)
                    pcall(function() plot:SetLeafMat() end)
                    grown = grown + 1
                end
            end
            log("grow: %d planted, %d set to stage %d (seed pack %s)", planted, grown, stage, seed and "found" or "MISSING")
            -- the pack I spawned for it goes away again (a hotbar pack stays)
            if seed and not seed:GetFullName():find("Hotbar") then
                local inHand = false
                pcall(function() local h = Core.gameManager().HoldingItem; inHand = h and h:IsValid() and h:GetAddress() == seed:GetAddress() end)
                if not inHand then pcall(function() seed:K2_DestroyActor() end) end
            end
        end)
        return true
    end)
    -- dlt_dev_give <can|seeds|class path> [hotbar slot 0-8]: an item into that hotbar slot, held in hand
    local ITEMS = {
        can = "/Game/BP/PickupItems/PickupItem_WateringCan.PickupItem_WateringCan_C",
        seeds = "/Game/BP/Drugs/Weed/BP_Item_CustomSeeds.BP_Item_CustomSeeds_C",
    }
    RegisterConsoleCommandGlobalHandler("dlt_dev_give", function(_, p)
        ExecuteInGameThread(function()
            local gm = Core.gameManager()
            local path = ITEMS[p[1] or ""] or p[1] or ""
            local cls = Core.load(path)
            if not (cls and cls:IsValid()) then
                pcall(LoadAsset, (path:gsub("%.[^/]*$", "")))
                cls = StaticFindObject(path)
            end
            if not (gm and cls and cls:IsValid()) then log("give: no class %s", tostring(p[1])); return end
            local slot = tonumber(p[2]) or 0
            local l = gm:K2_GetActorLocation()
            local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z + 40 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
            local gps, a = Core.gameplayStatics(), nil
            pcall(function() a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 2); gps:FinishSpawningActor(a, xf, 2) end)
            if not (a and a:IsValid()) then log("give: spawn failed"); return end
            local ok, err = pcall(function() gm["Pick Up Item in Hotbar Slot"](gm, a, slot, {}) end)
            pcall(function() gm:SaveHotbar() end)
            for i = 0, 8 do pcall(function() gm:SetupHotbarVisual(i) end) end
            ExecuteWithDelay(300, function() ExecuteInGameThread(function() pcall(function() gm:SwitchHotbarSlot(slot) end) end) end)
            log("give %s -> slot %d: %s %s", tostring(p[1]), slot, ok and "ok" or "failed", tostring(err or ""))
        end)
        return true
    end)
    -- dlt_dev_stage <side -1|1> [distance cm]: stand beside the grown plant both players agree on (the planted plot
    -- with the lowest X, then Y), on my side of it, facing it
    RegisterConsoleCommandGlobalHandler("dlt_dev_stage", function(_, p)
        ExecuteInGameThread(function()
            local gm, pc = Core.gameManager(), Core.playerController()
            if not (gm and pc) then return end
            local best, bl
            for _, plot in ipairs(FindAllOf("BP_Object_WeedPlot_C") or {}) do
                if plot:IsValid() then
                    local g = 0
                    pcall(function() g = plot.GrowthStage end)
                    if g > 0 then
                        local l = plot:K2_GetActorLocation()
                        if not bl or l.X < bl.X - 1 or (math.abs(l.X - bl.X) <= 1 and l.Y < bl.Y) then best, bl = plot, { X = l.X, Y = l.Y, Z = l.Z } end
                    end
                end
            end
            if not best then log("stage: no planted plot here"); return end
            local side, dist = tonumber(p[1]) or 1, tonumber(p[2]) or 130
            -- both stand on the same line in front of the plant (-X side), one either side of it
            local x, y = bl.X - dist, bl.Y + side * 70
            local half = 90
            pcall(function() half = gm.CapsuleComponent:GetScaledCapsuleHalfHeight() end)
            pcall(function() gm:K2_SetActorLocation({ X = x, Y = y, Z = bl.Z + half + 5 }, false, {}, true) end)
            local yaw = math.deg(math.atan(bl.Y - y, bl.X - x))
            pcall(function() pc:SetControlRotation({ Pitch = -20, Yaw = yaw, Roll = 0 }) end)
            log("stage side %d at %.0f %.0f facing plot at %.0f %.0f", side, x, y, bl.X, bl.Y)
        end)
        return true
    end)
    -- dlt_dev_slot <0-8>: hold what's in that hotbar slot
    RegisterConsoleCommandGlobalHandler("dlt_dev_slot", function(_, p)
        ExecuteInGameThread(function()
            local gm = Core.gameManager()
            local ok = gm and pcall(function() gm:SwitchHotbarSlot(tonumber(p[1]) or 0) end)
            log("slot %s: %s", tostring(p[1]), tostring(ok))
        end)
        return true
    end)
    RegisterConsoleCommandGlobalHandler("dlt_dev_save", function()
        ExecuteInGameThread(function()
            local gm = Core.gameManager()
            log("save: %s", tostring(gm and pcall(function() gm:SaveGame() end)))
        end)
        return true
    end)
    -- dlt_dev_scenedump <file> [radius=4000]: every visible mesh component within radius of me (mesh asset, world
    -- transform, materials, owner class; instanced meshes per instance) + lights + me, as JSON lines, for Blender.
    RegisterConsoleCommandGlobalHandler("dlt_dev_scenedump", function(_, p)
        ExecuteInGameThread(function()
            local gm = Core.gameManager()
            if not gm then return end
            local file, rad = p[1] or "C:/DLT-mod/trailer/scene_dump.jsonl", tonumber(p[2]) or 4000
            local me = gm:K2_GetActorLocation()
            local f = io.open(file, "w")
            if not f then log("scenedump: cannot open %s", file); return end
            local function q(s) return '"' .. tostring(s):gsub('\\', '/'):gsub('"', "'") .. '"' end
            local function path(o)
                local ok, n = pcall(function() return o:GetFullName() end)
                if not ok or not n then return "" end
                return (n:match("%s(%S+)$") or n)
            end
            local function xf(loc, rot, sc)
                return string.format('"loc":[%.3f,%.3f,%.3f],"rot":[%.4f,%.4f,%.4f],"scale":[%.4f,%.4f,%.4f]',
                    loc.X, loc.Y, loc.Z, rot.Pitch, rot.Yaw, rot.Roll, sc.X, sc.Y, sc.Z)
            end
            local n, ni = 0, 0
            for _, cls in ipairs({ "StaticMeshComponent" }) do
                for _, c in ipairs(FindAllOf(cls) or {}) do
                    pcall(function()
                        if not c:IsValid() then return end
                        local l = c:K2_GetComponentLocation()
                        if (l.X - me.X) ^ 2 + (l.Y - me.Y) ^ 2 > rad * rad then return end
                        local vis = c:IsVisible()
                        local owner = c:GetOwner()
                        local hidden = owner and owner:IsValid() and owner.bHidden
                        if not vis or hidden then return end
                        local mesh = cls == "StaticMeshComponent" and c.StaticMesh or c.SkeletalMesh
                        if not mesh or not mesh:IsValid() then return end
                        local mats = {}
                        local nm = 0
                        pcall(function() nm = c:GetNumMaterials() end)
                        for i = 0, nm - 1 do
                            local m = c:GetMaterial(i)
                            mats[#mats + 1] = q(m and m:IsValid() and path(m) or "")
                        end
                        local oc = owner and owner:IsValid() and owner:GetClass():GetFName():ToString() or ""
                        local cname = c:GetFName():ToString()
                        local inst = 0
                        pcall(function() inst = c:GetInstanceCount() end)
                        local head = string.format('{"kind":%s,"mesh":%s,"owner":%s,"comp":%s,"mats":[%s],', q(cls), q(path(mesh)), q(oc), q(cname), table.concat(mats, ","))
                        if inst > 0 then
                            for i = 0, inst - 1 do
                                local t = {}
                                local ok = pcall(function() c:GetInstanceTransform(i, t, true) end)
                                local tr = t.Translation and t or (t[1] or t)
                                if ok and tr.Translation then
                                    -- quaternion -> rotator is done in Blender from the quat
                                    f:write(head, string.format('"inst":%d,"quat":[%.5f,%.5f,%.5f,%.5f],"loc":[%.3f,%.3f,%.3f],"scale":[%.4f,%.4f,%.4f]}\n', i,
                                        tr.Rotation.X, tr.Rotation.Y, tr.Rotation.Z, tr.Rotation.W, tr.Translation.X, tr.Translation.Y, tr.Translation.Z,
                                        tr.Scale3D.X, tr.Scale3D.Y, tr.Scale3D.Z))
                                    ni = ni + 1
                                end
                            end
                        else
                            f:write(head, xf(l, c:K2_GetComponentRotation(), c:K2_GetComponentScale()), "}\n")
                            n = n + 1
                        end
                    end)
                end
            end
            for _, cls in ipairs({}) do
                for _, c in ipairs(FindAllOf(cls) or {}) do
                    pcall(function()
                        if not c:IsValid() or not c:IsVisible() then return end
                        local l = c:K2_GetComponentLocation()
                        if cls ~= "DirectionalLightComponent" and cls ~= "SkyLightComponent" and (l.X - me.X) ^ 2 + (l.Y - me.Y) ^ 2 > rad * rad then return end
                        local col = c.LightColor
                        local extra = ""
                        pcall(function() extra = string.format(',"radius":%.1f', c.AttenuationRadius) end)
                        pcall(function() extra = extra .. string.format(',"outer":%.2f,"inner":%.2f', c.OuterConeAngle, c.InnerConeAngle) end)
                        pcall(function() extra = extra .. string.format(',"w":%.1f,"h":%.1f', c.SourceWidth, c.SourceHeight) end)
                        f:write(string.format('{"kind":%s,"owner":%s,"intensity":%.3f,"color":[%d,%d,%d]%s,', q(cls),
                            q(c:GetOwner():GetClass():GetFName():ToString()), c.Intensity, col.R, col.G, col.B, extra),
                            xf(l, c:K2_GetComponentRotation(), c:K2_GetComponentScale()), "}\n")
                    end)
                end
            end
            local pc = Core.playerController()
            local r = pc and pc:GetControlRotation() or { Pitch = 0, Yaw = 0, Roll = 0 }
            f:write('{"kind":"Player",', xf(me, r, { X = 1, Y = 1, Z = 1 }), "}\n")
            f:close()
            log("scenedump: %d meshes, %d instances -> %s", n, ni, file)
        end)
        return true
    end)
    log("dev screenshot commands on")
    return D
end

return D
