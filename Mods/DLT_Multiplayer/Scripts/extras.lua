-- extras.lua - multiplayer sync for the game features world.lua / stations.lua don't cover:
--   chop    chopping / bagging tables (BP_ChoppingTable_*): TableInventory amounts + the baggie box, put / bag actions
--   breed   weed breeding table (BP_WeedBreedingTable): seeds, parents, outcome, state, due date; add-seed / start / collect
--   strains GameManager.WeedStrains (host-owned catalogue; new strains from either player exist on both sides)
--   temp    meth temperature adjuster / thermometer (child actors of the meth cooling stations)
--   deal    dealing table (BP_DealingTable): refreshed from its shelf sections (shelf contents are synced elsewhere)
--   sbox    smuggling boxes (Item_SmugglingBox): contents/category carried to the mirrored copy
--   veh     smuggling vehicles (BP_Vehicle_*): state, order, route, return time, colour, pallet boxes; load / unload /
--           send / paint / buy actions (authority = host: payouts and SmuggleOrders are host-only)
-- (meth cooling trays and hardening/crystallization trays are child actors of their tables and are already synced by
--  stations.lua K.cool / K.cryst; mushrooms ship without a buyable station in this build: only detected and logged.)
--
-- Every interaction is an MP.action kind (actions.lua): the game's own function already ran on the player who clicked
-- (UE4SS hooks run after Blueprint functions), so predict() only records what happened; the level authority
-- validates in its single ordered queue (first wins), applies with the game's own functions, and the delta is the
-- entity's FULL new state (idempotent). A denied/timed-out requester rolls back exactly what its click did
-- (items given back or removed, amounts restored) and then takes the authority's state.
-- Between actions the authority streams changed states (~1 s, full every 10 s) with the same entity versions
-- (A.stamp / A.newer), and receivers skip any entity they have a request pending on (A.isPending).
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.x")

local X = { applying = false, stats = {} }
local MP, S, World, A
local stats = X.stats

local function now() return os.clock() end
local function valid(o) return o ~= nil and type(o) == "userdata" and o.IsValid ~= nil and o:IsValid() end
local function str(v)
    if v == nil then return "" end
    if type(v) == "string" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    return ok and s or tostring(v)
end
local function num(v) if type(v) == "number" then return v end; return tonumber(v) or 0 end
local function int(v) local n = num(v); return math.tointeger(n) or math.floor(n + 0.5) end
local function r3(v) return math.floor(num(v) * 1000 + 0.5) / 1000 end
local function addr(o) local ok, v = pcall(function() return o:GetAddress() end); return ok and v or nil end
local function fname(o) local s; pcall(function() s = o:GetFName():ToString() end); return s end
local function count(k, n) stats[k] = (stats[k] or 0) + (n or 1) end
local function pathOf(obj)
    if not valid(obj) then return nil end
    local full = obj:GetFullName()
    return full:match("^%S+%s+(.+)$") or full
end
-- cached per world by Core.find (no local cache: a handle kept across worlds crashes on IsValid)
local function resolve(path)
    if not path or path == "" then return nil end
    return Core.load(path, (path:gsub("%.[^%./]+$", "")))
end
local function clsName(a) local s; pcall(function() s = a:GetClass():GetFName():ToString() end); return s end
local function isDefault(a) local n = fname(a); return n == nil or n:find("^Default__") ~= nil end
local function St() return package.loaded["stations"] or (MP and MP.stations) end
local function TS() return MP and MP.timesync end
local function kml() return Core.kml() end
local function dist2(a, b)
    local ok, d = pcall(function()
        local l, m = a:K2_GetActorLocation(), b:K2_GetActorLocation()
        return (l.X - m.X) ^ 2 + (l.Y - m.Y) ^ 2 + (l.Z - m.Z) ^ 2
    end)
    return ok and d or math.huge
end

-- the game's FWeedStrainStruct codec lives in stations.lua (shared, one implementation)
local function readStrain(s) local st = St(); return st and st.readStrain and st.readStrain(s) or nil end
local function makeStrain(t) local st = St(); return st and st.makeStrain and st.makeStrain(t) or nil end
local function strainId(t) if not t then return "" end; return (t.n or "") .. "|" .. (t.g or "") .. "|" .. tostring(t.q or 0) end

----------------------------------------------------------------- session / level / authority
local function active()
    return MP ~= nil and MP.role ~= nil and MP.net ~= nil and not MP.loading and (MP.role == "host" or MP.inWorld == true)
end
local function level()
    if World and World.level then local ok, l = pcall(World.level); if ok and l and l ~= "" then return l end end
    local st = St()
    if st and st.level then local ok, l = pcall(st.level); if ok and l and l ~= "" then return l end end
    return (MP and MP.myArea and MP.myArea()) or ""
end
local function ownerOf(lv)
    if World and World.levelOwner then
        local ok, r = pcall(World.levelOwner, lv)
        if ok and r then return r end
    end
    return MP.hostId or MP.me
end
local function isAuth(lv) return ownerOf(lv) == MP.me end
local function hostId() return MP.hostId or MP.me end

-- placed objects: world.lua netId (+ "/<child component>" for child actors), else the FName (same on both sides after
-- the joiner loads the host's save)
local function keyOf(a)
    local st = St()
    if st and st.keyOf then
        local ok, k = pcall(st.keyOf, a)
        if ok and k then return k end
    end
    local parent
    pcall(function() parent = a:GetParentActor() end)
    if valid(parent) then
        local pc = "?"
        pcall(function() pc = a:GetParentComponent():GetFName():ToString() end)
        local pk = (World and World.idOf and World.idOf(parent)) or fname(parent)
        return pk and (tostring(pk) .. "/" .. pc) or nil
    end
    local id = World and World.idOf and World.idOf(a)
    return id and tostring(id) or fname(a)
end
-- world.lua id of a pickup (smuggling boxes, baggies), nil if world.lua doesn't track it
local function itemId(a)
    if World and World.idOf then local ok, id = pcall(World.idOf, a); if ok and id then return tostring(id) end end
    local W = World and World._W
    if W and W.byAddr then local id = W.byAddr[addr(a)]; if id then return tostring(id) end end
    return nil
end
local function itemById(id)
    if not id then return nil end
    if World and World.actorOf then local ok, a = pcall(World.actorOf, id); if ok and valid(a) then return a end end
    local W = World and World._W
    local e = W and W.reg and W.reg[id]
    if e and valid(e.a) then return e.a end
    return nil
end
local function ent(kind, lv, key) return "x:" .. kind .. ":" .. tostring(lv) .. ":" .. tostring(key) end

----------------------------------------------------------------- generic kinds, index, stream
-- K[kind] = { classes = {...}, hookClass, read(a) -> t, apply(a, t), differs(a, b), level = true|false }
local K = {}
X.kinds = K
local index, indexAt = {}, -100   -- [kind] = { [key] = actor }
local function reindex(force)
    if not force and now() - indexAt < 2 then return index end
    indexAt = now()
    local out = {}
    for kn, def in pairs(K) do
        local m = {}
        for _, cn in ipairs(def.classes) do
            for _, a in ipairs(FindAllOf(cn) or {}) do
                if valid(a) and not isDefault(a) then
                    local k = def.key and def.key(a) or keyOf(a)
                    if k then m[k] = a end
                end
            end
        end
        out[kn] = m
    end
    index = out
    return index
end
local function find(kind, key)
    local a = (reindex()[kind] or {})[key]
    if valid(a) then return a end
    a = (reindex(true)[kind] or {})[key]
    return valid(a) and a or nil
end
X.find = find

local function readK(kind, a)
    local ok, t = pcall(K[kind].read, a)
    if ok then return t end
    count("readErr"); log("read %s failed: %s", kind, tostring(t))
    return nil
end
local function applyK(kind, a, t)
    X.applying = true
    local ok, err = pcall(K[kind].apply, a, t)
    X.applying = false
    if not ok then count("applyErr"); log("apply %s failed: %s", kind, tostring(err)) end
    return ok
end
X.readK, X.applyK = readK, applyK

local lastAuth = {}     -- [entity] = last state the authority told us (rollback target)
local sent = {}         -- authority: [entity] = { s, at }
local function authorityOfKind(kind, lv)
    if K[kind].hostOwned then return hostId() end
    return ownerOf(lv)
end
-- authority: stream one entity now (after its own change)
local function streamOne(kind, key, a)
    local lv = level()
    if authorityOfKind(kind, lv) ~= MP.me then return end
    a = a or find(kind, key)
    if not a then return end
    local t = readK(kind, a)
    if not t then return end
    local e = ent(kind, lv, key)
    local v = A.stamp(e)
    sent[e] = { s = t, at = now() }
    MP.toAll({ t = "xs", lv = lv, au = MP.me, u = { { k = kind, key = key, v = v, s = t } } })
    count("streamed")
end
X.streamOne = streamOne
local function same(kind, a, b)
    if K[kind].differs then return not K[kind].differs(a, b) end
    return Core.json.encode(a) == Core.json.encode(b)
end
local function streamAll(full)
    local lv = level()
    local u = {}
    for kind, m in pairs(reindex()) do
        if authorityOfKind(kind, lv) == MP.me then
            for key, a in pairs(m) do
                local e = ent(kind, lv, key)
                local t = readK(kind, a)
                local last = sent[e]
                if t and (full or not last or not same(kind, last.s, t) or now() - last.at > 15) then
                    local v = A.stamp(e)
                    sent[e] = { s = t, at = now() }
                    u[#u + 1] = { k = kind, key = key, v = v, s = t }
                    if #u >= 16 then MP.toAll({ t = "xs", lv = lv, au = MP.me, u = u }); count("streamed", #u); u = {} end
                end
            end
        end
    end
    if #u > 0 then MP.toAll({ t = "xs", lv = lv, au = MP.me, u = u }); count("streamed", #u) end
end

-- receiver: apply an authority state (stream or action delta)
local function takeState(kind, lv, key, s, v, au, force)
    if lv ~= level() or not K[kind] then return end
    local e = ent(kind, lv, key)
    if not force then
        if A.isPending(e) then count("skipPending"); return end
        if v and not A.newer(e, v, au) then count("stale"); return end
    end
    lastAuth[e] = s
    local a = find(kind, key)
    if not a then
        if K[kind].missing then pcall(K[kind].missing, key, s) end
        return
    end
    local cur = readK(kind, a)
    if cur and same(kind, cur, s) then return end
    applyK(kind, a, s)
    count("applied")
    -- the "before the click" snapshots must not mistake this for a player's change
    if X.onApplied then pcall(X.onApplied, kind, key, a) end
end
X.takeState = takeState

local function onStream(from, m)
    if type(m.u) ~= "table" or m.au == MP.me then return end
    for _, x in ipairs(m.u) do
        if type(x) == "table" and K[x.k] and authorityOfKind(x.k, m.lv) ~= MP.me then
            takeState(x.k, m.lv, x.key, x.s, x.v, m.au or from)
        end
    end
end

-- the common delta of every action here: { k = kind, lv, key, s = full state }
local function deltaOf(kind, args)
    local a = find(kind, args.key)
    return { k = kind, lv = args.lv, key = args.key, s = a and readK(kind, a) or nil }
end
local function takeDelta(d, ctx)
    if type(d) ~= "table" or not d.s then return end
    takeState(d.k, d.lv, d.key, d.s, nil, ctx and ctx.authority, true)
end
-- after a denied action: go back to what the authority said last (its winning delta follows, held by actions.lua)
local function backToAuthority(kind, lv, key)
    local s = lastAuth[ent(kind, lv, key)]
    if s then takeState(kind, lv, key, s, nil, nil, true) end
end

----------------------------------------------------------------- items: describe / spawn (templates)
local function describeItem(it)
    if not valid(it) then return nil end
    local d = {}
    pcall(function() d.c = pathOf(it:GetClass()) end)
    if not d.c then return nil end
    pcall(function() d.n = int(it.Amount) end)
    pcall(function() local s = it.Strain; if s ~= nil then local t = readStrain(s); if t and t.n and t.n ~= "" then d.st = t end end end)
    pcall(function() local o = it.Object; if valid(o) then d.obj = pathOf(o) end end)
    return d
end
X.describeItem = describeItem

local function worldApplying(on)
    local W = World and World._W
    if W then W.applying = on end
end
local function mkXf(loc)
    return { Translation = { X = loc.X, Y = loc.Y, Z = loc.Z }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
end
-- spawn an item of a template at loc; hidden = a private helper that world.lua must not share
local function spawnItem(d, loc, hidden, amount)
    local cls = resolve(d and d.c)
    local gm, gps = Core.gameManager(), Core.gameplayStatics()
    if not (cls and gm and gps) then return nil end
    local xf = mkXf(loc)
    local it
    if hidden then worldApplying(true) end
    local ok, err = pcall(function()
        it = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 2)
        if not valid(it) then it = nil; return end
        if d.obj then local oc = resolve(d.obj); if oc then pcall(function() it.Object = oc end) end end
        pcall(function() it.Amount = amount or d.n or 1 end)
        gps:FinishSpawningActor(it, xf, 2)
        if d.st then pcall(function() it.Strain = makeStrain(d.st) end) end
        pcall(function() it.Amount = amount or d.n or 1 end)
        pcall(function() it:UpdateAmount() end)
        if hidden then
            pcall(function() it["IspickedUp?"] = true end)
            pcall(function() it:SetActorHiddenInGame(true) end)
            pcall(function() it:SetActorEnableCollision(false) end)
        end
    end)
    if hidden then worldApplying(false) end
    if not ok then log("spawn %s failed: %s", tostring(d and d.c), tostring(err)) end
    return it
end
local function playerDropLoc()
    local gm = Core.gameManager()
    local loc = { X = 0, Y = 0, Z = 0 }
    pcall(function()
        local l, f = gm:K2_GetActorLocation(), gm:GetActorForwardVector()
        loc = { X = l.X + f.X * 80, Y = l.Y + f.Y * 80, Z = l.Z + 20 }
    end)
    return loc
end
X.spawnItem, X.playerDropLoc = spawnItem, playerDropLoc

local function inHotbar(o)
    local st = St()
    if not (st and st.hotbarItems and valid(o)) then return false end
    local ok, items = pcall(st.hotbarItems)
    return ok and items[addr(o)] ~= nil
end
-- take an item away from this player (hotbar through the game's own function, or the world)
local function removeItem(o)
    if not valid(o) then return end
    if inHotbar(o) then local st = St(); if st.revoke then pcall(st.revoke, { o }); log("removeItem %s: from hotbar", tostring(fname(o))); return end end
    local ok, err = pcall(function() return o:K2_DestroyActor() end)
    local dying
    pcall(function() dying = o:IsActorBeingDestroyed() end)
    local role, rep, world
    pcall(function() role = o:GetLocalRole() end)
    pcall(function() rep = o:GetIsReplicated() end)
    pcall(function() world = fname(o:GetWorld()) end)
    log("removeItem %s: ok=%s valid after=%s beingDestroyed=%s role=%s replicated=%s world=%s", tostring(fname(o)), tostring(ok),
        tostring(valid(o)), tostring(dying), tostring(role), tostring(rep), tostring(world))
end

local function callVariants(obj, fn, variants)
    local last
    for _, args in ipairs(variants) do
        local ok, r = pcall(function() return obj[fn](obj, table.unpack(args)) end)
        if ok then return true, r end
        last = r
    end
    log("%s failed: %s", fn, tostring(last))
    return false
end

----------------------------------------------------------------- chop: chopping / bagging table
-- TableInventory is TArray<FDrugInventoryStruct>; its DrugStruct is an FInstancedStruct that Lua can't build, so a
-- row is NEVER written as a whole: amounts are written in place (the game's own RemoveDrugFromArray only lowers
-- Amount and keeps empty rows), and a row the receiver doesn't have yet is created by the game itself: a hidden
-- copy of the item that was put in goes through the table's own InteractHolding (AddToTable + AddDrugToDrugArray).
local DF = {
    n = "Name_2_CAECAA8641D7687B249CBD934510E3F1",
    c = "Color_22_1512FDF34C04374D912593B1667251F7",
    a = "Amount_17_0337860C40FECD4FC8D099840FD6C53D",
    v = "Value_6_404B0706457AA6B86D3A7D9E05C3605D",
    id = "ID_9_F47581D34D948F3795B9B996C75CA5E6",
    t = "DrugType_14_D61F661F4BD0C13A84E8EFA50BF60035",
    ic = "IconActor_28_FDCEA90F4A4EABC24577E69801F4A7C1",
}
X.DF = DF
local function rowKey(e) return tostring(int(e[DF.t])) .. "|" .. str(e[DF.id]) .. "|" .. str(e[DF.n]) end
local function chopRows(a)
    local out = {}
    local arr = a.TableInventory
    for i = 1, arr:GetArrayNum() do
        local e = arr[i]
        out[#out + 1] = { k = rowKey(e), n = int(e[DF.a]), i = i }
    end
    return out
end
-- a destroyed actor stays "valid" for UE4SS until garbage collection: check the destroy flag too
local function alive(o)
    if not valid(o) then return false end
    local dying = false
    pcall(function() dying = o:IsActorBeingDestroyed() == true end)
    return not dying
end
X.alive = alive
local function chopBox(a)
    local o
    pcall(function() o = Core.ksl():Conv_SoftObjectReferenceToObject(a.BaggieBox) end)
    return alive(o) and o or nil
end
X.tpl = {}   -- [row key] = item template that makes this row (learned from puts)
X.rowKey, X.chopRows, X.readChop = rowKey, chopRows, function(a) return K.chop and K.chop.read(a) end
X.applyChop = function(a, t) if K.chop then K.chop.apply(a, t) end end

local function readChop(a)
    local t = { e = {}, o = {}, b = -1 }
    for _, r in ipairs(chopRows(a)) do
        if t.e[r.k] == nil then t.o[#t.o + 1] = r.k end
        t.e[r.k] = (t.e[r.k] or 0) + r.n
    end
    local box = chopBox(a)
    if box then t.b = int(box.Amount) end
    return t
end
local function rowIndex(a, k)
    for _, r in ipairs(chopRows(a)) do if r.k == k then return r.i, r.n end end
    return nil
end
-- create a missing row with the game's own put path (hidden helper item)
local function createRow(a, k)
    local d = X.tpl[k]
    if not d then count("chopNoTemplate"); log("chop: no template for row %s, can't create it here", k); return false end
    local loc = a:K2_GetActorLocation()
    local it = spawnItem(d, { X = loc.X, Y = loc.Y, Z = loc.Z - 3000 }, true)
    if not valid(it) then return false end
    local old = a.TotalStorage
    pcall(function() a.TotalStorage = 1000000000 end)
    worldApplying(true)
    pcall(function() it["IspickedUp?"] = false end)
    local ok = callVariants(a, "InteractHolding", { { it, {}, {} }, { it, {} } })
    worldApplying(false)
    pcall(function() a.TotalStorage = old end)
    if valid(it) then pcall(function() it:K2_DestroyActor() end) end
    local i = rowIndex(a, k)
    if not i then count("chopRowMismatch"); log("chop: helper item made a different row than %s", k) end
    count("chopRowsCreated")
    return ok and i ~= nil
end
local function setRow(a, k, n)
    n = math.max(0, int(n))
    local i, cur = rowIndex(a, k)
    if not i then
        if n == 0 then return true end
        if not createRow(a, k) then return false end
        i, cur = rowIndex(a, k)
        if not i then return false end
    end
    if cur ~= n then
        local ok, err = pcall(function() a.TableInventory[i][DF.a] = n end)
        if not ok then log("chop: amount write failed: %s", tostring(err)); return false end
    end
    return true
end
local boxMissing = {}
local BOX1 = "/Game/BP/Drugs/Item_1gBaggieBox.Item_1gBaggieBox_C"
local function setBox(a, n)
    -- Only the baggie COUNT of a box both tables already have is synced here. Whether a box is on the table at all,
    -- and which one (1g / 10g), is the pickup/place sync's job (world.lua take/put). This used to spawn a 1g box when
    -- mine looked empty and destroy mine when the other side's looked empty; with fast clicking those states lag
    -- the real take/put, which gave wrong-size duplicate boxes and boxes vanishing (user test 2026-12-18 20:08).
    if n == nil or n < 0 then return end
    local box = chopBox(a)
    if not box then return end
    if int(box.Amount) ~= n then
        pcall(function() box.Amount = n end)
        pcall(function() box:UpdateBaggieInstances() end)
        pcall(function() box:UpdateText() end)
    end
end
local function refreshChop(a) pcall(function() a:UpdateInventoryUI() end) end

K.chop = {
    classes = { "BP_ChoppingTable_base_C", "BP_ChoppingTable_Tier2_C", "BP_ChoppingTable_Weed_C", "BP_ChoppingTable_Weed_Tier2_C" },
    hookClass = "/Game/BP/Drugs/BP_ChoppingTable_base.BP_ChoppingTable_base_C",
    read = readChop,
    differs = function(x, y)
        if x.b ~= y.b then return true end
        for k, n in pairs(x.e) do if (y.e[k] or 0) ~= n then return true end end
        for k, n in pairs(y.e) do if (x.e[k] or 0) ~= n then return true end end
        return false
    end,
    apply = function(a, t)
        for _, k in ipairs(t.o or {}) do setRow(a, k, t.e[k] or 0) end
        for _, r in ipairs(chopRows(a)) do if t.e[r.k] == nil and r.n > 0 then setRow(a, r.k, 0) end end
        setBox(a, t.b or -1)
        refreshChop(a)
    end,
}

local chopPrev = {}   -- [key] = state right before the player's click (refreshed every 200 ms)
X.held = nil          -- template of what the player holds (refreshed every 200 ms)
local BAGGIE_CLASS = "/Game/BP/Drugs/Item_1gBaggie.Item_1gBaggie_C"
local newBaggies = {} -- { o, t, mirror } baggies spawned lately (mirror = spawned by world.lua)
local fixes = {}      -- { r = helper baggie with the right contents, t, table } waiting for the mirrored baggie
local fixedAddr = {}

local function newestBaggie(a, since)
    local best
    for _, b in ipairs(newBaggies) do
        if b.t >= since and not b.mirror and alive(b.o) and dist2(b.o, a) < 600 * 600 then
            if not best or b.t >= best.t then best = b end
        end
    end
    return best and best.o or nil
end

-- run BagUpDrug locally for a bag that happened elsewhere: the game removes the drug, uses one baggie and spawns
-- the baggie with the right contents (hidden helper); its contents go into the copy world.lua spawns of the
-- requester's baggie, then the helper is removed.
local function bagHere(a, k, n)
    local i, have = rowIndex(a, k)
    local box = chopBox(a)
    if not i or have < n or not box or int(box.Amount) < 1 then return false end
    local t0 = now()
    X.applying = true
    worldApplying(true)
    local ok = callVariants(a, "BagUpDrug", { { a.TableInventory[i], false }, { a.TableInventory[i], false, {}, {} } })
    Core.pollNew(BAGGIE_CLASS) -- the helper baggie, seen now (onNew polls)
    worldApplying(false)
    X.applying = false
    local r
    for _, b in ipairs(newBaggies) do if b.t >= t0 and alive(b.o) then r = b.o end end
    if valid(r) then
        pcall(function() r["IspickedUp?"] = true end)
        pcall(function() r:SetActorHiddenInGame(true) end)
        pcall(function() r:SetActorEnableCollision(false) end)
        fixedAddr[addr(r)] = true
        fixes[#fixes + 1] = { r = r, t = t0, tbl = a }
    end
    count("chopBagsHere")
    return ok
end

local function copyContents(r, b)
    local ok = pcall(function() b.CustomStruct = r.CustomStruct end)
    if ok then count("baggieContentCopied"); return true end
    -- fallback: the helper (right contents) takes the place of the mirrored copy in world.lua's registry
    local W = World and World._W
    local id = W and W.byAddr and W.byAddr[addr(b)]
    if not (id and W.reg and W.reg[id]) then return false end
    local ok2 = pcall(function()
        r:K2_SetActorTransform(b:GetTransform(), false, {}, false)
        r["IspickedUp?"] = false
        r:SetActorHiddenInGame(false)
        r:SetActorEnableCollision(true)
        W.reg[id].a = r; W.reg[id].addr = addr(r)
        W.byAddr[addr(r)] = id; W.byAddr[addr(b)] = nil
    end)
    if ok2 then
        worldApplying(true); pcall(function() b:K2_DestroyActor() end); worldApplying(false)
        count("baggieSwapped")
        return "swapped"
    end
    return false
end
local function runFixes()
    local keep = {}
    for _, f in ipairs(fixes) do
        local done = false
        if not valid(f.r) then done = true
        else
            for _, b in ipairs(newBaggies) do
                if b.mirror and b.t >= f.t - 8 and alive(b.o) and not fixedAddr[addr(b.o)] and valid(f.tbl)
                    and dist2(b.o, f.tbl) < 800 * 800 and clsName(b.o) == clsName(f.r) then
                    local res = copyContents(f.r, b.o)
                    fixedAddr[addr(b.o)] = true
                    if res ~= "swapped" then worldApplying(true); pcall(function() f.r:K2_DestroyActor() end); worldApplying(false) end
                    done = true
                    break
                end
            end
            if not done and now() - f.t > 8 then
                -- the requester's baggie never arrived here: drop the helper (no duplicate)
                worldApplying(true); pcall(function() f.r:K2_DestroyActor() end); worldApplying(false)
                count("baggieFixTimeout")
                done = true
            end
        end
        if not done then keep[#keep + 1] = f end
    end
    fixes = keep
    local t = now()
    local nb = {}
    for _, b in ipairs(newBaggies) do if t - b.t < 12 and alive(b.o) then nb[#nb + 1] = b end end
    newBaggies = nb
end

local function levelAuth(args) return ownerOf(args.lv) end
local function chopEnt(args) return ent("chop", args.lv, args.key) end
local function chopDelta(d, ctx)
    if type(d) ~= "table" then return end
    for k, tp in pairs(d.tpl or {}) do X.tpl[k] = tp end
    -- a bag somebody else did: run it here too (right baggie contents for the copy of their baggie)
    if d.bag and d.bag.by ~= MP.me and not (ctx and ctx.own) and d.lv == level() then
        local a = find("chop", d.key)
        if a then bagHere(a, d.bag.e, d.bag.n) end
    end
    takeDelta(d, ctx)
end

-- put: a drug item went onto the table (the item is gone from the player who did it)
local function defineChop()
    A.define("chop_put", {
        authority = levelAuth, entity = chopEnt, timeout = 4000,
        predict = function(args) return { e = args.e, n = args.n, tpl = args.tpl } end,
        validate = function(args, from)
            if from == MP.me then return true end
            if args.lv ~= level() then return false, "That table is in another property" end
            local a = find("chop", args.key)
            if not a then return false, "That table is gone" end
            local total = 0
            for _, r in ipairs(chopRows(a)) do total = total + r.n end
            if total + args.n > int(a.TotalStorage) then return false, "Not enough room on chopping table!" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            if args.tpl then X.tpl[args.e] = args.tpl end
            local a = find("chop", args.key)
            local _, cur = rowIndex(a, args.e)
            X.applying = true
            local ok = setRow(a, args.e, (cur or 0) + args.n)
            X.applying = false
            refreshChop(a)
            chopPrev[args.key] = readChop(a)
            if not ok then error("could not add the row") end
            return true
        end,
        delta = function(args)
            local d = deltaOf("chop", args)
            d.tpl = args.tpl and { [args.e] = args.tpl } or nil
            return d
        end,
        onDelta = chopDelta,
        rollback = function(args, why, token, ctx)
            if ctx and ctx.levelGone then return end
            local a = find("chop", args.key)
            if a then
                local _, cur = rowIndex(a, args.e)
                X.applying = true
                setRow(a, args.e, (cur or 0) - args.n)
                X.applying = false
                refreshChop(a)
                chopPrev[args.key] = readChop(a)
            end
            -- the item goes back to the player (on the floor in front of him; world.lua shares it)
            if args.tpl then spawnItem(args.tpl, playerDropLoc(), false, args.n) end
            backToAuthority("chop", args.lv, args.key)
        end,
    })

    -- bag: one baggie filled from a row (the baggie lies on this player's table)
    local bagTok
    A.define("chop_bag", {
        authority = levelAuth, entity = chopEnt, timeout = 4000,
        predict = function(args) local t = bagTok; bagTok = nil; return t end,
        validate = function(args, from)
            if from == MP.me then return true end
            if args.lv ~= level() then return false, "That table is in another property" end
            local a = find("chop", args.key)
            if not a then return false, "That table is gone" end
            local i, have = rowIndex(a, args.e)
            if not i or have < args.n then return false, "Somebody else bagged that already" end
            if not args.skip then
                local box = chopBox(a)
                if not box or int(box.Amount) < 1 then return false, "No more baggies!" end
            end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("chop", args.key)
            local _, before = rowIndex(a, args.e)
            local boxBefore = chopBox(a) and int(chopBox(a).Amount) or -1
            if args.skip then
                X.applying = true; setRow(a, args.e, before - args.n); X.applying = false
            elseif not bagHere(a, args.e, args.n) then
                -- the game's own bag could not run here: write the result directly
                X.applying = true
                setRow(a, args.e, before - args.n)
                if boxBefore > 0 then setBox(a, boxBefore - 1) end
                X.applying = false
            end
            refreshChop(a)
            chopPrev[args.key] = readChop(a)
            return true
        end,
        delta = function(args, _, from)
            local d = deltaOf("chop", args)
            if not args.skip then d.bag = { e = args.e, n = args.n, by = from } end
            return d
        end,
        onDelta = chopDelta,
        rollback = function(args, why, token, ctx)
            -- my baggie was not allowed: it goes, the drug and the baggie go back on the table
            log("chop_bag rolled back (%s): removing my baggie %s", tostring(why), tostring(token and token.baggie and fname(token.baggie)))
            if token and token.baggie then
                local b = token.baggie
                removeItem(b)
                ExecuteWithDelay(500, function()
                    ExecuteInGameThread(function()
                        if valid(b) and not alive(b) then
                            log("chop_bag rollback: baggie %s is being destroyed (waits for GC): gone", tostring(fname(b)))
                        elseif valid(b) then
                            local W = World and World._W
                            local par, held, reg, pend = "-", "?", "-", "-"
                            pcall(function() local p = b:GetAttachParentActor(); if valid(p) then par = fname(p) end end)
                            pcall(function() held = tostring(b["IspickedUp?"]) end)
                            pcall(function() reg = tostring(W and W.byAddr and W.byAddr[addr(b)]) end)
                            pcall(function() pend = tostring(W and W.pending and W.pending[addr(b)]) end)
                            log("chop_bag rollback diag: %s attached=%s pickedUp=%s hotbar=%s worldId=%s worldPending=%s addrSame=%s",
                                tostring(fname(b)), par, held, tostring(inHotbar(b)), reg, pend, tostring(addr(b)))
                            worldApplying(true)
                            local ok, err = pcall(function() b:K2_DestroyActor() end)
                            if valid(b) then
                                -- destroy refused: take it out of play (hidden, no collision, unusable, far below)
                                pcall(function() b:SetActorHiddenInGame(true) end)
                                pcall(function() b:SetActorEnableCollision(false) end)
                                pcall(function() b["IspickedUp?"] = true end)
                                pcall(function() b.Amount = 0 end)
                                pcall(function() local l = b:K2_GetActorLocation(); b:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z - 100000 }, false, {}, true) end)
                                pcall(function() b:SetLifeSpan(0.1) end)
                            end
                            worldApplying(false)
                            log("chop_bag rollback: baggie %s survived destroy (%s), parked out of play", tostring(fname(b)), tostring(err))
                        else
                            log("chop_bag rollback: baggie gone")
                        end
                    end)
                end)
            end
            if ctx and ctx.levelGone then return end
            local a = find("chop", args.key)
            if a then
                local _, cur = rowIndex(a, args.e)
                X.applying = true
                setRow(a, args.e, (cur or 0) + args.n)
                if not args.skip then
                    local box = chopBox(a)
                    if box then setBox(a, int(box.Amount) + 1) end
                end
                X.applying = false
                refreshChop(a)
                chopPrev[args.key] = readChop(a)
            end
            backToAuthority("chop", args.lv, args.key)
        end,
    })
    X.setBagToken = function(t) bagTok = t end
end

local function chopHooks(def)
    local base = def.hookClass
    return {
        [base .. ":InteractHolding"] = function(self)
            local a = self:get()
            local key = keyOf(a)
            if not key then return end
            local prev, cur = chopPrev[key], readChop(a)
            chopPrev[key] = cur
            if not prev then return end
            local lv = level()
            for k, n in pairs(cur.e) do
                local d = n - (prev.e[k] or 0)
                if d > 0 then
                    local tp = X.held
                    if tp then X.tpl[k] = tp end
                    count("chopPuts")
                    A.run("chop_put", { lv = lv, key = key, e = k, n = d, tpl = tp })
                end
            end
            if cur.b ~= prev.b and isAuth(lv) then streamOne("chop", key, a) end
        end,
        [base .. ":AddBaggieBoxToTable"] = function(self)
            local a = self:get()
            local key = keyOf(a)
            if key then chopPrev[key] = readChop(a); if isAuth(level()) then streamOne("chop", key, a) end end
        end,
        [base .. ":BagUpDrug"] = function(self, drug, skipSpawn)
            local a = self:get()
            local key = keyOf(a)
            if not key then return end
            local k
            pcall(function() k = rowKey(drug:get()) end)
            local prev, cur = chopPrev[key], readChop(a)
            chopPrev[key] = cur
            if not (k and prev) then return end
            local n = (prev.e[k] or 0) - (cur.e[k] or 0)
            if n <= 0 then return end -- nothing was bagged ("No more baggies!" etc.)
            local skip = false
            pcall(function() skip = skipSpawn:get() == true end)
            local baggie = (not skip) and newestBaggie(a, now() - 1) or nil
            if baggie then fixedAddr[addr(baggie)] = true end
            count("chopBags")
            X.setBagToken({ baggie = baggie })
            A.run("chop_bag", { lv = level(), key = key, e = k, n = n, skip = skip })
            X.setBagToken(nil)
        end,
    }
end

----------------------------------------------------------------- breed: weed breeding table
-- State: Seeds (TArray<Struct_StrainInventory>), BreedingSeedState (0 idle, 1 breeding, 2 ready), DueDate,
-- Parent1/Parent2/OutcomeStrain/GeneratedStrainName. All plain structs, written whole through the strain codec.
local SI = { s = "Strain_5_2793496C4DE18736BFDA9AA577F8E8E1", a = "Amount_4_14357D094D3C475C1026BF88A165AF44" }
local function readBreed(a)
    local t = { sd = {}, bs = int(a.BreedingSeedState), due = 0 }
    pcall(function()
        Core.forEach(a.Seeds, function(_, e)
            local s = e:get()
            t.sd[#t.sd + 1] = { s = readStrain(s[SI.s]), n = int(s[SI.a]) }
        end)
    end)
    if TS() and TS().ticksOf then pcall(function() t.due = TS().ticksOf(a.DueDate) or 0 end) end
    t.p1 = readStrain(a.Parent1)
    t.p2 = readStrain(a.Parent2)
    t.oc = readStrain(a.OutcomeStrain)
    pcall(function() t.gn = str(a.GeneratedStrainName) end)
    return t
end
local function seedCounts(t)
    local m = {}
    for _, x in ipairs(t and t.sd or {}) do local id = strainId(x.s); m[id] = (m[id] or 0) + x.n end
    return m
end
K.breed = {
    classes = { "BP_WeedBreedingTable_C" },
    hookClass = "/Game/BP/Drugs/Weed/Breeding/BP_WeedBreedingTable.BP_WeedBreedingTable_C",
    read = readBreed,
    differs = function(a, b)
        if a.bs ~= b.bs or strainId(a.p1) ~= strainId(b.p1) or strainId(a.p2) ~= strainId(b.p2)
            or strainId(a.oc) ~= strainId(b.oc) or math.abs(num(a.due) - num(b.due)) > 600000000 then return true end
        local x, y = seedCounts(a), seedCounts(b)
        for k, n in pairs(x) do if y[k] ~= n then return true end end
        for k, n in pairs(y) do if x[k] ~= n then return true end end
        return false
    end,
    apply = function(a, t)
        local list = {}
        for _, x in ipairs(t.sd or {}) do list[#list + 1] = { [SI.s] = makeStrain(x.s), [SI.a] = x.n } end
        a.Seeds = list
        a.Parent1 = makeStrain(t.p1)
        a.Parent2 = makeStrain(t.p2)
        a.OutcomeStrain = makeStrain(t.oc)
        pcall(function() a.GeneratedStrainName = FText(t.gn or "") end)
        if t.due and t.due > 0 and TS() and TS().setDateTime then TS().setDateTime(a, "DueDate", t.due) end
        a.BreedingSeedState = t.bs
        pcall(function() a:ShowBreedProgressVisuals(t.bs == 1 or t.bs == 2) end)
        if t.bs ~= 0 and t.oc and t.oc.n ~= "" then pcall(function() a:UpdateStrainVisuals(makeStrain(t.oc)) end) end
    end,
}

local breedPrev = {}
local strainHold = {}   -- [strain id] = true while my collect of it is pending (don't announce it yet)
local function breedEnt(args) return ent("breed", args.lv, args.key) end

local function defineBreed()
    -- seed(s) put on the table (the seed item was used up on the player who did it)
    A.define("breed_seed", {
        authority = levelAuth, entity = breedEnt,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            if args.lv ~= level() or not find("breed", args.key) then return false, "That breeding table is gone" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("breed", args.key)
            X.applying = true
            for _, x in ipairs(args.add or {}) do
                for _ = 1, x.n do pcall(function() a:AddSeed(makeStrain(x.s)) end) end
            end
            X.applying = false
            breedPrev[args.key] = readBreed(a)
            return true
        end,
        delta = function(args) return deltaOf("breed", args) end,
        onDelta = takeDelta,
        rollback = function(args, why, token, ctx)
            -- give the seeds back
            for _, x in ipairs(args.add or {}) do
                if args.tpl then spawnItem(args.tpl, playerDropLoc(), false, x.n) end
            end
            if not (ctx and ctx.levelGone) then backToAuthority("breed", args.lv, args.key) end
        end,
    })
    -- parents chosen in the table's screen (UI state; last writer wins while idle)
    A.define("breed_set", {
        authority = levelAuth, entity = breedEnt, quiet = true,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            local a = args.lv == level() and find("breed", args.key)
            if not a then return false, "That breeding table is gone" end
            if int(a.BreedingSeedState) ~= 0 then return false, "That table is already breeding" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("breed", args.key)
            X.applying = true
            pcall(function() a.Parent1 = makeStrain(args.s.p1); a.Parent2 = makeStrain(args.s.p2) end)
            X.applying = false
            breedPrev[args.key] = readBreed(a)
            return true
        end,
        delta = function(args) return deltaOf("breed", args) end,
        onDelta = takeDelta,
        rollback = function(args, why, token, ctx) if not (ctx and ctx.levelGone) then backToAuthority("breed", args.lv, args.key) end end,
    })
    -- start breeding: only one player can start a given table (the first one in the authority's queue)
    A.define("breed_start", {
        authority = levelAuth, entity = breedEnt,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            local a = args.lv == level() and find("breed", args.key)
            if not a then return false, "That breeding table is gone" end
            if int(a.BreedingSeedState) ~= 0 then return false, "Somebody already started this breeding table" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("breed", args.key)
            applyK("breed", a, args.s) -- the requester's result: seeds used, parents, outcome, due date, state 1
            breedPrev[args.key] = readBreed(a)
            return true
        end,
        delta = function(args) return deltaOf("breed", args) end,
        onDelta = takeDelta,
        rollback = function(args, why, token, ctx) if not (ctx and ctx.levelGone) then backToAuthority("breed", args.lv, args.key) end end,
    })
    -- collect the new strain: exactly once per breeding
    A.define("breed_collect", {
        authority = levelAuth, entity = breedEnt,
        predict = function(args) strainHold[strainId(args.oc)] = true; return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            local a = args.lv == level() and find("breed", args.key)
            if not a then return false, "That breeding table is gone" end
            if int(a.BreedingSeedState) ~= 2 then return false, "Those seeds are not ready (or were collected already)" end
            if strainId(readStrain(a.OutcomeStrain)) ~= strainId(args.oc) then return false, "Those seeds were collected already" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("breed", args.key)
            X.applying = true
            -- the game's own collect: adds the strain to this player's catalogue and resets the table
            local ok = callVariants(a, "Collect seeds", { {} })
            X.applying = false
            if not ok then error("collect failed") end
            breedPrev[args.key] = readBreed(a)
            if MP.role == "host" then X.strainsDirty = true end
            return true
        end,
        delta = function(args) return deltaOf("breed", args) end,
        onDelta = takeDelta,
        commit = function(args) strainHold[strainId(args.oc)] = nil; X.strainsDirty = true end,
        rollback = function(args, why, token, ctx)
            local id = strainId(args.oc)
            strainHold[id] = nil
            -- my local collect added the strain: take it out again unless the host's catalogue has it
            if not (X.hostStrains and X.hostStrains[id]) and MP.role ~= "host" then X.removeStrainLocal(args.oc) end
            if not (ctx and ctx.levelGone) then backToAuthority("breed", args.lv, args.key) end
        end,
    })
end

local function breedHook(fn)
    return function(self)
        local a = self:get()
        local key = keyOf(a)
        if not key then return end
        local prev, cur = breedPrev[key], readBreed(a)
        breedPrev[key] = cur
        if not prev then return end
        local lv = level()
        if fn == "Collect seeds" then
            if prev.bs == 2 and cur.bs == 0 then A.run("breed_collect", { lv = lv, key = key, oc = prev.oc }) end
        elseif fn == "StartBreeding" then
            if prev.bs == 0 and cur.bs == 1 then A.run("breed_start", { lv = lv, key = key, s = cur }) end
        elseif fn == "InteractHolding" then
            local p, c, add = seedCounts(prev), seedCounts(cur), {}
            for _, x in ipairs(cur.sd) do
                local id = strainId(x.s)
                local d = (c[id] or 0) - (p[id] or 0)
                if d > 0 then add[#add + 1] = { s = x.s, n = d }; p[id] = c[id] end
            end
            if #add > 0 then A.run("breed_seed", { lv = lv, key = key, add = add, tpl = X.held }) end
        else -- OnDropStrain / ClearStrain: parent choice
            if strainId(prev.p1) ~= strainId(cur.p1) or strainId(prev.p2) ~= strainId(cur.p2) then
                A.run("breed_set", { lv = lv, key = key, s = { p1 = cur.p1, p2 = cur.p2 } })
            end
        end
    end
end

----------------------------------------------------------------- strains: GameManager.WeedStrains (host-owned)
local function readStrains()
    local gm, out = Core.gameManager(), {}
    if not gm then return out end
    pcall(function() Core.forEach(gm.WeedStrains, function(_, e) local t = readStrain(e:get()); if t then out[#out + 1] = t end end) end)
    return out
end
local function strainSet(list) local m = {}; for _, t in ipairs(list) do m[strainId(t)] = t end; return m end
local function refreshStrainUI()
    for _, a in ipairs(FindAllOf("BP_WeedBreedingTable_C") or {}) do
        if valid(a) and not isDefault(a) then pcall(function() a:OnUpdateUnlockedStrains() end) end
    end
end
local function addStrainLocal(t)
    local gm = Core.gameManager()
    if not gm then return false end
    X.applying = true
    local ok, err = pcall(function() local arr = gm.WeedStrains; arr[arr:GetArrayNum() + 1] = makeStrain(t) end)
    X.applying = false
    if not ok then log("strain add failed: %s", tostring(err)) end
    count("strainsAdded")
    return ok
end
function X.removeStrainLocal(t)
    local gm = Core.gameManager()
    if not gm then return end
    X.applying = true
    callVariants(gm, "OnRemoveStrain", { { makeStrain(t) } })
    X.applying = false
    count("strainsRemoved")
end
X.knownHost, X.sentAdd = {}, {}
-- joiner: make my catalogue match the host's list
local function takeStrainList(list)
    if MP.role == "host" or type(list) ~= "table" then return end
    local host = strainSet(list)
    X.hostStrains = host
    for id in pairs(host) do X.knownHost[id] = true end
    local mine = strainSet(readStrains())
    local changed = false
    for _, t in ipairs(list) do
        if not mine[strainId(t)] then addStrainLocal(t); changed = true end
    end
    for id, t in pairs(mine) do
        if not host[id] and X.knownHost[id] and not strainHold[id] and not X.sentAdd[id] then
            X.removeStrainLocal(t); changed = true -- the host removed it
        end
    end
    if changed then refreshStrainUI() end
end
local function defineStrains()
    A.define("strain_add", {
        authority = function() return hostId() end, quiet = true,
        validate = function() return true end,
        apply = function(args)
            if MP.role ~= "host" then return nil end
            local mine = strainSet(readStrains())
            if not mine[strainId(args.s)] then addStrainLocal(args.s); refreshStrainUI() end
            X.strainsDirty = true
            return true
        end,
        delta = function() return { l = readStrains() } end,
        onDelta = function(d) if d then takeStrainList(d.l) end end,
        commit = function(args) X.knownHost[strainId(args.s)] = true end,
        rollback = function(args) X.sentAdd[strainId(args.s)] = nil end,
    })
    A.define("strain_remove", {
        authority = function() return hostId() end, quiet = true,
        validate = function() return true end,
        apply = function(args, from)
            if from ~= MP.me then
                local mine = strainSet(readStrains())
                if mine[strainId(args.s)] then X.removeStrainLocal(args.s); refreshStrainUI() end
            end
            X.strainsDirty = true
            return true
        end,
        delta = function() return { l = readStrains() } end,
        onDelta = function(d) if d then takeStrainList(d.l) end end,
    })
end
local strainSig, strainAt = nil, -100
local function strainTick()
    local list = readStrains()
    local ids = {}
    for _, t in ipairs(list) do ids[#ids + 1] = strainId(t) end
    local sig = table.concat(ids, ";")
    if MP.role == "host" then
        if sig ~= strainSig or X.strainsDirty or now() - strainAt > 15 then
            strainSig, strainAt, X.strainsDirty = sig, now(), false
            MP.toAll({ t = "xw", l = list })
        end
        return
    end
    if not X.hostStrains then return end -- wait for the host's list first
    for _, t in ipairs(list) do
        local id = strainId(t)
        if not X.hostStrains[id] and not X.knownHost[id] and not strainHold[id] and not X.sentAdd[id] then
            X.sentAdd[id] = true
            count("strainAddSent")
            A.run("strain_add", { s = t })
        end
    end
end

----------------------------------------------------------------- temp: meth temperature slider / thermometer dial
K.temp = {
    classes = { "BP_tempAdjuster_C", "BP_MethThermometer_C" },
    read = function(a)
        local t = {}
        pcall(function() t.p = r3(a.Position) end)
        pcall(function() t.d = r3(a.DesiredTemperature) end)
        return t
    end,
    differs = function(a, b) return math.abs(num(a.p) - num(b.p)) > 0.005 or math.abs(num(a.d) - num(b.d)) > 0.05 end,
    apply = function(a, t)
        if t.p then pcall(function() a.Position = t.p end); pcall(function() a:UpdatePosition() end) end
        if t.d then
            pcall(function() a.DesiredTemperature = t.d end)
            pcall(function() a:SetArrowRotation() end)
            pcall(function() a:SetTemperatureDisplay() end)
        end
    end,
}
local tempPrev = {}
local function defineSet()
    -- simple last-writer-wins settings (no items, no money): temperature slider / dial
    A.define("x_set", {
        authority = levelAuth, quiet = true,
        entity = function(args) return ent(args.k, args.lv, args.key) end,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            return args.lv == level() and K[args.k] ~= nil and find(args.k, args.key) ~= nil, "gone"
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            applyK(args.k, find(args.k, args.key), args.s)
            return true
        end,
        delta = function(args) return deltaOf(args.k, args) end,
        onDelta = takeDelta,
        rollback = function(args, why, token, ctx) if not (ctx and ctx.levelGone) then backToAuthority(args.k, args.lv, args.key) end end,
    })
end
local function tempHook(self)
    local a = self:get()
    local key = keyOf(a)
    if not key then return end
    local cur = readK("temp", a)
    local prev = tempPrev[key]
    tempPrev[key] = cur
    if cur and (not prev or K.temp.differs(prev, cur)) then
        A.run("x_set", { k = "temp", lv = level(), key = key, s = cur })
    end
end

----------------------------------------------------------------- deal: dealing table (contents live in its shelf sections)
local dealSig = {}
local function dealTick()
    for _, a in ipairs(FindAllOf("BP_DealingTable_C") or {}) do
        if valid(a) and not isDefault(a) then
            local parts = {}
            pcall(function()
                Core.forEach(a["Shelf Storage Section"], function(_, e)
                    local s = e:get()
                    local n = 0
                    pcall(function() n = s.Inventory[ "Actors_4_55AAC2234773BCDFF49A6EA44BB324A6" ]:GetArrayNum() end)
                    parts[#parts + 1] = tostring(n)
                end)
            end)
            local sig = table.concat(parts, ",")
            local k = addr(a)
            if dealSig[k] ~= nil and dealSig[k] ~= sig then
                X.applying = true
                pcall(function() a:UpdateTable() end)
                X.applying = false
                count("dealRefresh")
            end
            dealSig[k] = sig
        end
    end
end

----------------------------------------------------------------- sbox: smuggling box contents
-- world.lua mirrors the box (class + amount); its Contents (FDrugInventoryStruct) and category ride along here.
-- Only filled into a copy that is still empty (the copy that was made by the mirror), never overwritten.
local function readBoxContents(b)
    local c = b.Contents
    local t = {}
    pcall(function() t.n = str(c[DF.n]) end)
    pcall(function() t.a = int(c[DF.a]) end)
    pcall(function() t.v = int(c[DF.v]) end)
    pcall(function() t.id = str(c[DF.id]) end)
    pcall(function() t.t = int(c[DF.t]) end)
    pcall(function() t.ic = pathOf(c[DF.ic]) end)
    pcall(function()
        local col = c[DF.c]
        local sc = col.SpecifiedColor
        t.c = { r3(sc.R), r3(sc.G), r3(sc.B), r3(sc.A), int(col.ColorUseRule) }
    end)
    pcall(function() t.cat = int(b.ContentCategory) end)
    return t
end
local function boxEmpty(t) return (t.a or 0) == 0 and (t.id or "") == "" end
local function fillBox(b, t)
    X.applying = true
    pcall(function() b.Contents[DF.n] = FText(t.n or "") end)
    pcall(function() b.Contents[DF.a] = t.a or 0 end)
    pcall(function() b.Contents[DF.v] = t.v or 0 end)
    pcall(function() b.Contents[DF.id] = t.id or "" end)
    pcall(function() b.Contents[DF.t] = t.t or 0 end)
    if t.ic then pcall(function() b.Contents[DF.ic] = resolve(t.ic) end) end
    if t.c then
        pcall(function()
            b.Contents[DF.c] = { SpecifiedColor = { R = t.c[1], G = t.c[2], B = t.c[3], A = t.c[4] }, ColorUseRule = t.c[5] or 0 }
        end)
    end
    if t.cat then pcall(function() b.ContentCategory = t.cat end) end
    pcall(function() b:SetTextToCategory() end)
    X.applying = false
    count("boxFilled")
end
local boxSent, boxWait = {}, {}
local function boxTick()
    for _, b in ipairs(FindAllOf("Item_SmugglingBox_C") or {}) do
        if valid(b) and not isDefault(b) then
            local id = itemId(b)
            if id then
                local t = readBoxContents(b)
                if not boxEmpty(t) then
                    local sig = Core.json.encode(t)
                    if boxSent[id] ~= sig then boxSent[id] = sig; MP.toAll({ t = "xb", id = id, s = t }) end
                end
            end
        end
    end
    for id, w in pairs(boxWait) do
        local b = itemById(id)
        if b then
            if boxEmpty(readBoxContents(b)) then fillBox(b, w.s) end
            boxWait[id] = nil
        elseif now() - w.t > 20 then boxWait[id] = nil end
    end
end
local function onBox(from, m)
    if type(m.s) ~= "table" or not m.id then return end
    boxSent[m.id] = Core.json.encode(m.s)
    local b = itemById(m.id)
    if b then
        if boxEmpty(readBoxContents(b)) then fillBox(b, m.s) end
    else
        boxWait[m.id] = { s = m.s, t = now() }
    end
end

----------------------------------------------------------------- veh: smuggling vehicles (authority = host)
-- A car is keyed by the parking spot it stands on (same spot on both machines; car FNames differ for new cars).
local VEH_CLASSES = { "BP_Vehicle_Base_C", "BP_Vehicle_Hatchback_C", "BP_Vehicle_PickupTruck_C", "BP_Vehicle_Sedan_C",
    "BP_Vehicle_Sport_C", "BP_Vehicle_Van_C" }
local vehKeys = {}   -- [address] = key
local function vehKey(a)
    local ad = addr(a)
    if vehKeys[ad] then return vehKeys[ad] end
    local best, bd
    for _, s in ipairs(FindAllOf("BP_ParkingSpot_C") or {}) do
        if valid(s) and not isDefault(s) then
            local d = dist2(a, s)
            if not bd or d < bd then best, bd = s, d end
        end
    end
    local k
    if best and bd < 600 * 600 then k = "spot:" .. tostring(fname(best))
    else
        pcall(function()
            local l = a:K2_GetActorLocation()
            k = "loc:" .. math.floor(l.X / 100 + 0.5) .. "," .. math.floor(l.Y / 100 + 0.5)
        end)
    end
    if k then vehKeys[ad] = k end
    return k
end
local BI = {
    n = "Name_3_044414B04CFD6493BCDC9BA083D2B6E3",
    pd = "Preferreddrug_5_81ECA7E0406E371939629B908FD9B518",
    co = "Country_8_C347795D4DD4B6BB2C26E5BFD16637A5",
    th = "Thumbnail_11_50E15F954CBA29837683E798F79B157E",
    mx = "Maxordersize_14_7504A1364B04B4B65C32708C4FD14B13",
}
local function vehBoxes(a)
    local out, ksl = {}, Core.ksl()
    pcall(function()
        Core.forEach(a.BoxItems, function(_, e)
            local o = ksl:Conv_SoftObjectReferenceToObject(e:get())
            if valid(o) then out[#out + 1] = o end
        end)
    end)
    return out
end
local function readVeh(a)
    local t = { cls = pathOf(a:GetClass()) }
    pcall(function() t.cs = int(a["Car state"]) end)
    pcall(function() t.rc = int(a.RouteCost) end)
    pcall(function() t.rr = r3(a.RouteRisk) end)
    pcall(function() t.su = r3(a.Suspicion) end)
    pcall(function() t.rt = r3(kml():GetTotalSeconds(a.RouteTime)) end)
    if TS() and TS().ticksOf then pcall(function() t.ret = TS().ticksOf(a.ReturnTime) end) end
    pcall(function() local c = a.SelectedColor; t.col = { r3(c.R), r3(c.G), r3(c.B), r3(c.A) } end)
    pcall(function()
        local o = a.Order
        t.o = { n = str(o[DF.n]), a = int(o[DF.a]), v = int(o[DF.v]), id = str(o[DF.id]), t = int(o[DF.t]) }
    end)
    pcall(function()
        local b = a.BuyerInfo
        t.bi = { n = str(b[BI.n]), pd = int(b[BI.pd]), co = str(b[BI.co]), th = pathOf(b[BI.th]), mx = int(b[BI.mx]) }
    end)
    t.bx = {}
    for _, b in ipairs(vehBoxes(a)) do t.bx[#t.bx + 1] = itemId(b) or ("?" .. tostring(fname(b))) end
    return t
end
local function writeVehFields(a, t)
    if t.rc then pcall(function() a.RouteCost = t.rc end) end
    if t.rr then pcall(function() a.RouteRisk = t.rr end) end
    if t.su then pcall(function() a.Suspicion = t.su end) end
    if t.rt then pcall(function() a.RouteTime = kml():FromSeconds(t.rt) end) end
    if t.ret and t.ret > 0 and TS() and TS().setDateTime then TS().setDateTime(a, "ReturnTime", t.ret) end
    if t.col then pcall(function() a.SelectedColor = { R = t.col[1], G = t.col[2], B = t.col[3], A = t.col[4] } end) end
    if t.o then
        pcall(function() a.Order[DF.n] = FText(t.o.n or "") end)
        pcall(function() a.Order[DF.a] = t.o.a or 0 end)
        pcall(function() a.Order[DF.v] = t.o.v or 0 end)
        pcall(function() a.Order[DF.id] = t.o.id or "" end)
        pcall(function() a.Order[DF.t] = t.o.t or 0 end)
    end
    if t.bi then
        pcall(function()
            a.BuyerInfo = { [BI.n] = t.bi.n or "", [BI.pd] = t.bi.pd or 0, [BI.co] = FText(t.bi.co or ""),
                [BI.th] = resolve(t.bi.th), [BI.mx] = t.bi.mx or 0 }
        end)
    end
end
K.veh = {
    classes = VEH_CLASSES,
    hostOwned = true,
    key = vehKey,
    read = readVeh,
    differs = function(a, b)
        local x, y = Core.json.encode({ a.cs, a.rc, a.o, a.col, a.bx, a.bi }), Core.json.encode({ b.cs, b.rc, b.o, b.col, b.bx, b.bi })
        return x ~= y or math.abs(num(a.ret) - num(b.ret)) > 600000000
    end,
    apply = function(a, t)
        -- pallet first (AddBoxToPallet also adds the box's contents to the order), then the exact fields
        local want = {}
        for _, id in ipairs(t.bx or {}) do want[id] = true end
        local have = {}
        for _, b in ipairs(vehBoxes(a)) do
            local id = itemId(b)
            if id then have[id] = true end
            if id and not want[id] then callVariants(a, "RemoveBoxFromPallet", { { b, false }, { b, {} }, { b } }) end
        end
        for id in pairs(want) do
            if not have[id] then
                local b = itemById(id)
                if b then callVariants(a, "AddBoxToPallet", { { b, false }, { b, {} }, { b } }) end
            end
        end
        writeVehFields(a, t)
        if t.cs then pcall(function() a["Car state"] = t.cs end) end
        pcall(function() a:SetPaintColor() end)
        pcall(function() a:UpdateVisualsFromCarState() end)
        pcall(function() a:OrganizePalletItems() end)
    end,
    missing = function(key, s)
        -- the host has a car here that I don't: let the game's own vehicle manager spawn it
        X.vehSpawnAt = X.vehSpawnAt or {}
        if (X.vehSpawnAt[key] or -100) > now() - 20 then return end
        X.vehSpawnAt[key] = now()
        local mgr = FindFirstOf("BP_VehicleManager_C")
        local cls = resolve(s.cls)
        if not (valid(mgr) and cls) then return end
        local c = s.col or { 1, 1, 1, 1 }
        X.applying = true
        callVariants(mgr, "SpawnNewCar", { { cls, { R = c[1], G = c[2], B = c[3], A = c[4] }, false }, { cls, { R = c[1], G = c[2], B = c[3], A = c[4] }, {} }, { cls, { R = c[1], G = c[2], B = c[3], A = c[4] } } })
        X.applying = false
        indexAt = -100
        count("vehSpawned")
    end,
}

local vehPrev = {}
local function vehEnt(args) return ent("veh", args.lv, args.key) end
local function hostAuth() return hostId() end
local function defineVeh()
    A.define("veh_load", {
        authority = hostAuth, entity = vehEnt,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            local a = find("veh", args.key)
            if not a then return false, "That car is not here" end
            if int(a["Car state"]) ~= args.cs then return false, "That car was sent off already" end
            if not itemById(args.box) then return false, "That box is gone" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a, b = find("veh", args.key), itemById(args.box)
            X.applying = true
            local ok = callVariants(a, "AddBoxToPallet", { { b, false }, { b, {} }, { b } })
            X.applying = false
            vehPrev[args.key] = readVeh(a)
            if not ok then error("AddBoxToPallet failed") end
            return true
        end,
        delta = function(args) return deltaOf("veh", args) end,
        onDelta = takeDelta,
        rollback = function(args, why, token, ctx)
            local a, b = find("veh", args.key), itemById(args.box)
            if a and b then X.applying = true; callVariants(a, "RemoveBoxFromPallet", { { b, false }, { b, {} }, { b } }); X.applying = false end
            backToAuthority("veh", args.lv, args.key)
        end,
    })
    A.define("veh_unload", {
        authority = hostAuth, entity = vehEnt, quiet = true,
        predict = function(args) return args end,
        validate = function(args, from) return from == MP.me or find("veh", args.key) ~= nil, "That car is not here" end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a, b = find("veh", args.key), itemById(args.box)
            if b then X.applying = true; callVariants(a, "RemoveBoxFromPallet", { { b, false }, { b, {} }, { b } }); X.applying = false end
            vehPrev[args.key] = readVeh(a)
            return true
        end,
        delta = function(args) return deltaOf("veh", args) end,
        onDelta = takeDelta,
        rollback = function(args) backToAuthority("veh", args.lv, args.key) end,
    })
    -- send on delivery: the host runs the game's own SendOnDelivery (its SmuggleOrders entry and the payout
    -- happen on the host only); a second sender of the same car is denied
    A.define("veh_send", {
        authority = hostAuth, entity = vehEnt, timeout = 5000,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            local a = find("veh", args.key)
            if not a then return false, "That car is not here" end
            if int(a["Car state"]) == args.sent then return false, "Somebody already sent that car" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("veh", args.key)
            local gm, before, after = Core.gameManager(), nil, nil
            pcall(function() before = gm.Money end)
            X.applying = true
            writeVehFields(a, args.s)
            pcall(function() a["Car state"] = args.cs end)
            local ok = callVariants(a, "SendOnDelivery", { {} })
            X.applying = false
            -- the joiner's own SendOnDelivery may have paid there too (forwarded as income): pay only once
            pcall(function() after = gm.Money end)
            local d = (before and after) and (after - before) or 0
            if d > 0 then
                if MP.takeRecentIncome and MP.takeRecentIncome(from, d) then
                    pcall(function() gm.Money = before end)
                    log("veh_send: joiner's payout %d already applied, host payout undone", d)
                elseif MP.expectIncome then
                    MP.expectIncome(from, d) -- a copy arriving after this is dropped
                end
            end
            vehPrev[args.key] = readVeh(a)
            if not ok then error("SendOnDelivery failed") end
            if int(a["Car state"]) ~= args.sent then log("veh_send: host car state %s after send (requester %s)", tostring(a["Car state"]), tostring(args.sent)) end
            return true
        end,
        delta = function(args) return deltaOf("veh", args) end,
        onDelta = takeDelta,
        rollback = function(args) backToAuthority("veh", args.lv, args.key) end,
    })
    A.define("veh_paint", {
        authority = hostAuth, entity = vehEnt, quiet = true,
        predict = function(args) return args end,
        validate = function(args, from) return from == MP.me or find("veh", args.key) ~= nil, "That car is not here" end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local a = find("veh", args.key)
            X.applying = true
            writeVehFields(a, { col = args.col })
            pcall(function() a:SetPaintColor() end)
            X.applying = false
            vehPrev[args.key] = readVeh(a)
            return true
        end,
        delta = function(args) return deltaOf("veh", args) end,
        onDelta = takeDelta,
        rollback = function(args) backToAuthority("veh", args.lv, args.key) end,
    })
    -- a joiner bought a car: the host's vehicle manager spawns it too (on the same free parking spot)
    A.define("veh_buy", {
        authority = hostAuth,
        predict = function(args) return args end,
        validate = function(args, from)
            if from == MP.me then return true end
            local mgr = FindFirstOf("BP_VehicleManager_C")
            if not valid(mgr) then return false, "No parking here" end
            return true
        end,
        apply = function(args, from)
            if from == MP.me then return nil end
            local mgr, cls = FindFirstOf("BP_VehicleManager_C"), resolve(args.cls)
            local c = args.col or { 1, 1, 1, 1 }
            X.applying = true
            local ok = callVariants(mgr, "SpawnNewCar", { { cls, { R = c[1], G = c[2], B = c[3], A = c[4] }, false }, { cls, { R = c[1], G = c[2], B = c[3], A = c[4] }, {} }, { cls, { R = c[1], G = c[2], B = c[3], A = c[4] } } })
            X.applying = false
            indexAt = -100
            if not ok then error("SpawnNewCar failed") end
            return true
        end,
        rollback = function(args)
            -- the car I spawned is not on the host: remove it again
            local a = args.addr and nil
            for _, cn in ipairs(VEH_CLASSES) do
                for _, v in ipairs(FindAllOf(cn) or {}) do
                    if valid(v) and fname(v) == args.fn then a = v end
                end
            end
            if a then X.applying = true; pcall(function() a:K2_DestroyActor() end); X.applying = false end
        end,
    })
end

local function vehHook(fn)
    return function(self, p1)
        local a = self:get()
        local key = vehKey(a)
        if not key then return end
        local prev, cur = vehPrev[key], readVeh(a)
        vehPrev[key] = cur
        if not prev then return end
        local lv = level()
        if fn == "AddBoxToPallet" or fn == "RemoveBoxFromPallet" then
            local b
            pcall(function() b = p1:get() end)
            local id = valid(b) and itemId(b)
            if not id then return end
            local was, is = false, false
            for _, x in ipairs(prev.bx) do if x == id then was = true end end
            for _, x in ipairs(cur.bx) do if x == id then is = true end end
            if fn == "AddBoxToPallet" and is and not was then A.run("veh_load", { lv = lv, key = key, box = id, cs = prev.cs })
            elseif fn == "RemoveBoxFromPallet" and was and not is then A.run("veh_unload", { lv = lv, key = key, box = id }) end
        elseif fn == "SendOnDelivery" then
            if prev.cs ~= cur.cs then A.run("veh_send", { lv = lv, key = key, cs = prev.cs, sent = cur.cs, s = cur }) end
        elseif fn == "SetOrderOnCar" then
            -- the order screen: nothing to send yet, SendOnDelivery carries it
        elseif fn == "SetPaintColor" then
            if Core.json.encode(prev.col) ~= Core.json.encode(cur.col) then A.run("veh_paint", { lv = lv, key = key, col = cur.col }) end
        end
    end
end

----------------------------------------------------------------- hooks
local GM_CLASS = "/Game/BP/Player/GameManager/GameManager.GameManager_C"
local TEMP_ADJ = "/Game/BP/BuildingItems/DrugStations/Meth/BP_tempAdjuster.BP_tempAdjuster_C"
local THERMO = "/Game/BP/BuildingItems/DrugStations/Meth/BP_MethThermometer.BP_MethThermometer_C"
local VEH = "/Game/BP/Vehicles/BP_Vehicle_Base.BP_Vehicle_Base_C"
local VMGR = "/Game/BP/Vehicles/BP_VehicleManager.BP_VehicleManager_C"
local hookList, hooked, hookFails = nil, {}, {}
local function buildHooks()
    local h = {}
    for p, fn in pairs(chopHooks(K.chop)) do h[p] = fn end
    for _, fn in ipairs({ "InteractHolding", "StartBreeding", "Collect seeds", "OnDropStrain", "ClearStrain_Event", "ClearStrain_Event_0" }) do
        h[K.breed.hookClass .. ":" .. fn] = breedHook(fn)
    end
    h[GM_CLASS .. ":OnRemoveStrain"] = function(_, s)
        if MP.role == "host" then X.strainsDirty = true; return end
        local t
        pcall(function() t = readStrain(s:get()) end)
        if t then A.run("strain_remove", { s = t }) end
    end
    if not X.FULL then return h end
    h[TEMP_ADJ .. ":ChangePosition"] = tempHook
    h[TEMP_ADJ .. ":OnScrollHoldingItem"] = tempHook
    h[THERMO .. ":OnScrollHoldingItem"] = tempHook
    for _, fn in ipairs({ "AddBoxToPallet", "RemoveBoxFromPallet", "SendOnDelivery", "SetPaintColor", "SetOrderOnCar" }) do
        h[VEH .. ":" .. fn] = vehHook(fn)
    end
    h[VMGR .. ":SpawnNewCar"] = function(self, vcls, col)
        if MP.role == "host" then return end
        local cls, c
        pcall(function() cls = pathOf(vcls:get()) end)
        pcall(function() local x = col:get(); c = { r3(x.R), r3(x.G), r3(x.B), r3(x.A) } end)
        if not cls then return end
        -- the new car: the one of that class nobody knew yet
        local fn
        for _, a in ipairs(FindAllOf((cls:match("%.([%w_]+)$")) or "") or {}) do
            if valid(a) and not isDefault(a) and not vehKeys[addr(a)] then fn = fname(a) end
        end
        indexAt = -100
        A.run("veh_buy", { cls = cls, col = c, fn = fn })
    end
    h[GM_CLASS .. ":OnRemoveStrain"] = function(_, s)
        if MP.role == "host" then X.strainsDirty = true; return end
        local t
        pcall(function() t = readStrain(s:get()) end)
        if t then A.run("strain_remove", { s = t }) end
    end
    -- a single-user station (packaging table, computer, dealer board) held by another player: refused BEFORE the
    -- camera moves (X.viewTargetHook, defined with the stations below)
    h["/Game/BP/Player/DrugController.DrugController_C:OnSetNewViewTarget"] = function(...)
        if X.viewTargetHook then X.viewTargetHook(...) end
    end
    return h
end
local function ensureHooks()
    hookList = hookList or buildHooks()
    for path, fn in pairs(hookList) do
        if not hooked[path] then
            local cls = StaticFindObject((path:match("^(.-):")))
            if valid(cls) then
                local ok, err = pcall(RegisterHook, path, function(...)
                    if not active() or X.applying then return end
                    local ok2, e2 = pcall(fn, ...)
                    if not ok2 then count("hookErr"); log("hook %s: %s", path, tostring(e2)) end
                end)
                -- only a hook that registered counts; a failed one is retried (3 tries, then given up)
                if ok then hooked[path] = true
                else
                    hookFails[path] = (hookFails[path] or 0) + 1
                    if hookFails[path] >= 3 then hooked[path] = true end
                    log("hook %s failed (try %d): %s", path, hookFails[path], tostring(err))
                end
            end
        end
    end
end

----------------------------------------------------------------- loops
local function reset()
    index, indexAt = {}, -100
    chopPrev, breedPrev, tempPrev, vehPrev, vehKeys = {}, {}, {}, {}, {}
    sent, lastAuth, fixes, newBaggies, fixedAddr, dealSig, boxWait = {}, {}, {}, {}, {}, {}, {}
end
-- right before a map load: drop every handle into the old world (stale handles crash inside UE4SS)
pcall(function() require("DLT.ui").onWorldChange(function() reset() end) end)
local function snapshots()
    pcall(function()
        local gm = Core.gameManager()
        local it = gm and gm.HoldingItem
        if valid(it) then local d = describeItem(it); if d then X.held = d end end
    end)
    for kind, m in pairs(reindex()) do
        for key, a in pairs(m) do
            if valid(a) then
                if kind == "chop" then chopPrev[key] = readK("chop", a)
                elseif kind == "breed" then breedPrev[key] = readK("breed", a)
                elseif kind == "veh" then vehPrev[key] = readK("veh", a)
                elseif kind == "temp" then tempPrev[key] = readK("temp", a) end
            end
        end
    end
end

function X.onApplied(kind, key, a)
    local t = readK(kind, a)
    if kind == "chop" then chopPrev[key] = t
    elseif kind == "breed" then breedPrev[key] = t
    elseif kind == "veh" then vehPrev[key] = t
    elseif kind == "temp" then tempPrev[key] = t end
end

local lastGm, lastLv, tickN, fullAt, mushLogged = nil, nil, 0, -100, false
local baggieHooked = false
local function slowTick()
    if not active() then return end
    local gm = Core.gameManager()
    if not gm then return end
    local ga = addr(gm)
    if ga ~= lastGm then lastGm = ga; reset() end
    local lv = level()
    if lv ~= lastLv then lastLv = lv; reset() end
    ensureHooks()
    if not baggieHooked then
        baggieHooked = Core.onNew(BAGGIE_CLASS, function(o)
            local W = World and World._W
            newBaggies[#newBaggies + 1] = { o = o, t = now(), mirror = (W and W.applying) == true }
        end)
    end
    tickN = tickN + 1
    if (X.holdUntil or 0) < now() then
        local full = now() - fullAt > 10
        if full then fullAt = now() end
        streamAll(full)
    end
    if tickN % 2 == 0 then pcall(strainTick) end
    if X.FULL then
        pcall(boxTick)
        if tickN % 3 == 0 then pcall(dealTick) end
    end
    if not mushLogged and tickN % 30 == 5 then
        for _, cn in ipairs({ "BP_ShroomGrowPlot_C", "BP_Object_ShroomGrowBox_base_C", "Object_Drugstation_MushroomGrower_base_C" }) do
            local a = FindFirstOf(cn)
            if valid(a) and not isDefault(a) then mushLogged = true; log("NOTE: mushroom station %s present: not synced in this version", cn) end
        end
    end
end

----------------------------------------------------------------- single-user stations: packaging table, computer
-- Same model as hostonly.lua's dealer board: using a station = the player controller's view target is that station
-- (both call DrugController.OnSetNewViewTarget(self) on Interact; leaving = OnExitViewTarget). The lock (MP.lock,
-- host-owned, release on leave / 30 s idle) is per station: "chop:<netId>", "computer:<netId>".
local SOLO = {
    { prefix = "chop", msg = "Packaging table is currently occupied",
      classes = { BP_ChoppingTable_base_C = true, BP_ChoppingTable_Tier2_C = true, BP_ChoppingTable_Weed_C = true, BP_ChoppingTable_Weed_Tier2_C = true } },
    { prefix = "computer", msg = "Computer is currently occupied",
      classes = { Object_Computer_C = true, Object_Computer_Weed_C = true, Object_Computer_Mushrooms_C = true } },
}
local solo = { using = nil, toast = nil, n = { claims = 0, denied = 0 } }
X.solo = solo
local function soloTarget()
    local vt
    pcall(function() vt = Core.playerController():GetViewTarget() end)
    if not valid(vt) then return nil end
    local cn = clsName(vt)
    for _, d in ipairs(SOLO) do
        if d.classes[cn] then return d.prefix .. ":" .. tostring(keyOf(vt) or fname(vt)), d end
    end
    return nil
end
local function soloHideToast() if solo.toast then pcall(solo.toast.close); solo.toast = nil end end
local function soloDeny(d, name, why)
    solo.n.denied = solo.n.denied + 1
    solo.using = nil
    pcall(function() Core.playerController():OnExitViewTarget() end)
    soloHideToast()
    local okU, UIm = pcall(require, "DLT.ui")
    if okU and UIm.toast then solo.toast = UIm.toast("x", d.msg, 2.5) end
    log("solo: %s occupied (%s), closed here", name, tostring(why))
end
local function soloTick()
    local L = MP.lock
    if not (L and active()) then return end
    if solo.toast and (not solo.toast.valid or not solo.toast.valid()) then solo.toast = nil end
    local name, d = soloTarget()
    local u = solo.using
    if u and u.name ~= name then L.release(u.name); solo.using = nil; u = nil end
    if not name then return end
    local function denied(why) local n2 = soloTarget(); if n2 == name then soloDeny(d, name, why) end end
    if not u then
        if L.heldByOther(name) then soloDeny(d, name, "held by " .. tostring(L.isHeld(name))); return end
        solo.using = { name = name, beat = now() }
        solo.n.claims = solo.n.claims + 1
        L.claim(name, denied)
    else
        if L.heldByOther(name) and not (L.mine and L.mine[name]) then soloDeny(d, name, "taken over"); return end
        if now() - u.beat > 5 then u.beat = now(); L.claim(name, denied) end
    end
end

-- Pre-hook on DrugController.OnSetNewViewTarget (what every station's Interact calls first): when the station is held
-- by another player, the call is turned into "view target = me, blend 0", so the camera never starts its zoom; then
-- OnExitViewTarget (next frame, after the station's Interact has finished) undoes its input/cursor/widget changes,
-- and the centred "currently occupied" toast shows. Spam-clicking repeats exactly that: no camera movement.
local function lockFor(vt)
    if not valid(vt) then return nil end
    local cn = clsName(vt)
    if cn == "BP_DealingTable_C" then return "dealerboard", "Dealer board is currently occupied" end
    for _, d in ipairs(SOLO) do
        if d.classes[cn] then return d.prefix .. ":" .. tostring(keyOf(vt) or fname(vt)), d.msg end
    end
    return nil
end
solo.blocked = 0
function X.viewTargetHook(_, newVT, blend, player)
    local L = MP.lock
    if not L then return end
    local vt = newVT:get()
    local name, msg = lockFor(vt)
    if not (name and L.heldByOther(name)) then return end
    local me
    pcall(function() me = player:get() end)
    if not valid(me) then me = Core.gameManager() end
    if not valid(me) then return end
    local okS = pcall(function() newVT:set(me) end)
    pcall(function() blend:set(0.0) end)
    solo.blocked = solo.blocked + 1
    local now0 = now()
    local first = not solo.lastBlock or now0 - solo.lastBlock > 2
    solo.lastBlock = now0
    if first then log("solo: %s held by %s, interaction refused before the camera moved (%s)", name, tostring(L.isHeld(name)), okS and "redirected" or "redirect FAILED") end
    local gen = Core.worldGen
    ExecuteInGameThread(function()
        if Core.worldGen ~= gen then return end
        pcall(function() Core.playerController():OnExitViewTarget() end)
        if not (solo.toast and solo.toast.valid and solo.toast.valid()) then
            local okU, UIm = pcall(require, "DLT.ui")
            if okU and UIm.toast then solo.toast = UIm.toast("x", msg, 2.5) end
        end
    end)
end

----------------------------------------------------------------- dev commands (dlt_x ...)
local function nearest(kind)
    local gm, best, bd = Core.gameManager(), nil, nil
    for _, a in pairs(reindex(true)[kind] or {}) do
        local d = dist2(a, gm)
        if valid(a) and (not bd or d < bd) then best, bd = a, d end
    end
    return best
end
local function spawnObject(path)
    local cls = resolve(path)
    local gm, gps = Core.gameManager(), Core.gameplayStatics()
    local l, f = gm:K2_GetActorLocation(), gm:GetActorForwardVector()
    local xf = mkXf({ X = l.X + f.X * 250, Y = l.Y + f.Y * 250, Z = l.Z - 90 })
    local a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 2)
    gps:FinishSpawningActor(a, xf, 2)
    pcall(function() a:PlaceObject() end)
    indexAt = -100
    return a
end
local DRIED = "/Game/BP/Drugs/Weed/Drying/BP_Item_DriedWeed.BP_Item_DriedWeed_C"
local BOX1 = "/Game/BP/Drugs/Item_1gBaggieBox.Item_1gBaggieBox_C"
local function firstStrains()
    local l = readStrains()
    return l[1], l[2] or l[1]
end
local function countChop()
    local a = nearest("chop")
    if not a then log("COUNT no chopping table"); return end
    local t = readChop(a)
    local rows = {}
    local total = 0
    for _, k in ipairs(t.o) do rows[#rows + 1] = k .. "=" .. t.e[k]; total = total + t.e[k] end
    local near, nearEmpty = 0, 0
    for _, b in ipairs(FindAllOf("Item_1gBaggie_C") or {}) do
        if valid(b) and not isDefault(b) and dist2(b, a) < 800 * 800 then
            local hid = false
            pcall(function() hid = b:IsHidden() == true end)
            pcall(function() if b["IspickedUp?"] == true then hid = true end end)
            pcall(function() if b:IsActorBeingDestroyed() then hid = true end end)
            if not hid then near = near + 1; nearEmpty = tostring(nearEmpty) .. " " .. tostring(fname(b)) end
        end
    end
    local hot = 0
    local st = St()
    if st and st.hotbarItems then for _, o in pairs(st.hotbarItems()) do if clsName(o) == "Item_1gBaggie_C" then hot = hot + 1 end end end
    log("COUNT table=%s rows[%s] total=%d box=%d baggiesNearTable=%d baggiesInHotbar=%d", tostring(keyOf(a)),
        table.concat(rows, " "), total, t.b, near, hot)
    log("COUNT baggies:%s", tostring(nearEmpty):sub(2))
end
local commands = {
    chopspawn = function() local a = spawnObject("/Game/BP/Drugs/Weed/BP_ChoppingTable_Weed.BP_ChoppingTable_Weed_C"); log("spawned chopping table %s", tostring(fname(a))) end,
    breedspawn = function() local a = spawnObject(K.breed.hookClass); log("spawned breeding table %s", tostring(fname(a))) end,
    chopfill = function(p)
        local a = nearest("chop")
        local s = firstStrains()
        local it = spawnItem({ c = DRIED, st = s }, X.playerDropLoc(), false, tonumber(p[2]) or 20)
        X.held = describeItem(it)
        chopPrev[keyOf(a)] = readChop(a)
        callVariants(a, "InteractHolding", { { it, {}, {} }, { it, {} } })
        log("chopfill: %s", Core.json.encode(readChop(a)))
    end,
    chopbox = function(p)
        local a = nearest("chop")
        local box = spawnItem({ c = BOX1 }, X.playerDropLoc(), false, tonumber(p[2]) or 10)
        callVariants(a, "AddBaggieBoxToTable", { { box } })
        log("chopbox: box=%s amount=%s", tostring(fname(box)), tostring(valid(box) and box.Amount))
    end,
    bag = function(p)
        local n, i = tonumber(p[2]) or 1, 0
        local function one()
            i = i + 1
            local a = nearest("chop")
            if not a then return end
            local rows = chopRows(a)
            local r
            for _, x in ipairs(rows) do if x.n > 0 then r = x end end
            if r then callVariants(a, "BagUpDrug", { { a.TableInventory[r.i], false }, { a.TableInventory[r.i], false, {}, {} } }) end
            if i < n then ExecuteWithDelay(80, function() ExecuteInGameThread(one) end) end
        end
        one()
    end,
    chopset = function(p)
        local a = nearest("chop")
        local rows = chopRows(a)
        X.holdUntil = now() + (tonumber(p[3]) or 0)
        if rows[1] then X.applying = true; setRow(a, rows[1].k, tonumber(p[2]) or 0); X.applying = false end
        chopPrev[keyOf(a)] = readChop(a)
        log("chopset: %s (stream held %ss)", Core.json.encode(readChop(a)), tostring(p[3] or 0))
    end,
    count = countChop,
    -- dlt_x use chop|computer : open the station the way its Interact does (view target); dlt_x exit : leave it
    use = function(p)
        local a
        if p[2] == "computer" then
            for _, cn in ipairs({ "Object_Computer_C", "Object_Computer_Weed_C", "Object_Computer_Mushrooms_C" }) do
                for _, x in ipairs(FindAllOf(cn) or {}) do if not a and valid(x) and not isDefault(x) then a = x end end
            end
        else a = nearest("chop") end
        if not a then log("use: no %s here", tostring(p[2])); return end
        local pc = Core.playerController()
        -- DrugController.OnSetNewViewTarget(New viewtarget, Blend time, Player, Lock?, SetOnDevice?)
        local ok = callVariants(pc, "OnSetNewViewTarget", { { a, 0.5, Core.gameManager(), false, false } })
        if not ok then pcall(function() pc:SetViewTargetWithBlend(a, 0.3, 0, 0, false) end) end
        log("use %s: %s view target now %s", tostring(p[2]), tostring(fname(a)), tostring(fname(pc:GetViewTarget())))
    end,
    exit = function() pcall(function() Core.playerController():OnExitViewTarget() end) end,
    vehspawn = function(p)
        local mgr = FindFirstOf("BP_VehicleManager_C")
        if not valid(mgr) then log("vehspawn: no vehicle manager here"); return end
        local cls = resolve("/Game/BP/Vehicles/BP_Vehicle_" .. (p[2] or "Van") .. ".BP_Vehicle_" .. (p[2] or "Van") .. "_C")
        local col = { R = 0.8, G = 0.1, B = 0.1, A = 1 }
        local ok = callVariants(mgr, "SpawnNewCar", { { cls, col, false }, { cls, col, {} }, { cls, col } })
        indexAt = -100
        log("vehspawn: %s ok=%s", tostring(p[2] or "Van"), tostring(ok))
    end,
    sboxspawn = function()
        local b = spawnItem({ c = "/Game/BP/Drugs/Smuggling/Item_SmugglingBox.Item_SmugglingBox_C" }, X.playerDropLoc(), false, 1)
        if not valid(b) then log("sboxspawn failed"); return end
        local s = firstStrains()
        fillBox(b, { n = s and s.n or "Green Haze", a = 5, v = 50, id = s and s.g or "x", t = 1, cat = 1 })
        log("sboxspawn: %s %s", tostring(fname(b)), Core.json.encode(readBoxContents(b)))
    end,
    vehload = function()
        local car = nearest("veh")
        local gm, box, bd = Core.gameManager(), nil, nil
        for _, b in ipairs(FindAllOf("Item_SmugglingBox_C") or {}) do
            if alive(b) and not isDefault(b) then local d = dist2(b, gm); if not bd or d < bd then box, bd = b, d end end
        end
        if not (car and box) then log("vehload: car=%s box=%s", tostring(car ~= nil), tostring(box ~= nil)); return end
        vehPrev[vehKey(car)] = readVeh(car)
        callVariants(car, "AddBoxToPallet", { { box, false }, { box, {} }, { box } })
        log("vehload: %s -> %s", tostring(fname(box)), tostring(vehKey(car)))
    end,
    vstat = function()
        for key, a in pairs(reindex(true).veh or {}) do log("VEH %s %s", key, Core.json.encode(readVeh(a))) end
        for _, b in ipairs(FindAllOf("Item_SmugglingBox_C") or {}) do
            if alive(b) and not isDefault(b) then log("SBOX %s id=%s %s", tostring(fname(b)), tostring(itemId(b)), Core.json.encode(readBoxContents(b))) end
        end
    end,
    lockstat = function()
        local L = MP.lock
        local parts = {}
        for k, v in pairs(L and L.state or {}) do parts[#parts + 1] = k .. "=" .. tostring(v) .. (L.mine[k] and "(mine)" or "") end
        log("SOLO using=%s claims=%d denied=%d blocked=%d toast=%s locks{%s}", tostring(solo.using and solo.using.name), solo.n.claims,
            solo.n.denied, solo.blocked or 0, tostring(solo.toast ~= nil), table.concat(parts, " "))
    end,
    -- dlt_x camcheck : where the camera is and what it looks through (no camera move = same numbers)
    camcheck = function()
        local pc = Core.playerController()
        local loc, vt = nil, nil
        pcall(function() local l = pc.PlayerCameraManager:GetCameraLocation(); loc = string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) end)
        pcall(function() vt = fname(pc:GetViewTarget()) end)
        log("CAM loc=%s viewTarget=%s", tostring(loc), tostring(vt))
    end,
    breedstart = function()
        local a = nearest("breed")
        local s1, s2 = firstStrains()
        pcall(function() a:AddSeed(makeStrain(s1)) end)
        pcall(function() a:AddSeed(makeStrain(s2)) end)
        pcall(function() a.Parent1 = makeStrain(s1); a.Parent2 = makeStrain(s2) end)
        breedPrev[keyOf(a)] = readBreed(a)
        callVariants(a, "StartBreeding", { { makeStrain(s1) } })
        log("breedstart: %s", Core.json.encode({ bs = a.BreedingSeedState, oc = readStrain(a.OutcomeStrain) }))
    end,
    breeddone = function()
        local a = nearest("breed")
        local gm = Core.gameManager()
        if TS() then TS().setDateTime(a, "DueDate", TS().ticksOf(gm.TimeOfDay) - 10000000) end
        log("breeddone: due set to now")
    end,
    collect = function()
        local a = nearest("breed")
        breedPrev[keyOf(a)] = readBreed(a)
        callVariants(a, "Collect seeds", { {} })
        log("collect: state now %s", tostring(a.BreedingSeedState))
    end,
    strains = function()
        local names = {}
        for _, t in ipairs(readStrains()) do names[#names + 1] = (t.n or "?") .. "#" .. tostring(t.q) end
        log("STRAINS %d: %s", #names, table.concat(names, ", "))
    end,
}
local function dump()
    local parts = {}
    for k, v in pairs(stats) do parts[#parts + 1] = k .. "=" .. tostring(v) end
    table.sort(parts)
    log("extras: level=%s auth=%s stats: %s", level(), tostring(isAuth(level())), table.concat(parts, " "))
    for kind, m in pairs(reindex(true)) do
        for key, a in pairs(m) do
            local s = Core.json.encode(readK(kind, a) or {})
            if #s > 700 then s = s:sub(1, 700) .. "..." end
            log("  %s %s %s", kind, key, s)
        end
    end
end

----------------------------------------------------------------- module interface
function X.init(mp, settings)
    MP, S = mp, settings
    -- kill switch first: with it on, no actions, handlers or loops exist (nothing half-active)
    if Core.readFile(Core.DATA .. "extras_off.txt") then log("disabled by DLT_Data/extras_off.txt"); return end
    A = MP.action
    if not A then
        local ok, a = pcall(require, "actions")
        if ok and type(a) == "table" then A = a; if not MP.action and a.init then a.init(MP) end end
    end
    if not A then log("MP.action missing: extras disabled"); return end
    local okW, w = pcall(require, "world")
    if okW and type(w) == "table" then World = w end
    MP.extras = X
    defineChop(); defineBreed(); defineStrains()
    -- temp / deal / sbox / veh: on (DLT_Data/extras_lite.txt switches them off)
    X.FULL = Core.readFile(Core.DATA .. "extras_lite.txt") == nil
    if X.FULL then defineSet(); defineVeh() else K.temp = nil; K.veh = nil end
    MP.on("xs", onStream)
    MP.on("xw", function(_, m) takeStrainList(m.l) end)
    MP.on("xb", onBox)
    RegisterConsoleCommandGlobalHandler("dlt_x", function(_, p)
        ExecuteInGameThread(function()
            local f = commands[p[1] or ""]
            local ok, err = pcall(f or dump, p)
            if not ok then log("dlt_x %s error: %s", tostring(p[1]), tostring(err)) end
        end)
        return true
    end)
    LoopInGameThreadWithDelay(1000, MP.guard("extras", slowTick))
    LoopInGameThreadWithDelay(200, MP.guard("extras solo", function()
        if not active() or lastGm == nil then return end
        pcall(snapshots)
        pcall(runFixes)
        soloTick()
    end))
    log("extras ready (chop, breed, strains, temp, deal, sbox, veh)")
end
function X.onSessionStart() reset(); X.hostStrains = nil; X.knownHost, X.sentAdd = {}, {}; strainAt = -100 end
function X.onSessionEnd() reset() end
function X.onLevelLoaded() reset() end
function X.onJoinerReady() fullAt = -100; strainAt = -100; strainSig = nil end

return X
