-- world.lua - shared-world sync for DLT_Multiplayer (loaded by main.lua through MP modules).
--
-- Model (host = master copy of every property):
--  * Every property is its own persistent world (OpenLevel, e.g. Level_Area_1_Weed_1); downtown is streamed into it.
--    Players may be in different properties at the same time.
--  * Level authority: the host owns a level while it is in it; otherwise the first player who entered it owns it.
--    Only the authority executes changes; everyone else sends requests to it (all traffic goes through the host).
--  * The host keeps a JSON snapshot per level ({objects, world items} with transforms and container slots) that it
--    updates from every op, so the next visitor (host included) is reconciled to the latest state.
--  * Identity: an actor's netId is its FName in the master save (EasyMultiSave restores names). New things get the
--    authority's FName (host) or "j<tag>:<FName>" (joiner authority); requests use temporary ids "t<tag>:<FName>".
--  * Items held by a player stay local (own inventory). Items in the level are shared wherever they are: on the
--    floor, in a shelf section ({sh = shelf netId, si = section index}) or attached to a placed object ({pa = netId}).
--
-- ONE ACTION PIPELINE. Every world interaction is an action kind (Act.define / Act.run below), shaped like the net
-- agent's MP.action API so switching over is a few lines:
--    authority(args)          -> the level owner
--    predict(args, actor)     -> requester bookkeeping (the game already did the action locally)
--    commit(args, actor)      -> authority's own action: returns the op to broadcast
--    validate(op)             -> authority, for a request from another player: ok, reason
--    apply(op)                -> authority executes the request: returns the op to broadcast, or nil, reason
--    broadcast(op)            -> everyone else in the level mirrors the op
--    rollback(args, why, a)   -> requester, when the authority refused (or never answered)
--  Kinds: place, move (also rotate), del (sell / delete with X / box up), drop (item to the floor), put (item into
--  a shelf section or onto an object), pmove (an item changes place: shelf->shelf, shelf->floor, settling after a
--  drop), take (item from the floor/shelf/object into a player's hands), door (door open/close).
--  Ordering: one reliable ordered stream per authority (all through the host); every op carries an entity version,
--  stale ops are ignored. Requests carry an id (rq): the authority executes each rq once; the requester resends
--  every 3 s and gives up (rollback) after 4 tries; if the requester became the authority meanwhile it commits itself.
--  Events, not polling: the game's place/drop/pickup/shelf/door functions are hooked and trigger an immediate
--  check (33 ms loop). The 600 ms diff is only a safety net.
--  * Nothing here touches money; purchases/sales stay on main.lua's AddMoney/SpendMoney forwarding.
local Core = require("DLT.core")
local UI = require("DLT.ui")
local log = Core.logger("DLT_MP.world")

local World = {}
local MP, S

----------------------------------------------------------------- tunables
local SCAN_MS = 300          -- level tick
local SAFETY_EVERY = 5       -- ticks between safety-net diffs (~1.5 s; was 0.6 s: each is two walks over every object
                             -- in the game, 5-13 ms - hooks catch takes/drops/moves at once, this only backs them up)
local FAST_MS = 33           -- event processing (hook kicks, watches, request timeouts)
local READY_TICKS = 4        -- ticks to wait after a level appears (and EMS must be done loading: savingOrLoading)
local K = { FRESH_S = 0.4, REST_V = 3, REST_MAX_S = 8, CORRECT_CM = 3 } -- explained below
-- K.FRESH_S = 0.4          -- a new item (bought, spawned by the game) is shared once it lived this long on the floor
-- K.REST_V = 3             -- cm/s: a dropped item slower than this (twice in a row) has come to rest
-- K.REST_MAX_S = 8         -- follow a falling item at most this long, then send where it is
-- K.CORRECT_CM = 3         -- receiver: a resting item off by more than this is eased to the owner's spot
local PICKUP_SETTLE = 2      -- safety diffs a new floor item WITHOUT a drop event must stay put before it is shared
local OBJ_SETTLE = 3         -- safety diffs a new object WITHOUT a place event must stay put (and not moving)
local PUSH_EVERY = 100       -- ticks between joiner-owner pushes (~30 s)
local WATCH_S = 1.2          -- after a drop/place: follow the actor's transform this long
local REQ_RETRY_S, REQ_TRIES = 3, 4
local POS_EPS, ROT_EPS = 1.0, 0.5

----------------------------------------------------------------- state
local W = {
    lvl = nil, ticks = 0, ready = false, synced = false,
    reg = {},        -- [id] = { a=actor, addr, kind="o"|"p"|"d", c=classPath, x=xf, lk=locKey, s=loc table }
    byAddr = {},     -- [address] = id
    owners = {},     -- [lvl] = peer (everyone keeps a copy from w_owner)
    pending = {},    -- [addr] = safety diffs seen (new floor items settling)
    pendObj = {},    -- [addr] = safety diffs seen (new objects settling)
    taking = {},     -- [id] = actor (my takes awaiting the authority's answer)
    alias = {},      -- authority: [tmpId] = id
    pend = {},       -- requester: [rq] = { args, a, t, tries }
    doneReq = {},    -- authority: [rq] = true
    ver = {},        -- [id] = last op version seen
    watch = {},      -- [id] = { untilT, nextT }
    doors = {},      -- [id] = open?
    recentDel = {},  -- [id] = { by, t } objects sold/deleted lately (sale race arbitration)
    trash = {},      -- [trashId] = who cleaned it ("save" = already cleaned when the level loaded)
    trashA = {},     -- [trashId] = actor (this world only)
    applying = false,
    -- host only
    where = {}, order = {}, seq = 0,
    snaps = {},      -- [lvl] = { o = {...}, p = {...}, d = {...}, src = peer, dirty = bool }
    waiters = {}, handover = nil,
}
World._W = W
local boundFns = {}
local EV = { kickAt = {}, dropped = {}, placed = {}, fresh = {}, lastPrune = 0 }
local stats = { ops = 0, reqs = 0, denied = 0, retries = 0, rollbacks = 0 }

----------------------------------------------------------------- helpers
local function isHost() return MP and MP.role == "host" end
local function inSession() return MP and MP.role ~= nil and MP.net ~= nil end
local function tag() return tostring(MP.me or "x"):sub(-6) end
local function valid(a) return type(a) == "userdata" and Core.valid(a) end
local function addr(a) local ok, v = pcall(function() return a:GetAddress() end); return ok and v or tostring(a) end
local function fname(a) local s = "?"; pcall(function() s = a:GetFName():ToString() end); return s end
local function now() return os.clock() end
local KML
-- wall clock in ms (same clock for every game on this PC: latency measurements in the test logs)
local function wallMs()
    local v = 0
    pcall(function()
        KML = Core.kml()
        v = math.floor(KML:UtcNow().Ticks / 10000)
    end)
    return v
end
local function St()
    local s = (MP and MP.stations) or package.loaded["stations"]
    return type(s) == "table" and s or nil
end

local function classPath(obj)
    local s
    pcall(function() s = obj:GetFullName() end)
    if not s then return nil end
    return s:match("^%S+%s+(.+)$") or s
end
-- cached per world by Core.find
local function resolveClass(path) return Core.load(path) end

local function myLevel()
    local a = ""
    if MP and MP.myArea then pcall(function() a = MP.myArea() end) end
    if a == "" then pcall(function() a = Core.gameplayStatics():GetCurrentLevelName(Core.playerController(), true):ToString() end) end
    return a
end

-- "/Game/Maps/Level_Area_1_Weed_1.Level_Area_1_Weed_1:PersistentLevel.X" -> "Level_Area_1_Weed_1"
local function levelOf(a)
    local s
    pcall(function() s = a:GetFullName():match("%.([%w_]+):PersistentLevel") end)
    return s
end

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end
local function readXf(a)
    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
    local x = { r1(l.X), r1(l.Y), r1(l.Z), r1(r.Pitch), r1(r.Yaw), r1(r.Roll) }
    pcall(function()
        local s = a:GetActorScale3D()
        if math.abs(s.X - 1) > 1e-3 or math.abs(s.Y - 1) > 1e-3 or math.abs(s.Z - 1) > 1e-3 then
            x[7], x[8], x[9] = r1(s.X * 100) / 100, r1(s.Y * 100) / 100, r1(s.Z * 100) / 100
        end
    end)
    return x
end
local function angDiff(a, b) local d = (a - b) % 360; if d > 180 then d = 360 - d end; return d end
local function xfDiffers(a, b)
    if not (a and b) then return true end
    for i = 1, 3 do if math.abs(a[i] - b[i]) > POS_EPS then return true end end
    for i = 4, 6 do if angDiff(a[i], b[i]) > ROT_EPS then return true end end
    return false
end
local function quat(p, y, r)
    local h = math.pi / 360
    local sp, cp = math.sin(p * h), math.cos(p * h)
    local sy, cy = math.sin(y * h), math.cos(y * h)
    local sr, cr = math.sin(r * h), math.cos(r * h)
    return { X = cr * sp * sy - sr * cp * cy, Y = -cr * sp * cy - sr * cp * sy,
             Z = cr * cp * sy - sr * sp * cy, W = cr * cp * cy + sr * sp * sy }
end
local function toTransform(x)
    return { Rotation = quat(x[4], x[5], x[6]), Translation = { X = x[1], Y = x[2], Z = x[3] },
             Scale3D = { X = x[7] or 1, Y = x[8] or 1, Z = x[9] or 1 } }
end
local function applyXf(a, x)
    a:K2_SetActorLocationAndRotation({ X = x[1], Y = x[2], Z = x[3] }, { Pitch = x[4], Yaw = x[5], Roll = x[6] }, false, {}, true)
    if x[7] then pcall(function() a:SetActorScale3D({ X = x[7], Y = x[8], Z = x[9] }) end) end
end
local function countKeys(t) local n = 0 for _ in pairs(t or {}) do n = n + 1 end return n end

-- Physics replay of drops: the owner sends where the item left the hand and how fast it went (linear cm/s, angular
-- deg/s, collision profile); everyone else lets the game's own physics drop it from there, and only a final "at
-- rest" transform follows (eased in when it is off by more than K.CORRECT_CM).
local X = {} -- helpers in do-blocks (the main chunk is at Lua's 200-locals limit)
do
local NONE_NAME
local function noneName() NONE_NAME = NONE_NAME or FName("None"); return NONE_NAME end
local function bodyOf(a)
    local sm
    pcall(function() local c = a.StaticMesh; if c and c:IsValid() then sm = c end end)
    if not sm then pcall(function() local c = a:K2_GetRootComponent(); if c and c:IsValid() then sm = c end end) end
    return sm
end
local function r2(v) return math.floor((tonumber(v) or 0) * 10 + 0.5) / 10 end
local function readVel(a)
    local sm = bodyOf(a)
    if not sm then return nil end
    local v
    pcall(function()
        local simulating = sm:IsSimulatingPhysics(noneName())
        if not simulating then return end
        local l = sm:GetPhysicsLinearVelocity(noneName())
        local w = sm:GetPhysicsAngularVelocityInDegrees(noneName())
        v = { r2(l.X), r2(l.Y), r2(l.Z), r2(w.X), r2(w.Y), r2(w.Z) }
        local okP, pf = pcall(function() return sm:GetCollisionProfileName():ToString() end)
        if okP and type(pf) == "string" and pf ~= "" and pf ~= "None" then v.pf = pf end
    end)
    return v
end
local function speedOf(a)
    local s
    pcall(function()
        local sm = bodyOf(a)
        if not (sm and sm:IsSimulatingPhysics(noneName())) then s = 0; return end
        local l = sm:GetPhysicsLinearVelocity(noneName())
        s = math.sqrt(l.X * l.X + l.Y * l.Y + l.Z * l.Z)
    end)
    return s or 0
end
-- receiver: start the item falling like the owner's did
local function replayFall(a, v)
    if type(v) ~= "table" then return false end
    -- {vx,vy,vz,wx,wy,wz, pf=...} is a mixed table: on the wire its numbers arrive under "1".."6"
    for i = 1, 6 do if v[i] == nil then v[i] = tonumber(v[tostring(i)]) end end
    for i = 1, 6 do local n = v[i]; if type(n) ~= "number" or n ~= n or math.abs(n) > 1e5 then return false end end
    local sm = bodyOf(a)
    if not sm then return false end
    local ok = pcall(function()
        if type(v.pf) == "string" then pcall(function() sm:SetCollisionProfileName(FName(v.pf), true) end) end
        sm:SetSimulatePhysics(true)
        sm:SetAllPhysicsLinearVelocity({ X = v[1], Y = v[2], Z = v[3] }, false)
        pcall(function() sm:SetAllPhysicsAngularVelocityInDegrees({ X = v[4], Y = v[5], Z = v[6] }, false) end)
        sm:WakeAllRigidBodies()
    end)
    return ok
end
-- receiver: ease a resting item to the owner's final transform (a few frames, not a jump)
local EASE = {}
local function posDiff(a, b)
    if not (a and b) then return math.huge end
    return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 + (a[3] - b[3]) ^ 2)
end
local function easeTo(e, x, why)
    if not valid(e.a) then return end
    local cur
    pcall(function() cur = readXf(e.a) end)
    local d = posDiff(cur, x)
    local rot = 0
    if cur then for i = 4, 6 do rot = math.max(rot, angDiff(cur[i], x[i])) end end
    e.x = x
    if d <= K.CORRECT_CM and rot <= 3 then
        log("rest %s: %.1f cm / %.1f deg from the owner's spot, left as it fell (%s)", tostring(e.id or "?"), d, rot, why or "")
        return
    end
    log("rest %s: %.1f cm / %.1f deg off, easing to the owner's spot (%s)", tostring(e.id or "?"), d, rot, why or "")
    if d > 300 then pcall(function() applyXf(e.a, x) end); return end
    EASE[e.addr] = { e = e, from = cur, to = x, t0 = os.clock(), dur = 0.25 }
end
local function easeFrame()
    local t = os.clock()
    for ad, z in pairs(EASE) do
        local a = z.e.a
        if not valid(a) or z.e.gone then EASE[ad] = nil
        else
            local k = math.min(1, (t - z.t0) / z.dur)
            k = k * k * (3 - 2 * k)
            local f, x = z.from, z.to
            local function ang(p, q) local d = ((q - p + 540) % 360) - 180; return p + d * k end
            pcall(function()
                a:K2_SetActorLocationAndRotation({ X = f[1] + (x[1] - f[1]) * k, Y = f[2] + (x[2] - f[2]) * k, Z = f[3] + (x[3] - f[3]) * k },
                    { Pitch = ang(f[4], x[4]), Yaw = ang(f[5], x[5]), Roll = ang(f[6], x[6]) }, false, {}, true)
            end)
            if k >= 1 then
                EASE[ad] = nil
                pcall(function()
                    local sm = bodyOf(a)
                    if sm then sm:SetAllPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false); sm:SetAllPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false) end
                end)
            end
        end
    end
end

    X.readVel = readVel
    X.speedOf = speedOf
    X.replayFall = replayFall
    X.easeTo = easeTo
    X.easeFrame = easeFrame
    X.EASE = EASE
end

----------------------------------------------------------------- actors in the current level
local function isChild(a)
    local child = false
    pcall(function() local p = a:GetParentActor(); child = p ~= nil and p:IsValid() end)
    if not child and fname(a):find("^ChildActor_") then child = true end
    return child
end
local function isMoving(a)
    local m = false
    pcall(function() m = a["IsMoving?"] == true end)
    return m
end
-- Items in my hands or hotbar (HoldingItem + HotbarSlots soft refs), rebuilt per check. These are never
-- world objects: they belong to the player and travel with him.
local HOTBAR_ACTORS = "Actors_4_55AAC2234773BCDFF49A6EA44BB324A6"
local mine = {}
local function refreshMine()
    local out, gm = {}, Core.gameManager()
    if gm then
        pcall(function() local h = gm.HoldingItem; if h and h:IsValid() then out[addr(h)] = true end end)
        local ksl = Core.ksl and Core.ksl() or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        pcall(function()
            Core.forEach(gm.HotbarSlots, function(_, elem)
                pcall(function()
                    Core.forEach(elem:get()[HOTBAR_ACTORS], function(_, sp)
                        local o = ksl:Conv_SoftObjectReferenceToObject(sp:get())
                        if o and o:IsValid() then out[addr(o)] = true end
                    end)
                end)
            end)
        end)
    end
    mine = out
end
local function parentActor(a)
    local p
    pcall(function() local x = a:GetAttachParentActor(); if x and x:IsValid() then p = x end end)
    return p
end
local function parentIs(p, pat)
    local n = ""
    pcall(function() n = p:GetClass():GetFName():ToString() end)
    return n:find(pat) ~= nil
end
-- Held by a player (me; a joiner's puppet never holds real actors) or a worker: picked up, in my hotbar, or attached to a pawn.
local function isHeld(a)
    if mine[addr(a)] then return true end
    local p = parentActor(a)
    -- the shelf UI's shift+click put leaves IspickedUp? = true on the shelved item (measured): a shelf wins
    if p and parentIs(p, "ShelfStorageSection") then return false end
    local held = false
    pcall(function() if a["IspickedUp?"] == true then held = true end end)
    if held then return true end
    if p and (parentIs(p, "GameManager") or parentIs(p, "Playercharacter") or parentIs(p, "Worker")) then return true end
    return false
end

local deadAddr = {} -- actors we destroyed: UE4SS still reports them valid (at 0,0,0) until GC
local function isGhost(a)
    local t = deadAddr[addr(a)]
    if t and now() - t < 15 then return true end
    local g = false
    pcall(function() if a:IsActorBeingDestroyed() then g = true end end)
    -- the game's hotbar icon copies and destroyed-but-not-collected actors sit at the exact world origin
    pcall(function() local l = a:K2_GetActorLocation(); if math.abs(l.X) < 1 and math.abs(l.Y) < 1 and math.abs(l.Z) < 1 then g = true end end)
    return g
end

----------------------------------------------------------------- where an item is (location model)
-- Shelf section -> its shelf actor and its index in the shelf's StorageSections (same on every machine).
local function sectionKey(sec)
    local shelf
    pcall(function() local p = sec:GetParentActor(); if p and p:IsValid() then shelf = p end end)
    if not shelf then shelf = parentActor(sec) end
    if not shelf then return nil end
    local si, sc
    local sa = addr(sec)
    pcall(function()
        Core.forEach(shelf.StorageSections, function(i, el)
            if not si then local s = el:get(); if s and s:IsValid() and addr(s) == sa then si = i end end
        end)
    end)
    pcall(function() local c = sec:GetParentComponent(); if c and c:IsValid() then sc = c:GetFName():ToString() end end)
    return shelf, si, sc
end
local function sectionOf(shelf, si, sc)
    local sec
    if si then
        pcall(function()
            Core.forEach(shelf.StorageSections, function(i, el)
                if i == si and not sec then local s = el:get(); if s and s:IsValid() then sec = s end end
            end)
        end)
    end
    if not sec and sc then
        pcall(function() local c = shelf[sc]; if c and c:IsValid() then local ch = c.ChildActor; if ch and ch:IsValid() then sec = ch end end end)
    end
    return sec
end
local function sectionOfItem(a)
    local p = parentActor(a)
    if p and parentIs(p, "ShelfStorageSection") then return p end
    local s
    pcall(function() if a["OnShelf?"] == true then local x = a.ShelfSection; if x and x:IsValid() then s = x end end end)
    return s
end

-- "held" | "ghost" | "unknown" | "floor" | { sh = shelfId, si = index, sc = component } | { pa = objectId }
local function locOf(a)
    if isHeld(a) then return "held" end
    if isGhost(a) then return "ghost" end
    local p = parentActor(a)
    if p then
        if parentIs(p, "ShelfStorageSection") then
            local shelf, si, sc = sectionKey(p)
            local sid = shelf and W.byAddr[addr(shelf)]
            if sid then return { sh = sid, si = si, sc = sc } end
            return "unknown"
        end
        local pid = W.byAddr[addr(p)]
        if not pid then pcall(function() local pp = p:GetParentActor(); if pp and pp:IsValid() then pid = W.byAddr[addr(pp)] end end) end
        if pid and W.reg[pid] and W.reg[pid].kind == "o" then return { pa = pid } end
        return "unknown"
    end
    local hidden = false
    pcall(function() if a.bHidden == true or a.bHidden == 1 then hidden = true end end)
    if hidden then return "unknown" end
    return "floor"
end
local function locKey(L)
    if L == "floor" or L == nil then return "f" end
    if type(L) == "table" then
        if L.sh then return "s:" .. L.sh .. ":" .. tostring(L.si or L.sc) end
        if L.pa then return "a:" .. L.pa end
    end
    return tostring(L)
end
local function inWorld(L) return L == "floor" or type(L) == "table" end

local function scanObjects(lvl)
    local out = {}
    for _, a in ipairs(FindAllOf("Object_base_C") or {}) do
        if valid(a) and levelOf(a) == lvl and not isChild(a) then out[#out + 1] = a end
    end
    return out
end
local function scanPickups(lvl)
    local out = {}
    local parked = {}
    for _, p in pairs(W.parked or {}) do if p.a then parked[addr(p.a)] = true end end
    for ad, t in pairs(X.deadDonor or {}) do if now() - t < 10 then parked[ad] = true else X.deadDonor[ad] = nil end end
    for _, a in ipairs(FindAllOf("PickupItem_Base_C") or {}) do
        if valid(a) and not parked[addr(a)] and levelOf(a) == lvl then out[#out + 1] = a end
    end
    return out
end
-- Doors: level-placed actors with save names, the same on every machine. Doors of the property and of downtown
-- (streamed into the same world) are both shared with the players of this level; id = "door:<level>/<FName>".
local DOOR_CLASSES = { BP_Door_C = "IsOpen", GarageDoor_C = "Open?", BP_GarageDoor_Locked_C = "Open?" }
local function doorOpen(a, prop) local o = false; pcall(function() o = a[prop] == true end); return o end
local function doorId(a) return "door:" .. tostring(levelOf(a)) .. "/" .. fname(a) end
local function scanDoors()
    local out = {}
    for cls, prop in pairs(DOOR_CLASSES) do
        for _, a in ipairs(FindAllOf(cls) or {}) do
            if valid(a) and levelOf(a) and not fname(a):find("^Default__") then out[#out + 1] = { a = a, prop = prop } end
        end
    end
    return out
end

----------------------------------------------------------------- registry
local function fireBound(id, a)
    for _, fn in ipairs(boundFns) do
        local ok, err = pcall(fn, id, a)
        if not ok then log("onBound callback error: %s", tostring(err)) end
    end
end
local function bind(id, a, kind, x)
    local old = W.reg[id]
    if old and old.a and W.byAddr[old.addr] == id then W.byAddr[old.addr] = nil end
    local ad = addr(a)
    local prev = W.byAddr[ad]
    if prev and prev ~= id then W.reg[prev] = nil end
    W.reg[id] = { a = a, addr = ad, kind = kind, c = classPath(a:GetClass()), x = x or readXf(a), lk = "f" }
    W.byAddr[ad] = id
    fireBound(id, a)
    return W.reg[id]
end
local function unbind(id)
    local e = W.reg[id]
    if not e then return end
    if W.byAddr[e.addr] == id then W.byAddr[e.addr] = nil end
    W.reg[id] = nil
    W.watch[id] = nil
end
local function rebind(from, to)
    local e = W.reg[from]
    if not e or from == to then return end
    W.reg[from] = nil
    W.reg[to] = e
    W.byAddr[e.addr] = to
    if W.watch[from] then W.watch[to], W.watch[from] = W.watch[from], nil end
    if W.taking[from] then W.taking[to], W.taking[from] = W.taking[from], nil end
    fireBound(to, e.a)
end
local function clearRegistry()
    W.reg, W.byAddr, W.pending, W.pendObj, W.taking, W.alias = {}, {}, {}, {}, {}, {}
    W.pend, W.watch, W.ver, W.doors = {}, {}, {}, {}
    W.recentDel, W.trash, W.trashA, W.trashBase = {}, {}, {}, false
    W.parked = {} -- (old world: never touched again)
    for k in pairs(X.EASE) do X.EASE[k] = nil end -- handles of the old world: never touched again
end
local function watch(id)
    W.watch[id] = { untilT = now() + WATCH_S, nextT = now() + 0.1, t0 = now() }
end

----------------------------------------------------------------- item data (amount, strain, contents)
-- JSON-safe copy: only numbers, strings, booleans and tables of them (a missing UE property reads as userdata)
local function clean(v, depth)
    local t = type(v)
    if t == "number" or t == "string" or t == "boolean" then return v end
    if t ~= "table" or (depth or 0) > 6 then return nil end
    local out = {}
    for k, x in pairs(v) do
        if type(k) == "string" or type(k) == "number" then out[k] = clean(x, (depth or 0) + 1) end
    end
    return out
end
World.clean = clean

local function extraOf(a)
    local e = {}
    pcall(function() local n = a.Amount; if type(n) == "number" then e.n = n end end)
    pcall(function() local o = a.Object; if o and o:IsValid() then e.obj = classPath(o) end end)
    pcall(function() local o = a.MethClass; if o and o:IsValid() then e.mc = classPath(o) end end)
    pcall(function() local o = a.ProductClass; if o and o:IsValid() then e.pc = classPath(o) end end)
    pcall(function() local o = a.BaggieType; if o and o:IsValid() then e.bt = classPath(o) end end)
    pcall(function()
        local c = a.ProductColor
        if c and type(c.R) == "number" then e.col = { c.R, c.G, c.B, c.A } end
    end)
    -- a packed baggie's look: its DrugMat (dynamic material) = SetDrugMat(source material, colour). A copy without
    -- it drew the bag see-through with a speck of green (user test 2026-12-18 20:30)
    pcall(function()
        local m = a.DrugMat
        if not (m and m:IsValid()) then return end
        local par = m.Parent
        if not (par and par:IsValid()) then return end
        local dm = { p = par:GetPathName() }
        Core.forEach(m.VectorParameterValues, function(_, pv)
            if dm.c then return end
            local c4 = pv:get().ParameterValue
            dm.c = { c4.R, c4.G, c4.B, c4.A }
        end)
        e.dm = dm
    end)
    local st = St()
    if st and st.readStrain then
        pcall(function()
            local s = a.Strain
            if s ~= nil then local t = st.readStrain(s); if t and type(t.n) == "string" and t.n ~= "" then e.st = t end end
        end)
    end
    -- the item's game data (CustomStruct: a baggie's contents, product data...) as the engine's own text, through
    -- the DLTHelper C++ mod. The partner imports it, so its copy is the same item, not a look-alike.
    local cs = X.exportCS(a)
    if cs then e.cs = cs end
    return clean(e)
end
-- The host's level snapshot is rebuilt every few ticks: an item's data (incl. its exported CustomStruct) is reused
-- for a few seconds instead of being exported again each time
X.extraCache = {}
function X.extraCached(a)
    local k = addr(a)
    local c = X.extraCache[k]
    if c and now() - c.at < 4 then return c.e end
    local e = extraOf(a)
    X.extraCache[k] = { e = e, at = now() }
    if now() - (X.extraCacheSwept or 0) > 30 then
        X.extraCacheSwept = now()
        for k2, v in pairs(X.extraCache) do if now() - v.at > 30 then X.extraCache[k2] = nil end end
    end
    return e
end
-- DLTHelper (C++): property <-> engine text. nil when the helper isn't installed (then nothing changes).
function X.helper()
    local on = type(DLTH_Version) == "function" and type(DLTH_Export) == "function"
    if X.helperSeen == nil then
        X.helperSeen = on
        local v = on and select(2, pcall(DLTH_Version)) or nil
        log("DLTHelper (C++): %s", on and ("loaded, v" .. tostring(v) .. ": item game data travels with items") or "NOT loaded (fallbacks in use)")
    end
    return on
end
function X.exportCS(a)
    if not X.helper() or not valid(a) then return nil end
    local ok, s = pcall(function() return DLTH_Export(a:GetAddress(), "CustomStruct") end)
    if ok and type(s) == "string" and #s > 2 and #s < 60000 then return s end
    return nil
end
function X.importCS(a, s)
    if not X.helper() or not valid(a) or type(s) ~= "string" then return false end
    local ok, r, err = pcall(function() return DLTH_Import(a:GetAddress(), "CustomStruct", s) end)
    if not (ok and r) then log("CustomStruct import on %s failed: %s", fname(a), tostring(ok and err or r)); return false end
    return true
end
local function applyExtraPre(a, e)
    if not e then return end
    if e.obj then local oc = resolveClass(e.obj); if oc then pcall(function() a.Object = oc end) end end
    if e.n then pcall(function() a.Amount = e.n end) end
end
-- A baggie bagged on another machine arrives as a bare copy: no CustomStruct (its contents), which Lua can't build.
-- So this machine bags one itself from the same row of its own (synced) packing table with the game's BagUpDrug,
-- copies that donor's CustomStruct onto the copy (a struct copy between two actors, done by UE4SS), destroys the
-- donor and puts the table back the way it was (rows + box count). The copy then rebuilds its look with ActorLoaded.
function X.bagDonor(a, bag)
    -- (2026-12-18 20:55: destroyActor is defined further down; calling it from here errored, so the donor stayed
    -- and was shared as a second bag. X.destroyActor now; any failure below still removes the donor.)
    local Ex = package.loaded["extras"]
    if not (Ex and Ex.chopRows and Ex.readChop and Ex.applyChop and type(bag) == "table" and bag.k) then return false, "no extras" end
    local tbl = bag.t and World.actorOf(bag.t)
    local rowI
    local function findRow(t)
        local i
        pcall(function() for _, r in ipairs(Ex.chopRows(t)) do if r.k == bag.k and r.n > 0 then i = r.i end end end)
        return i
    end
    if tbl then rowI = findRow(tbl) end
    if not rowI then
        for _, t in ipairs(FindAllOf("BP_ChoppingTable_base_C") or {}) do
            if valid(t) then rowI = findRow(t); if rowI then tbl = t; break end end
        end
    end
    if not (tbl and rowI) then return false, "no table here has that drug" end
    local snap = Ex.readChop(tbl)
    local cls
    pcall(function() cls = a:GetClass():GetFName():ToString() end)
    local before = {}
    for _, o in ipairs(FindAllOf(cls) or {}) do before[addr(o)] = true end
    -- the table sync must not see the donor's use of weed and a bag (it sent that to the partner as a second
    -- bagging: 2 g and 2 bags used per bag, user test 21:02): muted for the call, restored now and again after
    -- the game's own delayed box update
    W.applying = true
    Ex.applying = true
    local okB, errB = pcall(function() tbl:BagUpDrug(tbl.TableInventory[rowI], false, {}, {}) end)
    Ex.applying = false
    W.applying = false
    if snap then
        local gen1 = Core.worldGen
        for _, ms in ipairs({ 150, 500 }) do
            ExecuteWithDelay(ms, function() ExecuteInGameThread(function()
                if Core.worldGen ~= gen1 or not valid(tbl) then return end
                if Ex.applyK then pcall(Ex.applyK, "chop", tbl, snap) end
            end) end)
        end
    end
    local donor
    for _, o in ipairs(FindAllOf(cls) or {}) do
        if valid(o) and not before[addr(o)] and addr(o) ~= addr(a) then donor = o end
    end
    local copied = false
    if donor then
        copied = pcall(function() a.CustomStruct = donor.CustomStruct end)
        W.applying = true
        pcall(function() X.destroyActor(donor) end)
        if valid(donor) then pcall(function() donor:K2_DestroyActor() end) end
        W.applying = false
        X.deadDonor = X.deadDonor or {}
        X.deadDonor[addr(donor)] = now() -- never shared, even if a scan still sees it this frame
    end
    -- the table exactly as before (the donor used up weed and a bag here that the partner already counted)
    if snap then Ex.applying = true; pcall(Ex.applyChop, tbl, snap); Ex.applying = false end
    if copied then
        pcall(function() a:ActorLoaded() end) -- (the save-load path: rebuilds DrugMat from the contents)
    end
    return copied, copied and "ok" or ("BagUpDrug " .. (okB and "made no bag" or tostring(errB)))
end

local function applyExtraPost(a, e)
    if not e then return end
    -- the real game data first (DLTHelper): the item rebuilds its look from it like after loading a save; then the
    -- donor-bag workaround and the look patch below are not needed
    if type(e.cs) == "string" and X.importCS(a, e.cs) then
        pcall(function() a:ActorLoaded() end)
        local gen3 = Core.worldGen
        -- again after the copy's own BeginPlay (it re-reads CustomStruct a tick after spawning)
        ExecuteWithDelay(150, function() ExecuteInGameThread(function()
            if Core.worldGen ~= gen3 or not valid(a) then return end
            if X.importCS(a, e.cs) then pcall(function() a:ActorLoaded() end) end
        end) end)
        e = setmetatable({ bag = false, dm = false }, { __index = e })
    end
    if type(e.bag) == "table" and valid(a) then
        local gen0 = Core.worldGen
        -- after the copy's own BeginPlay (it resets the look from the empty contents)
        ExecuteWithDelay(200, function() ExecuteInGameThread(function()
            if Core.worldGen ~= gen0 or not valid(a) then return end
            local ok, why = X.bagDonor(a, e.bag)
            log("bag contents for %s: %s (%s)", fname(a), ok and "copied from a donor bag" or "NOT copied", tostring(why))
        end) end)
    end
    if e.mc then local c = resolveClass(e.mc); if c then pcall(function() a.MethClass = c end) end end
    if e.pc then local c = resolveClass(e.pc); if c then pcall(function() a.ProductClass = c end) end end
    if e.bt then local c = resolveClass(e.bt); if c then pcall(function() a.BaggieType = c end) end end
    if e.col then pcall(function() a.ProductColor = { R = e.col[1], G = e.col[2], B = e.col[3], A = e.col[4] } end) end
    local st = St()
    if e.st and st and st.makeStrain then pcall(function() a.Strain = st.makeStrain(e.st) end) end
    if e.n then pcall(function() a.Amount = e.n end); pcall(function() a:UpdateAmount() end) end
    if type(e.dm) == "table" and type(e.dm.p) == "string" then
        -- The bag's own BeginPlay waits a tick, then builds DrugMat from its CustomStruct contents, which a copy
        -- doesn't have: that wiped a SetDrugMat done at spawn (bags stayed see-through, user test 20:36).
        -- So: now, and again after the game's own setup ran.
        local dm, gen = e.dm, Core.worldGen
        local function setDm(why)
            if Core.worldGen ~= gen or not valid(a) then return end
            local ok, err = pcall(function()
                local mat = StaticFindObject(dm.p)
                if not (mat and mat:IsValid()) and LoadAsset then mat = LoadAsset(dm.p) end
                if not (mat and mat:IsValid()) then error("material not found " .. tostring(dm.p)) end
                local c = type(dm.c) == "table" and dm.c or {}
                local function n(i) return tonumber(c[i] or c[tostring(i)]) or 1 end
                a:SetDrugMat(mat, { R = n(1), G = n(2), B = n(3), A = n(4) })
            end)
            if why == "late" then log("bag look %s on %s: %s", ok and "set" or "FAILED", fname(a), ok and dm.p or tostring(err)) end
        end
        setDm("now")
        for _, ms in ipairs({ 120, 500 }) do
            ExecuteWithDelay(ms, function() ExecuteInGameThread(function() setDm(ms == 500 and "late" or "") end) end)
        end
    end
    -- boxes draw their count from Amount only when told: baggie boxes (bags + text), seed packs (the number on
    -- the pack: copies showed the default 10, user test 20:38). Now and after the game's BeginPlay ran.
    local function refreshCount()
        if not valid(a) then return end
        pcall(function() if a.UpdateBaggieInstances then a:UpdateBaggieInstances() end end)
        pcall(function() if a.UpdateText then a:UpdateText() end end)
        pcall(function() if a.UpdateCountText then a:UpdateCountText() end end)
    end
    refreshCount()
    local gen2 = Core.worldGen
    ExecuteWithDelay(150, function() ExecuteInGameThread(function()
        if Core.worldGen ~= gen2 then return end
        if e.n then pcall(function() a.Amount = e.n end) end
        refreshCount()
    end) end)
end

----------------------------------------------------------------- spawn / destroy / containers
local function spawnActor(path, x, kind, extra)
    local cls = resolveClass(path)
    local gm = Core.gameManager()
    if not (cls and gm) then log("spawn: class %s not found", tostring(path)); return nil end
    local gps = Core.gameplayStatics()
    local xf = toTransform(x)
    local a
    W.applying = true
    local ok, err = pcall(function()
        a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 2)
        if not valid(a) then a = nil; return end
        if kind == "p" then applyExtraPre(a, extra) end
        gps:FinishSpawningActor(a, xf, 2)
        applyXf(a, x)
        if kind == "o" then a:PlaceObject() end -- materials, collision, ItemPlaced (also autosaves)
        if kind == "p" then applyExtraPost(a, extra) end
    end)
    -- extras.lua tells mirrored baggies (spawned here) from the player's own by W.applying: let it see this one now
    if ok and a and path:find("Item_1gBaggie", 1, true) then Core.pollNew("/Game/BP/Drugs/Item_1gBaggie.Item_1gBaggie_C") end
    W.applying = false
    if not ok then log("spawn %s failed: %s", tostring(path), tostring(err)); return nil end
    return a
end

-- Actors attached to a, at any depth (shelf sections and the items in them). Not AActor:GetAttachedActors: UE4SS 4.0
-- mishandles UFunction calls with an out TArray parameter (fixed upstream after 4.0: "crash when calling UFunctions
-- that take one or more 'out' TArray parameters"), and the t-w5 crashes came right after sells, which called it.
local ATTACH_CLASSES = { "PickupItem_Base_C", "BP_ShelfStorageSection_C" }
local function attachedTo(a)
    local list, aa = {}, addr(a)
    if not aa then return list end
    for _, cn in ipairs(ATTACH_CLASSES) do
        for _, c in ipairs(FindAllOf(cn) or {}) do
            if valid(c) and addr(c) ~= aa then
                local ok, r = pcall(function() return c:IsAttachedTo(a) end)
                if ok and r == true then list[#list + 1] = c end
            end
        end
    end
    return list
end

local function destroyActor(a)
    if not valid(a) then return end
    W.applying = true
    for _, c in ipairs(attachedTo(a)) do
        if valid(c) then pcall(function() c:K2_DestroyActor() end) end
    end
    deadAddr[addr(a)] = now()
    pcall(function() a:K2_DestroyActor() end)
    W.applying = false
end
X.destroyActor = destroyActor

-- Parked items: a copy someone else picked up is kept (hidden, at the world origin where every scan ignores it)
-- instead of destroyed, and brought back when that player puts/drops the same item. A respawned copy loses data
-- Lua can't recreate (a baggie's CustomStruct contents: see-through bags that stayed broken after a reload, user
-- test 2026-12-18 20:44). Never saved: destroyed right before every save, and after PARK_MAX seconds.
W.PARK_MAX = 600
W.parked = W.parked or {} -- [id] = { a = actor, at = time }
function X.parkItem(id, a)
    if not (id and valid(a)) then return false end
    W.applying = true
    pcall(function() a:K2_DetachFromActor(1, 1, 1) end)
    pcall(function() local sm = a.StaticMesh or a:K2_GetRootComponent(); sm:SetSimulatePhysics(false) end)
    pcall(function() a:SetActorEnableCollision(false) end)
    pcall(function() a:SetActorHiddenInGame(true) end)
    pcall(function() a:K2_SetActorLocation({ X = 0, Y = 0, Z = 0 }, false, {}, true) end)
    -- (off the shelf for the game too, so its own CheckInventoryValidity drops it from the section's list)
    pcall(function() a["OnShelf?"] = false end)
    pcall(function() a.ShelfSection = nil end)
    W.applying = false
    W.parked[id] = { a = a, at = now() }
    return true
end
function X.unpark(id)
    local p = id and W.parked[id]
    if not p then return nil end
    W.parked[id] = nil
    if not valid(p.a) then return nil end
    W.applying = true
    pcall(function() p.a:SetActorHiddenInGame(false) end)
    pcall(function() p.a:SetActorEnableCollision(true) end)
    W.applying = false
    return p.a
end
function X.destroyParked(why)
    local n = 0
    for id, p in pairs(W.parked) do
        if why ~= "expire" or now() - p.at > W.PARK_MAX then
            if valid(p.a) then destroyActor(p.a); n = n + 1 end
            W.parked[id] = nil
        end
    end
    if n > 0 then log("parked copies destroyed: %d (%s)", n, why) end
end
World.destroyParked = X.destroyParked

-- Remove an item from the world. NOT followed by the section's CheckInventoryValidity/OrganizeItems: measured
-- (t-w3 run 1) those re-create the destroyed item from the section's stale Inventory entry = a duplicate.
-- A shelf section's own item list (Inventory: TArray<TSoftObjectPtr<PickupItem>>), as live objects.
local function sectionItems(sec)
    local out, n = {}, 0
    local ksl = Core.ksl and Core.ksl() or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    pcall(function()
        Core.forEach(sec.Inventory[HOTBAR_ACTORS], function(_, sp)
            n = n + 1
            local o = ksl:Conv_SoftObjectReferenceToObject(sp:get())
            if o and o:IsValid() then out[#out + 1] = o end
        end)
    end)
    return out, n
end
-- Rewrite a section's list with the game's SetSectionInventory (what the shelf UI ends with; it attaches and
-- sorts the items itself). Returns true when the section reads back exactly that many items.
local function setSection(sec, list)
    -- unused, and disabled: a Lua table of soft references marshalled into SetSectionInventory is the same unsafe
    -- soft-pointer write as the one that crashed (see invEdits below)
    if true then return false end
    W.applying = true
    -- soft references made by the engine (a plain object in a TSoftObjectPtr array does not convert)
    local ksl = Core.ksl and Core.ksl() or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local refs = {}
    for _, o in ipairs(list) do refs[#refs + 1] = ksl:Conv_ObjectToSoftObjectReference(o) end
    local ok, err = pcall(function() sec:SetSectionInventory({ [HOTBAR_ACTORS] = refs }) end)
    W.applying = false
    local _, n = sectionItems(sec)
    if not ok or n ~= #list then
        log("SetSectionInventory on %s: wanted %d items, has %d (%s)", fname(sec), #list, n, ok and "count differs" or tostring(err))
        return false
    end
    return true
end

-- Element-wise edits of a section's Inventory array (TArray<TSoftObjectPtr<PickupItem>>), so a mirrored item is
-- listed in that shelf's menu and a taken one leaves it. Never a Lua-table assignment (that emptied the list,
-- t-w3 run 6). The first append is verified (count +1 and the new last entry resolves to the item); if that
-- fails, edits stay off for the session and items are only attached (as before).
-- OFF (1.3.1): the user's own session crashed in exactly this write (2026-12-18 19:19, UECC-CF521397: GameThread ->
-- Lua __newindex -> UE4SS push_softobjectproperty -> TPersistentObjectPtr<FSoftObjectPath>::operator=, right after
-- "applied put ... (mine, confirmed)"). Conv_ObjectToSoftObjectReference's result is a temporary return struct that
-- the Lua value keeps pointing at; assigning it into the array copies freed memory. No Lua soft-pointer writes at
-- all now (SetSectionInventory with a Lua table marshals the same way, AddItemToShelf duplicates items, see below):
-- mirrored items are attached to the section by hand only, as before list edits existed.
local invEdits = false
local function softRef(o)
    local ksl = Core.ksl and Core.ksl() or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    return ksl:Conv_ObjectToSoftObjectReference(o)
end
local function invArray(sec)
    local arr
    pcall(function() arr = sec.Inventory[HOTBAR_ACTORS] end)
    return arr
end
local function inventoryAppend(sec, a)
    if invEdits ~= true then return false end -- never: see invEdits (no soft-pointer writes from Lua)
    local arr = invArray(sec)
    if not arr then return false end
    local items, n0 = sectionItems(sec)
    for _, o in ipairs(items) do if addr(o) == addr(a) then return true end end
    local ok, err = pcall(function() arr[n0 + 1] = softRef(a) end)
    local items2, n1 = sectionItems(sec)
    local last = items2[#items2]
    local good = ok and n1 == n0 + 1 and last ~= nil and addr(last) == addr(a)
    if invEdits == nil then
        invEdits = good
        log("section list edits %s (append: %s, %d -> %d)", good and "work" or "do NOT work, off", ok and "ok" or tostring(err), n0, n1)
    elseif not good then
        log("section list append on %s failed (%d -> %d)", fname(sec), n0, n1)
        invEdits = false
    end
    return good
end
local function inventoryRemove(sec, a)
    if invEdits ~= true then return false end
    local arr = invArray(sec)
    if not arr then return false end
    local items, n0 = sectionItems(sec)
    local keep, found = {}, false
    for _, o in ipairs(items) do if addr(o) == addr(a) then found = true else keep[#keep + 1] = o end end
    if not found then return true end
    local ok, err = pcall(function()
        arr:Empty()
        for i, o in ipairs(keep) do arr[i] = softRef(o) end
    end)
    local _, n1 = sectionItems(sec)
    if not ok or n1 ~= #keep then
        log("section list remove on %s: wanted %d, has %d (%s)", fname(sec), #keep, n1, ok and "count differs" or tostring(err))
        invEdits = false
        return false
    end
    return true
end
World.sectionItems = sectionItems

-- A shelf section's item list (its menu), rebuilt to exactly the items that are really on it: entries for items
-- that are gone/parked/elsewhere are dropped, items sitting in the section but missing from the list are added.
-- Written by the engine through DLTHelper (text import), never a Lua soft-pointer write. Without the helper: nothing.
-- The order of entries that stay is kept (it is the menu's order).
function X.sectionOccupants(sec)
    local out, sa = {}, addr(sec)
    local parked = {}
    for _, p in pairs(W.parked or {}) do if p.a then parked[addr(p.a)] = true end end
    refreshMine()
    -- (hidden items count: the game may hide stacked ones in a slot; parked copies and carried items never do)
    for _, a in ipairs(FindAllOf("PickupItem_Base_C") or {}) do
        if valid(a) and not isGhost(a) and not parked[addr(a)] and not isHeld(a) then
            local here = false
            pcall(function() local s = a.ShelfSection; here = s ~= nil and s:IsValid() and s:GetAddress() == sa end)
            if not here then local p = parentActor(a); here = p ~= nil and addr(p) == sa end
            if here then
                local path
                pcall(function() path = a:GetPathName() end)
                if path then out[path] = a end
            end
        end
    end
    return out
end
function X.fixSection(sec, why)
    if not (valid(sec) and X.helper()) then return false end
    local ok, txt = pcall(function() return DLTH_Export(sec:GetAddress(), "Inventory") end)
    if not (ok and type(txt) == "string") then return false end
    local listed = {}
    for p in txt:gmatch('"([^"]+)"') do listed[#listed + 1] = p end
    local _, nRaw = sectionItems(sec)
    if #listed ~= nRaw then
        -- not the text shape expected: leave the list alone (and say what the engine wrote, once)
        if not X.fixSecWarned then X.fixSecWarned = true; log("shelf list text not understood (%d paths, %d entries): %s", #listed, nRaw, txt:sub(1, 300)) end
        return false
    end
    -- only DEAD entries go: the object is gone, a parked copy (in someone's hands elsewhere), in my hands, or listed
    -- twice. A live item is never removed and nothing is added (the game's own put adds). (First version matched
    -- by attachment and emptied whole lists: pair-2 test 22:14, "2 -> 0 entries".)
    local parked = {}
    for _, pk in pairs(W.parked or {}) do if pk.a then parked[addr(pk.a)] = true end end
    refreshMine()
    local keep, seen = {}, {}
    for _, p in ipairs(listed) do
        local o
        pcall(function() o = StaticFindObject(p) end)
        local live = o ~= nil and valid(o) and not isGhost(o) and not parked[addr(o)] and not isHeld(o)
        -- an item that now sits in ANOTHER section is a stale entry here (the same item listed in two sections:
        -- the user's ghost slots; pair-2 test 22:17)
        if live then
            local s2 = sectionOfItem(o)
            if s2 and valid(s2) and addr(s2) ~= addr(sec) then live = false end
            -- ...and one lying on the floor now (dropped from the hand: the list kept it, pair-2 test 22:20)
            if live and not s2 and locOf(o) == "floor" then live = false end
        end
        if live and not seen[p] then keep[#keep + 1] = p; seen[p] = true end
    end
    local same = #keep == #listed
    if same then for i = 1, #keep do if keep[i] ~= listed[i] then same = false; break end end end
    if same then return true end
    local q = {}
    for i, p in ipairs(keep) do q[i] = '"' .. p .. '"' end
    local new = "(" .. HOTBAR_ACTORS .. "=(" .. table.concat(q, ",") .. "))"
    W.applying = true
    local okI, r, err = pcall(function() return DLTH_Import(sec:GetAddress(), "Inventory", new) end)
    W.applying = false
    local _, n2 = sectionItems(sec)
    log("shelf %s list fixed (%s): %d -> %d entries%s", fname(sec), tostring(why), #listed, n2,
        (okI and r) and "" or (" -- import failed: " .. tostring(okI and err or r)))
    return okI and r and "fixed" or false
end
function X.fixAllSections(why)
    local n = 0
    for _, s in ipairs(FindAllOf("BP_ShelfStorageSection_C") or {}) do
        if valid(s) and not isGhost(s) then
            local ok, r = pcall(X.fixSection, s, why)
            -- an open shelf menu shows the corrected list at once
            if ok and r == "fixed" then n = n + 1; if X.refreshShelfUI then pcall(X.refreshShelfUI, s, why) end end
        end
    end
    return n
end

-- Shelf menus open on this machine (UI_Shelf_C): each slot widget (UI_InventorySlot_C) shows one section and is
-- rebuilt from that section's list by the game's own RefreshFromShelfSection (what reopening the menu shows).
-- Called after a mirrored put/take touched that section; deferred a frame so a destroyed item is really gone.
do
local function refreshShelfUI(sec, why)
    if not valid(sec) then return end
    -- (no early return when no menu is open: the dead-entry cleanup below must run anyway)
    local sa, gen = addr(sec), Core.worldGen
    ExecuteWithDelay(60, function()
        ExecuteInGameThread(function()
            if Core.worldGen ~= gen or (MP and MP.loading) then return end -- a new world: the old handles are dead
            -- the section's list rebuilt from what is really on it (X.fixSection, through DLTHelper). Not the game's
            -- CheckInventoryValidity: it can re-create a destroyed item from a stale entry (t-w3 run 1; user 22:08:
            -- a plant and a bag in one shelf spot, ghost slots nobody could use)
            for _, s in ipairs(FindAllOf("BP_ShelfStorageSection_C") or {}) do
                if valid(s) and addr(s) == sa then pcall(X.fixSection, s, why) end
            end
            local n = 0
            for _, s in ipairs(FindAllOf("UI_InventorySlot_C") or {}) do
                if valid(s) then
                    local mine2 = false
                    pcall(function() local x = s.ShelfSection; mine2 = x ~= nil and x:IsValid() and x:GetAddress() == sa end)
                    if mine2 then
                        if pcall(function() s:RefreshFromShelfSection() end) then n = n + 1 end
                    end
                end
            end
            local sec2
            for _, s in ipairs(FindAllOf("BP_ShelfStorageSection_C") or {}) do if valid(s) and addr(s) == sa then sec2 = s end end
            local items, raw = {}, 0
            if sec2 then items, raw = sectionItems(sec2) end
            log("shelf menu: refreshed %d open slot(s) after %s (section list %d entries, %d live)", n, tostring(why), raw, #items)
        end)
    end)
end
World.refreshShelfUI = refreshShelfUI -- (inside the block)

-- The game's own AddItemToShelf for a mirrored item, so the section's list (Inventory) gets the entry from the
-- game itself (no Lua soft-pointer write). It once filled a section with copies of a freshly spawned item and took
-- from the player's hands (t-w3 run 2), so: only with empty hands, and verified every time: the list must grow by
-- exactly this item and no other item of its class may appear; otherwise any extra copy is destroyed, the item is
-- attached by hand as before and the game path stays off for the session.
local gameAdd = nil -- nil = untried, true = works, false = off
local function classCount(a)
    local short, set, n = nil, {}, 0
    pcall(function() short = a:GetClass():GetFName():ToString() end)
    if not short then return set, 0 end
    for _, o in ipairs(FindAllOf(short) or {}) do if valid(o) then set[addr(o)] = o; n = n + 1 end end
    return set, n
end
local function handsEmpty()
    local gm = Core.gameManager()
    local h
    if gm then pcall(function() h = gm.HoldingItem; if not (h and h:IsValid()) then h = nil end end) end
    return gm ~= nil and h == nil
end
local function gameAddToSection(sec, a)
    if gameAdd == false or not handsEmpty() then return false end
    pcall(X.fixSection, sec, "before add") -- drop dead entries first (they made the section look full)
    local _, n0 = sectionItems(sec)
    local before, c0 = classCount(a)
    refreshMine()
    local mine0 = countKeys(mine)
    W.applying = true
    local ok, err = pcall(function() sec:AddItemToShelf(a, {}) end)
    W.applying = false
    local items, n1 = sectionItems(sec)
    local listed = false
    for _, o in ipairs(items) do if addr(o) == addr(a) then listed = true end end
    local after, c1 = classCount(a)
    refreshMine()
    local extras = {}
    for ad, o in pairs(after) do if not before[ad] and ad ~= addr(a) then extras[#extras + 1] = o end end
    local good = ok and valid(a) and listed and n1 == n0 + 1 and #extras == 0 and c1 == c0 and countKeys(mine) == mine0
    if not good then
        for _, o in ipairs(extras) do pcall(function() o:K2_DestroyActor() end) end
        -- off for the session only if it made copies or touched my hands; a plain refusal (section full, list
        -- unchanged) just falls back to attaching this one item
        local unsafe = #extras > 0 or c1 ~= c0 or countKeys(mine) ~= mine0
        if unsafe then gameAdd = false end
        log("AddItemToShelf on a mirrored item: NOT clean (call %s, list %d -> %d, listed %s, %d extra copies removed, hands %d -> %d): %s",
            ok and "ok" or tostring(err), n0, n1, tostring(listed), #extras, mine0, countKeys(mine), unsafe and "off" or "attached by hand this time")
        return false
    end
    if gameAdd == nil then log("AddItemToShelf on a mirrored item works (list %d -> %d, no copies): the menu lists mirrored items", n0, n1) end
    gameAdd = true
    return true
end

    X.refreshShelfUI = refreshShelfUI
    X.gameAddToSection = gameAddToSection
    -- mirrored shelf items that were only attached (my hands were full then): list them once my hands are empty.
    -- Detach first so AddItemToShelf places it like a fresh put; give up after 60 s or if it left the section.
    X.flushPendingShelf = function()
        local P = X.pendingShelf
        if not P or #P == 0 or gameAdd == false or not handsEmpty() then return end
        X.pendingShelf = {}
        for _, p in ipairs(P) do
            -- (no time limit: it gave up after 60 s, so items put while the partner held something for a minute
            -- never showed in his shelf menu - Owen 2026-12-19 18:50:29, 21 harvested weeds, menu empty)
            if valid(p.sec) and valid(p.a) then
                local inSec = false
                pcall(function() local s = p.a.ShelfSection; inSec = s ~= nil and s:IsValid() and addr(s) == addr(p.sec) end)
                local listed = false
                for _, o in ipairs((sectionItems(p.sec))) do if addr(o) == addr(p.a) then listed = true end end
                if inSec and not listed then
                    W.applying = true
                    pcall(function() p.a:K2_DetachFromActor(1, 1, 1) end)
                    W.applying = false
                    if gameAddToSection(p.sec, p.a) then
                        refreshShelfUI(p.sec, "put (listed late)")
                    else
                        W.applying = true
                        pcall(function() p.a:K2_AttachToActor(p.sec, FName("None"), 1, 1, 1, false) end)
                        W.applying = false
                    end
                end
            end
        end
    end
end

local function removeItem(a)
    if not valid(a) then return end
    -- invariant: nothing in my own hands is ever removed here (only revokeHeld, after losing a take race)
    refreshMine()
    if isHeld(a) then log("not removing %s: it is in my hands", fname(a)); return end
    -- out of its section's list first (element-wise, see inventoryRemove), then detached, hidden and destroyed
    local sec = sectionOfItem(a)
    if sec and valid(sec) then inventoryRemove(sec, a) end
    W.applying = true
    pcall(function() a:K2_DetachFromActor(1, 1, 1) end)
    pcall(function() a:SetActorHiddenInGame(true) end)
    pcall(function() a:SetActorEnableCollision(false) end)
    W.applying = false
    destroyActor(a)
    if sec and valid(sec) then X.refreshShelfUI(sec, "take") end
end

-- Someone else took this item into their hands: park my copy (see X.parkItem) instead of destroying it.
function X.takeAway(id, a)
    if not valid(a) then return end
    refreshMine()
    if isHeld(a) then log("not parking %s: it is in my hands", fname(a)); return end
    local sec = sectionOfItem(a)
    if X.parkItem(id, a) then
        if sec and valid(sec) then X.refreshShelfUI(sec, "take") end
    else
        removeItem(a)
    end
end

-- Put a (just spawned) item into a container: a shelf section through the game's AddItemToShelf (keeps the
-- section's Inventory right), or attached to a placed object. Returns ok, reason.
local ATTACH_KEEP_WORLD = 1
local function placeIn(a, L, x)
    if type(L) ~= "table" then return false, "no container" end
    if L.sh then
        local shelf = World.actorOf(L.sh)
        if not shelf then return false, "shelf gone" end
        local sec = sectionOf(shelf, L.si, L.sc)
        if not sec then return false, "section gone" end
        -- The game's AddItemToShelf first, guarded and verified (X.gameAddToSection); if that is off or not clean,
        -- attached by hand at the sender's slot transform (not in the section's list then).
        W.applying = true
        if x then pcall(function() applyXf(a, x) end) end
        W.applying = false
        if X.gameAddToSection(sec, a) then X.refreshShelfUI(sec, "put (game list)"); return true end
        W.applying = true
        local ok = pcall(function() a:K2_AttachToActor(sec, FName("None"), ATTACH_KEEP_WORLD, ATTACH_KEEP_WORLD, ATTACH_KEEP_WORLD, false) end)
        pcall(function() a.ShelfSection = sec end)
        W.applying = false
        if not ok then return false, "attach failed" end
        inventoryAppend(sec, a) -- (off: no soft-pointer writes)
        -- my hands were full (the game path needs them empty): list it in the menu as soon as they are free
        X.pendingShelf = X.pendingShelf or {}; X.pendingShelf[#X.pendingShelf + 1] = { sec = sec, a = a, at = now() }
        X.refreshShelfUI(sec, "put (attached)")
        return true
    end
    if L.pa then
        local p = World.actorOf(L.pa)
        if not p then return false, "object gone" end
        -- a baggie box onto a packing table: through the game's own AddBaggieBoxToTable, so the table knows its box
        -- (its BaggieBox / BaggieSize). Only attached, the table said "no more baggies" (user test 2026-12-18 20:30).
        local isBox, isTable = false, false
        pcall(function() isBox = a:GetClass():GetFName():ToString():find("BaggieBox") ~= nil end)
        pcall(function() isTable = p:GetClass():GetFName():ToString():find("ChoppingTable") ~= nil end)
        if isBox and isTable then
            W.applying = true
            local okB = pcall(function() p:AddBaggieBoxToTable(a) end)
            W.applying = false
            local has = false
            pcall(function()
                local o = Core.ksl():Conv_SoftObjectReferenceToObject(p.BaggieBox)
                has = o ~= nil and o:IsValid() and o:GetAddress() == a:GetAddress()
            end)
            log("baggie box onto %s: game AddBaggieBoxToTable %s, table %s it", fname(p), okB and "ok" or "failed", has and "knows" or "does NOT know")
            if okB and has then return true end
        end
        W.applying = true
        if x then pcall(function() applyXf(a, x) end) end
        local ok = pcall(function() a:K2_AttachToActor(p, FName("None"), ATTACH_KEEP_WORLD, ATTACH_KEEP_WORLD, ATTACH_KEEP_WORLD, false) end)
        W.applying = false
        return ok, ok and nil or "attach failed"
    end
    return false, "bad container"
end

-- Spawn an item where an op says it is (floor or container) and register it under id.
local function materialize(id, op)
    -- the same item coming back (it was picked up here and parked): reuse it, its game data intact
    local a = X.unpark(op.was) or X.unpark(op.was and W.alias[op.was]) or X.unpark(id) or X.unpark(op.tmp) or X.unpark(op.id)
    if not a and op.was then log("item %s: no parked copy for %s here, spawning a new one", tostring(id), tostring(op.was)) end
    if a then
        W.applying = true
        if op.x then pcall(function() applyXf(a, op.x) end) end
        W.applying = false
        if op.e then pcall(applyExtraPre, a, op.e); pcall(applyExtraPost, a, op.e) end
        log("item %s: the parked copy is back (not respawned)", tostring(id))
    else
        a = spawnActor(op.c, op.x, "p", op.e)
    end
    if not a then return nil, "spawn failed" end
    local e = bind(id, a, "p", op.x)
    if type(op.s) == "table" then
        local ok, why = placeIn(a, op.s, op.x)
        if not ok then unbind(id); destroyActor(a); return nil, why end
        local L = locOf(a)
        e.s, e.lk = op.s, inWorld(L) and locKey(L) or locKey(op.s)
    elseif op.v then
        local okF = X.replayFall(a, op.v)
        log("drop %s: falling here from the owner's start (v=%.0f,%.0f,%.0f cm/s, %s)", tostring(id), op.v[1] or 0, op.v[2] or 0,
            op.v[3] or 0, okF and "physics on" or "physics NOT started, retrying")
        if not okF then
            -- a just-spawned item's body isn't ready on the first frame: it hung in the air until the owner's
            -- rest position arrived 3-4 s later (user test 2026-12-18 20:19). Retry every 30 ms, up to ~0.6 s.
            local gen, tries, v = Core.worldGen, 0, op.v
            local function retry()
                if Core.worldGen ~= gen or not valid(a) then return end
                tries = tries + 1
                if X.replayFall(a, v) then log("drop %s: physics started on try %d", tostring(id), tries); return end
                if tries < 20 then ExecuteWithDelay(30, function() ExecuteInGameThread(retry) end) end
            end
            ExecuteWithDelay(30, function() ExecuteInGameThread(retry) end)
        end
        if World.trackDrops then
            -- test pairs only: the receiver's positions of the replayed fall (10 Hz, 3 s)
            local gen, k = Core.worldGen, 0
            local function step()
                if Core.worldGen ~= gen or not valid(a) then return end
                local m = a:K2_GetActorLocation()
                log("drop %s here #%d: %.1f,%.1f,%.1f v=%.0f", tostring(id), k, m.X, m.Y, m.Z, X.speedOf(a))
                k = k + 1
                if k <= 30 then ExecuteWithDelay(100, function() ExecuteInGameThread(step) end) end
            end
            step()
        end
    end
    return a
end

-- An item I hold was taken by someone else first: the game's own "drop from hotbar slot, destroy" clears it
-- from the hand and the HUD (same as stations.lua revoke).
local function revokeHeld(a)
    if not valid(a) then return end
    local gm = Core.gameManager()
    W.applying = true
    if gm then
        local ok = pcall(function() gm:DropItemInHotbarSlot(a, true) end)
        if a:IsValid() then refreshMine() end
        if not ok or (a:IsValid() and mine[addr(a)]) then pcall(function() gm:DeleteItemFromHotbar(a, {}) end) end
    end
    pcall(function() if a:IsValid() then a:K2_DestroyActor() end end)
    W.applying = false
    refreshMine()
end

-- A put was refused (container gone/full): the item goes back into my hands (game's own pickup).
local function returnToHands(a)
    if not valid(a) then return false end
    local gm = Core.gameManager()
    if not gm then return false end
    local ok = pcall(function() gm:OnPickupInteract(a, false, {}) end)
    refreshMine()
    return ok and mine[addr(a)] == true
end

local function moveActor(e, x)
    if not valid(e.a) then return end
    W.applying = true
    pcall(function() applyXf(e.a, x) end)
    W.applying = false
    e.x = x
end

-- An item changes place (op.s = container or nil for the floor).
local function relocate(id, e, op)
    local want = type(op.s) == "table" and locKey(op.s) or "f"
    if want == "f" and e.lk == "f" then
        if op.r then X.easeTo(e, op.x, id) else moveActor(e, op.x) end -- r: the owner's item came to rest
        return true
    end
    if want == e.lk and valid(e.a) then return true end -- already in that container (e.g. my own confirmed op)
    -- leaving or entering a container: replace the actor (the game's container bookkeeping stays right)
    local c, ex = op.c or e.c, op.e or (valid(e.a) and extraOf(e.a) or nil)
    removeItem(e.a)
    unbind(id)
    local a, why = materialize(id, { c = c, x = op.x, e = ex, s = op.s, v = op.v })
    if not a and type(op.s) == "table" then
        -- the container refused it (full / gone): never lose the item, it lands on the floor there
        log("relocate %s into %s failed (%s): put on the floor", id, locKey(op.s), tostring(why))
        a = materialize(id, { c = c, x = op.x, e = ex })
    end
    if not a then log("relocate %s failed: %s", id, tostring(why)); return false end
    return true
end

----------------------------------------------------------------- snapshots
-- Seed: bind every unbound actor of the level under its FName (save identity). Objects first (containers).
local function seed(lvl)
    local n = 0
    refreshMine()
    for _, a in ipairs(scanObjects(lvl)) do
        if not W.byAddr[addr(a)] and not isMoving(a) and not isGhost(a) then bind(fname(a), a, "o"); n = n + 1 end
    end
    for _, a in ipairs(scanPickups(lvl)) do
        if not W.byAddr[addr(a)] then
            local L = locOf(a)
            if inWorld(L) then
                local e = bind(fname(a), a, "p")
                e.lk, e.s = locKey(L), type(L) == "table" and L or nil
                n = n + 1
            end
        end
    end
    return n
end

local function buildSnap()
    local s = { o = {}, p = {}, d = {} }
    for id, e in pairs(W.reg) do
        if valid(e.a) then
            if e.kind == "o" then s.o[id] = { c = e.c, x = e.x }
            elseif e.kind == "p" and not isHeld(e.a) then s.p[id] = { c = e.c, x = e.x, e = X.extraCached(e.a), s = e.s } end
        end
    end
    for id, o in pairs(W.doors) do s.d[id] = o end
    for id, by in pairs(W.trash or {}) do if by ~= "save" then s.t = s.t or {}; s.t[id] = true end end
    return clean(s)
end

local applyDoor -- defined with the door action

-- Make the local level match a snapshot: spawn missing, move moved, remove extras.
local function reconcile(snap)
    local st = { spawned = 0, moved = 0, removed = 0, kept = 0, carried = 0, failed = 0, carriedIds = {} }
    local wanted = {}
    refreshMine()
    -- never touch what a player carries (it is not part of the level; destroying it empties the hand)
    for id, e in pairs(W.reg) do
        if e.kind == "p" and valid(e.a) and isHeld(e.a) then
            log("reconcile: %s is held/in hotbar, unregistered (not a world object)", id)
            unbind(id)
        end
    end
    -- what I carry, by save name: a snapshot may still list it in the level (left before the take reached
    -- the host); spawning it again would duplicate the item
    local carried = {}
    for _, a in ipairs(scanPickups(W.lvl)) do if isHeld(a) then carried[fname(a)] = true end end
    -- objects first: items in containers need their shelf
    for _, kind in ipairs({ "o", "p" }) do
        for id, en in pairs(snap[kind] or {}) do
            wanted[id] = true
            local e = W.reg[id]
            if e and (not valid(e.a) or e.c ~= en.c) then
                if valid(e.a) then destroyActor(e.a); st.removed = st.removed + 1; log("reconcile: removed %s (class differs)", id) end
                unbind(id); e = nil
            end
            if e then
                if kind == "o" then
                    if xfDiffers(e.x, en.x) and not isMoving(e.a) then moveActor(e, en.x); st.moved = st.moved + 1 else st.kept = st.kept + 1 end
                else
                    local want = type(en.s) == "table" and locKey(en.s) or (en.s == true and e.lk or "f")
                    if want ~= e.lk then
                        if relocate(id, e, { c = en.c, x = en.x, e = en.e, s = en.s }) then st.moved = st.moved + 1 else st.failed = st.failed + 1 end
                    elseif want == "f" and xfDiffers(e.x, en.x) then moveActor(e, en.x); st.moved = st.moved + 1
                    else st.kept = st.kept + 1 end
                end
            else
                if kind == "p" and carried[id] then
                    st.carried = st.carried + 1; st.carriedIds[#st.carriedIds + 1] = id
                    log("reconcile: %s is in my hands/hotbar, not spawned", id)
                elseif kind == "p" and en.s == true then
                    st.failed = st.failed + 1 -- legacy snapshot without the section: the save copy stays
                elseif kind == "o" then
                    local a = spawnActor(en.c, en.x, "o")
                    if a then bind(id, a, "o", en.x); st.spawned = st.spawned + 1 end
                else
                    local a, why = materialize(id, en)
                    if a then st.spawned = st.spawned + 1 else st.failed = st.failed + 1; log("reconcile: %s not restored (%s)", id, tostring(why)) end
                end
            end
        end
    end
    for id, e in pairs(W.reg) do
        if not wanted[id] and e.kind ~= "d" then
            if valid(e.a) and not isMoving(e.a) and not isHeld(e.a) then
                if e.kind == "p" then removeItem(e.a) else destroyActor(e.a) end
                st.removed = st.removed + 1; log("reconcile: removed %s (not in the level's state)", id)
            end
            unbind(id)
        end
    end
    for id, o in pairs(snap.d or {}) do if applyDoor then applyDoor(id, o) end end
    for id in pairs(snap.t or {}) do if World.applyTrash then pcall(World.applyTrash, id) end end
    log("reconcile %s: kept %d, moved %d, spawned %d, removed %d, carried %d, failed %d", tostring(W.lvl),
        st.kept, st.moved, st.spawned, st.removed, st.carried, st.failed)
    return st
end

-- Data-level op on a stored snapshot (host, for levels it is not in, and for the joiner-owner's levels).
local function applyOpToSnap(s, op)
    if not s then return end
    s.o, s.p, s.d = s.o or {}, s.p or {}, s.d or {}
    local k = op.k
    if k == "place" then s.o[op.id] = { c = op.c, x = op.x }
    elseif k == "move" then if s.o[op.id] then s.o[op.id].x = op.x end
    elseif k == "del" then s.o[op.id] = nil
    elseif k == "drop" or k == "put" then s.p[op.id] = { c = op.c, x = op.x, e = op.e, s = op.s }
    elseif k == "pmove" then
        local p = s.p[op.id]
        if p then p.x, p.s = op.x, op.s; if op.e then p.e = op.e end
        elseif op.c then s.p[op.id] = { c = op.c, x = op.x, e = op.e, s = op.s } end
    elseif k == "take" then s.p[op.id] = nil
    elseif k == "door" then s.d[op.id] = op.o
    elseif k == "trash" then s.t = s.t or {}; s.t[op.id] = true end
    s.dirty = true
end

----------------------------------------------------------------- persistence (host): snapshots of levels it hasn't saved yet
local function slotName()
    -- EasyMultiSave's current slot (DrugGI.SaveSlotName can still hold the default "MySave")
    -- a property read (Core.saveSlot), not GetSlotInfoSaveGame: that loaded a save object from disk and passed an
    -- FString& out param through a Lua table on every call (this runs on every snapshot read/write)
    local s = Core.saveSlot() or "noslot"
    return (s ~= "" and s or "noslot"):gsub("[^%w_]", "_")
end
local function snapFile(lvl) return Core.DATA .. "world_" .. slotName() .. "_" .. lvl .. ".json" end
local function indexFile() return Core.DATA .. "world_" .. slotName() .. "_index.json" end
local function readIndex() return Core.readJson(indexFile()) or {} end
local function persistSnap(lvl, s)
    if not s or s.partial then return end
    Core.writeJson(snapFile(lvl), { o = s.o, p = s.p, d = s.d, t = s.t, src = s.src })
    local idx = readIndex(); idx[lvl] = true; Core.writeJson(indexFile(), idx)
    s.dirty = false
end
local function dropPersisted(lvl)
    os.remove(snapFile(lvl))
    local idx = readIndex()
    if idx[lvl] then idx[lvl] = nil; Core.writeJson(indexFile(), idx) end
end
local function loadPersisted(lvl)
    if not readIndex()[lvl] then return nil end
    return Core.readJson(snapFile(lvl))
end

local function saveGame()
    local gm = Core.gameManager()
    if gm then pcall(function() gm:SaveGame() end) end
end

----------------------------------------------------------------- authority / routing
local function ownerOf(lvl) return W.owners[lvl or W.lvl] end
local function isAuthority(lvl)
    lvl = lvl or W.lvl
    if not inSession() then return true end
    return W.owners[lvl] == MP.me
end
World.levelOwner = function(lvl) return ownerOf(lvl) end
World.isAuthority = isAuthority

local handlers = {}
-- host: deliver to a peer (itself included)
local function deliver(peer, msg)
    if peer == MP.me then
        local h = handlers[msg.t]
        if h then local ok, err = pcall(h, MP.me, msg); if not ok then log("local %s error: %s", msg.t, tostring(err)) end end
    else
        MP.send(peer, msg, true)
    end
end
local function toHost(msg)
    if isHost() then deliver(MP.me, msg) else MP.send(MP.hostId, msg, true) end
end
local function peersIn(lvl)
    local out = {}
    for peer, l in pairs(W.where) do if l == lvl then out[#out + 1] = peer end end
    table.sort(out, function(a, b) return (W.order[a] or 0) < (W.order[b] or 0) end)
    return out
end

local function setOwner(lvl, peer)
    if W.owners[lvl] == peer then return end
    W.owners[lvl] = peer
    log("owner of %s -> %s", lvl, tostring(peer))
    MP.broadcast({ t = "w_owner", lvl = lvl, owner = peer or false }, true)
end

local function authorityId(a)
    if isHost() then return fname(a) end
    return "j" .. tag() .. ":" .. fname(a)
end
local function newId(a)
    if isAuthority() then return authorityId(a) end
    return "t" .. tag() .. ":" .. fname(a)
end

----------------------------------------------------------------- the action pipeline (MP.action, actions.lua)
-- World kinds are written as { validate, apply, commit, broadcast, rollback } and registered with MP.action through
-- the adapter below:
--   authority = the level owner; entity = "w:<level>:<netId>" (versions, held deltas while I predict);
--   on the authority, my own action (the game already did it here) -> commit(args) -> op;
--   a request from another player -> validate(op) then apply(op) -> op (error = refusal);
--   delta = that op; onDelta = broadcast(op) on everyone in the level (the host also files it into its
--   snapshot of a level it is not in); rollback(args, reason) on the requester.
local Act = { kinds = {} }
World.actions = Act
local A -- MP.action

-- Reasons that mean "it was NOT done there" (safe to undo); a timeout ("No answer ...") may still be accepted late.
local function notDone(why)
    why = tostring(why or "")
    return not (why:find("No answer") or why:find("left") or why:find("session ended"))
end

local function onDeltaOp(op, ctx)
    if type(op) ~= "table" then return end
    if op.lvl ~= W.lvl or not W.ready then
        if isHost() and type(op.lvl) == "string" then
            local s = W.snaps[op.lvl]
            if not s then s = { o = {}, p = {}, d = {}, partial = true }; W.snaps[op.lvl] = s end
            applyOpToSnap(s, op)
        end
        return
    end
    local spec = Act.kinds[op.k]
    if not spec then return end
    W.applying = true
    local ok, err = pcall(spec.broadcast, op, ctx or {})
    W.applying = false
    if not ok then log("apply %s %s failed: %s", tostring(op.k), tostring(op.id), tostring(err)) end
    stats.ops = stats.ops + 1
    if op.ts and op.ts > 0 then
        log("applied %s %s%s: %d ms after the action", op.k, tostring(op.id), (ctx and ctx.own) and " (mine, confirmed)" or "", wallMs() - op.ts)
    end
end

function Act.define(kind, spec)
    Act.kinds[kind] = spec
end

local function register()
    A = MP and MP.action
    if not A then log("MP.action missing: world actions run locally only"); return end
    for kind, spec in pairs(Act.kinds) do
        A.define(kind, {
            authority = function(args) return ownerOf(args.lvl) end,
            entity = function(args)
                local id = args.id or args.tmp
                return id and ("w:" .. tostring(args.lvl) .. ":" .. tostring(id)) or nil
            end,
            validate = function(args, from)
                if from == MP.me then return true end
                if args.lvl ~= W.lvl or not W.synced then return false, "The level's owner is not there" end
                return spec.validate(args)
            end,
            apply = function(args, from)
                local op, why
                if from == MP.me then op = spec.commit(args)
                else
                    op, why = spec.apply(args)
                    if not op then error(why or "could not do that", 0) end
                    if args.ts and args.ts > 0 then
                        log("exec %s %s from %s: %d ms after the action", kind, tostring(op.id), tostring(from), wallMs() - args.ts)
                    end
                end
                if not op then error("nothing to do", 0) end
                op.k, op.lvl, op.ts = kind, args.lvl, args.ts
                op.tmp = op.tmp or args.tmp
                return op
            end,
            delta = function(_, result) return result end,
            onDelta = onDeltaOp,
            rollback = function(args, why, _, ctx)
                if ctx and ctx.levelGone then return end
                stats.rollbacks = stats.rollbacks + 1
                log("action %s %s rolled back: %s", kind, tostring(args.id or args.tmp), tostring(why))
                if spec.rollback then spec.rollback(args, why) end
            end,
            timeout = spec.timeout or 4000,
            quiet = true, -- each kind shows its own message
        })
    end
    log("%d world actions registered with MP.action", countKeys(Act.kinds))
end

-- The local player did something in the world (the game already ran it here). args is plain data (JSON).
function Act.run(kind, args, actor)
    args.k, args.lvl, args.ts = kind, args.lvl or W.lvl, args.ts or wallMs()
    if kind == "take" and valid(actor) then
        W.taking[args.id] = actor
        -- what this item was called while it lay in the world: its drop/put carries it, so every other machine
        -- brings back its parked copy (game data intact) instead of spawning a bare one (user test 21:08)
        W.carriedId = W.carriedId or {}
        W.carriedId[addr(actor)] = args.id
    end
    stats.reqs = stats.reqs + 1
    if not A then
        local spec = Act.kinds[kind]
        if spec then pcall(spec.commit, args) end
        return
    end
    A.run(kind, clean(args), function(ok)
        if ok and kind == "take" then W.taking[args.id] = nil end
    end)
end

----------------------------------------------------------------- action kinds
local function entry(id) local e = W.reg[W.alias[id] or id]; return e, W.alias[id] or id end

-- place: a new object (placed from a box / bought). Final transform comes from the game's PlaceObject.
Act.define("place", {
    commit = function(a) return { k = "place", id = a.id or a.tmp, c = a.c, x = a.x } end,
    validate = function(op)
        if op.lvl ~= W.lvl or not W.synced then return false, "authority not in the level" end
        if not resolveClass(op.c) then return false, "unknown class" end
        return true
    end,
    apply = function(op)
        local a = spawnActor(op.c, op.x, "o")
        if not a then return nil, "spawn failed" end
        local nid = authorityId(a)
        bind(nid, a, "o", op.x)
        W.alias[op.tmp] = nid
        return { k = "place", id = nid, c = op.c, x = op.x, tmp = op.tmp }
    end,
    broadcast = function(op)
        if op.tmp and W.reg[op.tmp] then rebind(op.tmp, op.id); return end
        local e = W.reg[op.id]
        if e and valid(e.a) then moveActor(e, op.x); return end
        local a = spawnActor(op.c, op.x, "o")
        if a then bind(op.id, a, "o", op.x) end
    end,
    -- the authority could not build it: it stays here (the next snapshot from the owner removes it)
    rollback = function(args) log("place %s refused by the owner", tostring(args.tmp)) end,
})

-- move: an existing object moved and/or rotated (final transform after PlaceObject).
Act.define("move", {
    commit = function(a) return { k = "move", id = a.id, x = a.x } end,
    validate = function(op)
        local e = entry(op.id)
        if not (e and valid(e.a)) then return false, "gone" end
        return true
    end,
    apply = function(op)
        local e, id = entry(op.id)
        moveActor(e, op.x)
        return { k = "move", id = id, x = op.x }
    end,
    broadcast = function(op, ctx)
        if ctx.own then return end -- my own move, confirmed: I may have moved it further since
        local e = W.reg[op.id]
        if e and valid(e.a) and not isMoving(e.a) then moveActor(e, op.x) end
    end,
    -- someone else removed it meanwhile: it is gone here too
    rollback = function(args, why)
        if why ~= "gone" then return end
        local e = W.reg[args.id]
        if e then destroyActor(e.a); unbind(args.id) end
    end,
})

-- del: sold / deleted by holding X / boxed up. The seller's game already credited the sale (money goes through
-- main.lua's money gate, once); receivers only remove the actor, never replay PreDestroyItem/AddMoney.
-- Race: two players sell the same object at once -> the second one is refused ("already sold") and that player's
-- credit is taken back (SpendMoney of the amount his money rose by), so the object is paid once.
local function myMoney()
    local m
    pcall(function() local v = Core.gameManager().Money; if type(v) == "number" then m = v end end)
    return m
end
local function takeBackSale(args, why, tries)
    tries = tries or 0
    local paid = tonumber(args.paid) or 0
    if paid <= 0 and args.m0 then
        local m = myMoney()
        if m then paid = m - args.m0 end
        if args.cap and paid > args.cap then paid = args.cap end
        -- a joiner's credit round-trips through the host (money gate -> host AddMoney -> state back), so the
        -- refusal can arrive before the money shows here: wait for it (up to ~4 s) instead of taking back 0
        if paid <= 0 and tries < 16 and inSession() then
            ExecuteWithDelay(250, function()
                local ok, err = pcall(takeBackSale, args, why, tries + 1)
                if not ok then log("take-back error: %s", tostring(err)) end
            end)
            return
        end
    end
    if paid <= 0 then log("sale of %s refused (%s): no credit to take back", tostring(args.id), tostring(why)); return end
    local gm = Core.gameManager()
    local lib = StaticFindObject("/Game/BP/Player/GameManager/GameManagerFunctions.Default__GameManagerFunctions_C")
    local ok = gm and lib and pcall(function() lib:SpendMoney(FText("Sale undone (already sold)"), math.tointeger(paid) or math.floor(paid), gm, {}) end)
    log("sale of %s refused (%s): took back %s (%s)", tostring(args.id), tostring(why), tostring(paid), ok and "ok" or "SpendMoney failed")
    if MP.event then MP.event("Already sold by the other player") end
end
-- registered items in or on an object (shelf sections, tables) go with it: unbound first, so the destroy is not
-- seen as a take by the diff
local function unbindContents(a)
    for _, c in ipairs(attachedTo(a)) do
        local id = W.byAddr[addr(c)]
        if id and W.reg[id] and W.reg[id].kind == "p" then unbind(id) end
    end
end
local function deleteObject(id, by)
    local e = W.reg[id]
    W.recentDel[id] = { by = by, t = now() }
    if not e then return end
    if valid(e.a) then unbindContents(e.a); destroyActor(e.a) end
    unbind(id)
end
local function soldByOther(id)
    local r = W.recentDel[id]
    return r and r.by ~= MP.me and now() - r.t < 10
end
Act.define("del", {
    commit = function(a)
        if soldByOther(a.id) then takeBackSale(a, "already sold"); return nil end
        W.recentDel[a.id] = { by = MP.me, t = now() }
        return { k = "del", id = a.id }
    end,
    validate = function(op)
        local _, id = entry(op.id)
        if not W.reg[id] and W.recentDel[id] and now() - W.recentDel[id].t < 10 then return false, "already sold" end
        return true
    end,
    apply = function(op)
        local _, id = entry(op.id)
        deleteObject(id, op.from or "remote")
        return { k = "del", id = id }
    end,
    broadcast = function(op, ctx)
        if ctx.own then return end
        deleteObject(op.id, ctx.by or "remote")
    end,
    rollback = function(args, why)
        if tostring(why):find("already sold") then takeBackSale(args, why) end
    end,
})

-- drop / put: an item from someone's hands appears in the level (floor, shelf section, or on an object).
local function appear(kind)
    return {
        commit = function(a) return { k = kind, id = a.id or a.tmp, c = a.c, x = a.x, e = a.e, s = a.s, v = a.v, was = a.was } end,
        validate = function(op)
            if op.lvl ~= W.lvl or not W.synced then return false, "authority not in the level" end
            if not resolveClass(op.c) then return false, "unknown class" end
            if type(op.s) == "table" then
                if op.s.sh and not World.actorOf(op.s.sh) then return false, "shelf gone" end
                if op.s.pa and not World.actorOf(op.s.pa) then return false, "object gone" end
            end
            return true
        end,
        apply = function(op)
            local a, why = materialize(op.tmp, op)
            if not a then return nil, why end
            local nid = authorityId(a)
            rebind(op.tmp, nid)
            W.alias[op.tmp] = nid
            return { k = kind, id = nid, c = op.c, x = op.x, e = op.e, s = op.s, tmp = op.tmp, v = op.v, was = op.was }
        end,
        broadcast = function(op, ctx)
            if op.tmp and W.reg[op.tmp] then rebind(op.tmp, op.id); return end
            local e = W.reg[op.id]
            if e and valid(e.a) then relocate(op.id, e, op); return end
            if ctx and ctx.own then
                -- My own drop/put, confirmed after I already picked the item up again (drop -> take within the
                -- round trip): it is in my hands, NOT on the floor. Spawning it here made a copy only I could see
                -- (Owen's 3 watering cans, 2026-12-19 18:46:57). Just learn its real id for my pending take.
                if op.tmp then
                    W.alias[op.tmp] = op.id
                    for ad, was in pairs(W.carriedId or {}) do if was == op.tmp then W.carriedId[ad] = op.id end end
                end
                log("%s %s (mine, confirmed): already back in my hands, nothing spawned", kind, tostring(op.id))
                return
            end
            local a, why = materialize(op.id, op)
            if not a then log("%s %s not shown here: %s", kind, op.id, tostring(why)) end
        end,
        -- container gone/full: the item goes back into my hands; a floor drop stays where it is.
        -- Not on a timeout: the owner may still accept it late (then it would exist twice).
        rollback = function(args, why)
            local e = W.reg[args.tmp]
            local a = e and e.a
            if args.s and valid(a) and notDone(why) then
                unbind(args.tmp)
                local back = returnToHands(a)
                log("put %s refused (%s): %s", tostring(args.tmp), tostring(why), back and "back in my hands" or "could not pick it up again")
                if MP.event then MP.event("Couldn't put that there (" .. tostring(why) .. ")") end
            end
        end,
    }
end
Act.define("drop", appear("drop"))
Act.define("put", appear("put"))

-- pmove: a level item changes place (shelf -> other section, shelf -> floor, settles after a drop).
Act.define("pmove", {
    commit = function(a) return { k = "pmove", id = a.id, x = a.x, s = a.s, c = a.c, e = a.e, v = a.v, r = a.r } end,
    validate = function(op)
        local e = entry(op.id)
        if not (e and valid(e.a)) or isHeld(e.a) then return false, "gone" end
        if type(op.s) == "table" and op.s.sh and not World.actorOf(op.s.sh) then return false, "shelf gone" end
        return true
    end,
    apply = function(op)
        local e, id = entry(op.id)
        if not relocate(id, e, op) then return nil, "could not move it" end
        local e2 = W.reg[id]
        return { k = "pmove", id = id, x = op.x, s = e2 and e2.s or nil, c = op.c, e = op.e, v = op.v, r = op.r }
    end,
    broadcast = function(op, ctx)
        local e = W.reg[op.id]
        if e and valid(e.a) then
            if isHeld(e.a) then return end
            -- my own move, confirmed: only correct it if the owner put it somewhere else (e.g. section was full)
            if ctx.own and locKey(type(op.s) == "table" and op.s or "floor") == e.lk then return end
            relocate(op.id, e, op)
        elseif op.c and not ctx.own then
            -- (my own move of an item I've since picked up again: it is in my hands, no copy here)
            materialize(op.id, op)
        end
    end,
    -- "gone": another player has it; my copy goes. Otherwise the owner's next snapshot puts it right.
    rollback = function(args, why)
        local e = W.reg[args.id]
        if why == "gone" and e then removeItem(e.a); unbind(args.id) end
    end,
})

-- take: an item from the floor / a shelf / an object into a player's hands. Take-once: the authority grants it
-- to the first request; a later one is refused and that player's copy is removed from his hands.
Act.define("take", {
    timeout = 8000, -- a timeout removes the item from my hands (never a duplicate); give the owner time
    commit = function(a) return { k = "take", id = a.id } end,
    validate = function(op)
        local e = entry(op.id)
        if not (e and valid(e.a)) then return false, "taken" end
        if isHeld(e.a) or isGhost(e.a) then return false, "taken" end
        return true
    end,
    apply = function(op)
        local e, id = entry(op.id)
        X.takeAway(id, e.a)
        unbind(id)
        return { k = "take", id = id }
    end,
    broadcast = function(op, ctx)
        W.taking[op.id] = nil
        if ctx.own then return end -- my own take, confirmed: the item is mine
        local e = W.reg[op.id]
        if not e then return end
        if valid(e.a) and isHeld(e.a) then
            log("take %s by %s: I hold it too -> mine is removed (first take wins)", op.id, tostring(ctx.by))
            -- I grabbed it in the same moment; the owner's take came first
            revokeHeld(e.a)
            if MP.event then MP.event("Someone else picked that up first") end
        else
            X.takeAway(op.id, e.a)
        end
        unbind(op.id)
    end,
    rollback = function(args, why)
        local a = W.taking[args.id]
        W.taking[args.id] = nil
        if valid(a) then
            revokeHeld(a)
            log("take of %s refused (%s): item removed from my hands", tostring(args.id), tostring(why))
            if MP.event then MP.event("Someone else picked that up first") end
        end
    end,
})

-- door: open/close state (players' interactions only; NPC auto-open by overlap stays local).
local doorActors = {}
applyDoor = function(id, open)
    local d = doorActors[id]
    if not (d and valid(d.a)) then
        doorActors = {}
        for _, x in ipairs(scanDoors()) do doorActors[doorId(x.a)] = x end
        d = doorActors[id]
    end
    W.doors[id] = open
    if not (d and valid(d.a)) then return false end
    if doorOpen(d.a, d.prop) == (open == true) then return true end
    W.applying = true
    local ok = pcall(function()
        if d.prop == "IsOpen" then d.a["Open/closeDoor"](d.a, open == true) else d.a["Open/close"](d.a, open == true) end
    end)
    if not ok then pcall(function() d.a:ToggleOpen() end) end
    W.applying = false
    return true
end
Act.define("door", {
    commit = function(a) W.doors[a.id] = a.o; return { k = "door", id = a.id, o = a.o } end,
    validate = function() return true end,
    apply = function(op) applyDoor(op.id, op.o); return { k = "door", id = op.id, o = op.o } end,
    broadcast = function(op) applyDoor(op.id, op.o) end,
    rollback = function() end,
})

-- trash: BP_Trash_C (bags/boxes lying around, level-placed, same save name everywhere). The game's cleanup (hold E,
-- HoldInteractComponent "Interact success") sets Removed? (saved), plays FX, hides it and turns collision off; it
-- pays nothing (no AddMoney/XP in BP_Trash). Shared as an action, first-wins: the authority accepts the first clean
-- of an id; a later one is refused (already gone there too, nothing to undo, no reward either way).
do
local TRASH = "BP_Trash_C"
local function trashId(a) return "trash:" .. tostring(levelOf(a)) .. "/" .. fname(a) end
local function trashRemoved(a) local r = false; pcall(function() r = a["Removed?"] == true end); return r end
local function scanTrash()
    local out = {}
    for _, a in ipairs(FindAllOf(TRASH) or {}) do
        if valid(a) and levelOf(a) and not fname(a):find("^Default__") then out[#out + 1] = a end
    end
    return out
end
local function applyTrash(id)
    W.trash[id] = W.trash[id] or "remote"
    local a = W.trashA[id]
    if not valid(a) then
        W.trashA = {}
        for _, x in ipairs(scanTrash()) do W.trashA[trashId(x)] = x end
        a = W.trashA[id]
    end
    if not valid(a) then return false end
    if trashRemoved(a) then return true end
    W.applying = true
    pcall(function() a["Removed?"] = true end)
    pcall(function() a:SetActorHiddenInGame(true) end)
    pcall(function() a:SetActorEnableCollision(false) end)
    W.applying = false
    log("trash %s cleaned here (mirrored)", id)
    return true
end
World.applyTrash = applyTrash
-- local cleanups: a trash actor that turned Removed? since the level was ready (baseline taken then)
-- The trash pieces of a level are found once and reused: FindAllOf every 0.6 s cost ~6 ms per call (it walks every
-- object in the game: the same kind of scan that crashed Brady's game, 2026-12-20). Rescanned every 10 s.
local trashCache = { list = nil, at = -100, lvl = nil }
local function cachedTrash()
    if trashCache.list and trashCache.lvl == W.lvl and now() - trashCache.at < 10 then
        local keep = {}
        for _, a in ipairs(trashCache.list) do if valid(a) then keep[#keep + 1] = a end end
        trashCache.list = keep
        return keep
    end
    trashCache.list, trashCache.at, trashCache.lvl = scanTrash(), now(), W.lvl
    return trashCache.list
end
local function checkTrash()
    local list = cachedTrash()
    if not W.trashBase then
        W.trashBase = true
        for _, a in ipairs(list) do local id = trashId(a); W.trashA[id] = a; if trashRemoved(a) then W.trash[id] = W.trash[id] or "save" end end
        log("trash: %d in the level (%d already cleaned)", #list, countKeys(W.trash))
        return
    end
    for _, a in ipairs(list) do
        local id = trashId(a)
        W.trashA[id] = a
        if not W.trash[id] and trashRemoved(a) then
            W.trash[id] = MP.me or "me"
            log("trash %s cleaned by me", id)
            Act.run("trash", { id = id })
        end
    end
end
Act.define("trash", {
    commit = function(a) return { k = "trash", id = a.id } end,
    validate = function(op)
        local by = W.trash[op.id]
        if by and by ~= "save" and by ~= op.from then
            -- cleaned here already (by me or someone else first): refuse the second clean
            local a = W.trashA[op.id]
            if valid(a) and trashRemoved(a) then return false, "already cleaned" end
        end
        return true
    end,
    apply = function(op) applyTrash(op.id); return { k = "trash", id = op.id } end,
    broadcast = function(op, ctx) if not ctx.own then applyTrash(op.id) end end,
    rollback = function(args, why) log("trash %s: %s (it is gone for everyone)", tostring(args.id), tostring(why)) end,
})

    X.checkTrash = checkTrash
end

----------------------------------------------------------------- level presence (host)
local function snapUsable(s) return s and not s.partial end

local function sendSnap(peer, lvl, s)
    if snapUsable(s) then deliver(peer, { t = "w_snap", lvl = lvl, s = { o = s.o, p = s.p, d = s.d, t = s.t } })
    else deliver(peer, { t = "w_snap", lvl = lvl, none = true }) end
end

-- Items I picked up before my level was synced: the level's state still has them where they were, so everyone else
-- still sees them there. Taken now, as if picked up this moment (the take pipeline decides first-wins).
function X.takeCarried(st)
    if not (st and st.carriedIds) then return end
    for _, id in ipairs(st.carriedIds) do
        log("take %s: picked up before the level was synced, sent now", id)
        Act.run("take", { id = id })
    end
end

-- Host takes a level over (it entered; the joiner owner pushed its latest state).
local function hostTakeOver(lvl, s)
    if W.lvl ~= lvl then return end
    local usable = snapUsable(s)
    local st
    if usable then st = reconcile(s) end
    setOwner(lvl, MP.me)
    W.synced, W.handover = true, nil
    log("level %s synced (host)", lvl)
    X.takeCarried(st)
    EV.kickAt[#EV.kickAt + 1] = now() -- whatever happened before the sync: checked on the next fast tick
    W.snaps[lvl] = buildSnap(); W.snaps[lvl].src = MP.me
    if usable then
        dropPersisted(lvl)
        saveGame() -- the master save now holds what the players built while the host was away
    end
end

local function reassign(lvl)
    local list = peersIn(lvl)
    setOwner(lvl, list[1])
end

local function hostLeft(peer, lvl)
    if W.owners[lvl] == peer then reassign(lvl) end
end

local function hostEnter(peer, lvl)
    local prev = W.where[peer]
    W.seq = W.seq + 1
    W.where[peer], W.order[peer] = lvl, W.seq
    if prev and prev ~= lvl then hostLeft(peer, prev) end
    if prev and prev ~= lvl and peer == MP.me then
        local s = W.snaps[prev]
        if s then persistSnap(prev, s) end
    end
    local owner = W.owners[lvl]
    local ownerHere = owner and W.where[owner] == lvl and owner ~= peer
    if peer == MP.me then
        if ownerHere then
            W.handover = lvl
            W.waiters[lvl] = W.waiters[lvl] or {}
            table.insert(W.waiters[lvl], MP.me)
            MP.send(owner, { t = "w_pull", lvl = lvl }, true)
            log("taking over %s from %s", lvl, owner)
        else
            hostTakeOver(lvl, W.snaps[lvl] or loadPersisted(lvl))
        end
        return
    end
    if not ownerHere then setOwner(lvl, peer); owner = peer end
    if owner == MP.me then
        sendSnap(peer, lvl, buildSnap())
    elseif owner == peer then
        local s = W.snaps[lvl] or loadPersisted(lvl)
        W.snaps[lvl] = s
        sendSnap(peer, lvl, s)
    else
        W.waiters[lvl] = W.waiters[lvl] or {}
        table.insert(W.waiters[lvl], peer)
        MP.send(owner, { t = "w_pull", lvl = lvl }, true)
    end
end

----------------------------------------------------------------- messages
function handlers.w_enter(from, m)
    if not isHost() or type(m.lvl) ~= "string" then return end
    hostEnter(from, m.lvl)
end

function handlers.w_owner(_, m)
    if isHost() then return end
    W.owners[m.lvl] = m.owner or nil
    log("owner of %s is %s", tostring(m.lvl), tostring(m.owner))
end

function handlers.w_owners(_, m)
    if isHost() or type(m.map) ~= "table" then return end
    W.owners = m.map
end

function handlers.w_snap(_, m)
    if m.lvl ~= W.lvl or not W.ready then return end
    local st
    if not m.none and m.s then st = reconcile(m.s) else log("no stored state for %s; save copy is current", tostring(m.lvl)) end
    W.synced = true
    log("level %s synced", tostring(m.lvl))
    X.takeCarried(st)
    -- every shelf's menu list rebuilt from what is really on it (after a join and after a sanity resync)
    W.resyncFix = nil
    ExecuteWithDelay(400, function() ExecuteInGameThread(function() pcall(X.fixAllSections, "sync") end) end)
    EV.kickAt[#EV.kickAt + 1] = now()
    if not isHost() and W.owners[W.lvl] == MP.me then
        MP.send(MP.hostId, { t = "w_push", lvl = W.lvl, s = buildSnap() }, true) -- base for the host's copy
    end
end

----------------------------------------------------------------- sanity check: the level's owner sends a digest of
-- where every item is (id -> place key) every DIG_EVERY s. A player whose copy disagrees for two digests in a row
-- (so not just an action in flight) asks for the owner's full state and reconciles to it: missing items appear,
-- extra ones go, wrong shelf slots move, and every shelf's menu list is rebuilt. (User 2026-12-18 22:08: shelf
-- ghost slots and an item showing on one side only; the fix is to converge, not to chase each case.)
W.DIG_EVERY = 6
function X.digest()
    local p, n = {}, 0
    for id, e in pairs(W.reg) do
        if e.kind == "p" and valid(e.a) and not isHeld(e.a) then p[id] = e.lk or "f"; n = n + 1 end
    end
    return p, n
end
function X.sendDigest()
    if not (W.lvl and W.ready and W.synced) or W.owners[W.lvl] ~= MP.me then return end
    local p, n = X.digest()
    MP.toAll({ t = "w_dig", lvl = W.lvl, p = p, n = n }, nil, true)
end
function handlers.w_dig(from, m)
    if m.lvl ~= W.lvl or not (W.ready and W.synced) or W.owners[W.lvl] ~= from or type(m.p) ~= "table" then return end
    local mine = X.digest()
    local bad, why = {}, nil
    local function busy(id)
        local e = W.reg[id]
        return W.taking[id] ~= nil or (e and e.addr and (EV.dropped[e.addr] or EV.placed[e.addr])) or W.parked[id] ~= nil
    end
    for id, lk in pairs(m.p) do
        local id2 = W.alias[id] or id
        local my = mine[id] or mine[id2]
        if not my then if not busy(id) then bad[id] = "missing"; why = why or ("missing " .. id) end
        elseif my ~= lk and lk ~= "f" and not busy(id) then bad[id] = "place"; why = why or ("wrong place " .. id) end
    end
    for id in pairs(mine) do
        if m.p[id] == nil and not busy(id) then
            local known = false
            for a, b in pairs(W.alias) do if b == id and m.p[a] then known = true end end
            if not known then bad[id] = "extra"; why = why or ("extra " .. id) end
        end
    end
    local key = {}
    for id, k in pairs(bad) do key[#key + 1] = id .. "=" .. k end
    table.sort(key)
    key = table.concat(key, ",")
    if key == "" then W.digBad = nil; return end
    if W.digBad ~= key then W.digBad = key; return end -- first sighting: could be in flight, look again next time
    W.digBad = nil
    if W.lastResync and now() - W.lastResync < 30 then return end
    W.lastResync = now()
    local nb = 0
    for _ in pairs(bad) do nb = nb + 1 end
    log("sanity check: my copy of %s differs from %s's (%d items, e.g. %s) -> resync", W.lvl, tostring(from), nb, tostring(why))
    W.resyncFix = true
    MP.send(MP.hostId, { t = "w_enter", lvl = W.lvl }, true)
end

function handlers.w_pull(_, m)
    if W.lvl == m.lvl and W.ready and W.synced then
        toHost({ t = "w_push", lvl = m.lvl, s = buildSnap() })
    else
        toHost({ t = "w_push", lvl = m.lvl })
    end
end

function handlers.w_push(from, m)
    if not isHost() then return end
    local lvl = m.lvl
    if W.owners[lvl] ~= from then log("push for %s from non-owner %s ignored", tostring(lvl), tostring(from)); return end
    if m.s then
        m.s.src = from
        W.snaps[lvl] = m.s
        if W.where[MP.me] ~= lvl then persistSnap(lvl, m.s) end
    end
    local waiters = W.waiters[lvl] or {}
    W.waiters[lvl] = nil
    for _, peer in ipairs(waiters) do
        if peer == MP.me then
            if W.handover == lvl then hostTakeOver(lvl, W.snaps[lvl]) end
        elseif W.where[peer] == lvl then
            sendSnap(peer, lvl, W.snaps[lvl])
        end
    end
end

----------------------------------------------------------------- local change detection
-- safety: true for the periodic safety-net pass (counts settle scans); false for an event-driven pass.
local function diff(safety)
    local lvl = W.lvl
    local seen = {}
    local auth = isAuthority()
    refreshMine()
    -- placed objects
    for _, a in ipairs(scanObjects(lvl)) do
        local ad = addr(a)
        if not isGhost(a) then
            seen[ad] = true
            local id = W.byAddr[ad]
            if not isMoving(a) then
                if not id then
                    -- only after the game finished placing it (PlaceObject event), or when it has stood still for a while
                    if safety then W.pendObj[ad] = (W.pendObj[ad] or 0) + 1 end
                    if EV.placed[ad] or (W.pendObj[ad] or 0) >= OBJ_SETTLE then
                        W.pendObj[ad], EV.placed[ad] = nil, nil
                        local nid = newId(a)
                        local e = bind(nid, a, "o")
                        local args = { c = e.c, x = e.x }
                        if auth then args.id = nid else args.tmp = nid end
                        Act.run("place", args, a)
                        watch(nid)
                    end
                else
                    local e = W.reg[id]
                    local x = readXf(a)
                    if xfDiffers(e.x, x) then
                        e.x = x
                        Act.run("move", { id = id, x = x }, a)
                        watch(id)
                    end
                    EV.placed[ad] = nil
                end
            end
        end
    end
    for ad in pairs(W.pendObj) do if not seen[ad] then W.pendObj[ad] = nil end end
    -- items
    local settling = {}
    for _, a in ipairs(scanPickups(lvl)) do
        local ad = addr(a)
        local id = W.byAddr[ad]
        local L = locOf(a)
        if L == "unknown" then
            if id then seen[ad] = true end -- e.g. in a vehicle: leave it alone
        elseif inWorld(L) then
            seen[ad] = true
            local lk = locKey(L)
            local s = type(L) == "table" and L or nil
            if not id then
                local share = s ~= nil or (EV.dropped[ad] ~= nil and not (EV.uiMove and now() < EV.uiMove))
                -- new to the level without a drop (bought / delivered / spawned by the game): shared as soon as it
                -- has existed K.FRESH_S (thumbnail and hotbar-icon copies die or sit at the origin before that)
                local fr = EV.fresh[ad]
                if not share and fr and now() - fr >= K.FRESH_S then share = true end
                -- a bag that just came out of packing (BagUpDrug a moment ago): shared at once, not after the
                -- settle time (it took 0.5-1 s to show on the partner's table, user 22:08)
                if not share and EV.lastBag and now() - EV.lastBag.at < 2 then
                    local nm = fname(a)
                    -- (only once its contents are filled in, so the partner gets the real bag)
                    if nm:find("Baggie_C") and not nm:find("Box") and X.exportCS(a) then share = true end
                end
                if not share then
                    settling[ad] = true
                    if safety then W.pending[ad] = (W.pending[ad] or 0) + 1 end
                    share = (W.pending[ad] or 0) >= PICKUP_SETTLE
                end
                if share then
                    W.pending[ad], EV.dropped[ad], EV.fresh[ad] = nil, nil, nil
                    local nid = newId(a)
                    local e = bind(nid, a, "p")
                    e.lk, e.s = lk, s
                    local args = { c = e.c, x = e.x, e = extraOf(a), s = s }
                    -- a baggie I just bagged: tell the partner which table row it came from (X.bagDonor)
                    local lb = EV.lastBag
                    if lb and lb.key and now() - lb.at < 3 and args.e and e.c and e.c:find("Baggie_C") and not e.c:find("Box") then
                        args.e.bag = { k = lb.key, t = W.byAddr[lb.ad] }
                    end
                    if not s then args.v = X.readVel(a) end
                    if auth then args.id = nid else args.tmp = nid end
                    if W.carriedId and W.carriedId[ad] then args.was = W.carriedId[ad]; W.carriedId[ad] = nil end
                    Act.run(s and "put" or "drop", args, a)
                    if not s then watch(nid) end
                end
            elseif not W.reg[id] then
                -- stale address entry (its id was unbound/rebound by an op this tick): forget it, next tick sees the
                -- actor as new. (This was a tick error on Owen's side, 2026-12-19 18:47:41: the rest of that tick -
                -- takes included - never ran.)
                W.byAddr[ad] = nil
            else
                local e = W.reg[id]
                if e.lk ~= lk then
                    e.lk, e.s, e.x = lk, s, readXf(a)
                    Act.run("pmove", { id = id, x = e.x, s = s, c = e.c, e = extraOf(a), v = (not s) and X.readVel(a) or nil }, a)
                    if not s then watch(id) end
                elseif EV.dropped[ad] then
                    EV.dropped[ad] = nil
                    watch(id)
                end
            end
        end
    end
    for ad in pairs(W.pending) do if not settling[ad] then W.pending[ad] = nil end end
    -- many actors gone at once = their level is unloading, not players deleting things: purge, send nothing
    local dead = 0
    for _, e in pairs(W.reg) do if e.kind ~= "d" and not valid(e.a) then dead = dead + 1 end end
    if dead >= 3 then
        local n = 0
        for id, e in pairs(W.reg) do if e.kind ~= "d" and not valid(e.a) then unbind(id); n = n + 1 end end
        log("%d registered actors of %s vanished at once (level unloading): purged", n, tostring(lvl))
        return
    end
    -- gone: destroyed objects, items taken into hands (or used up)
    for id, e in pairs(W.reg) do
        if e.kind ~= "d" and not seen[e.addr] then
            local alive = valid(e.a) and not isGhost(e.a)
            if e.kind == "o" then
                if not alive then
                    -- a sale: what my money rose by since just before the hold-X (taken back if the sale loses a race)
                    local args = { id = id }
                    local dm = EV.delMoney and EV.delMoney[e.addr]
                    if dm and dm.m0 then
                        local m = myMoney()
                        args.m0, args.cap = dm.m0, dm.cap
                        if m and m > dm.m0 then args.paid = m - dm.m0 end
                        EV.delMoney[e.addr] = nil
                    end
                    if valid(e.a) then unbindContents(e.a) end
                    unbind(id)
                    Act.run("del", args)
                end
            else
                unbind(id)
                log("item %s taken (%s)", id, alive and (isHeld(e.a) and "now carried" or "moved off") or "gone")
                -- main.lua's join pass ("remove the host's items from my hotbar") must never take this one
                if alive and e.addr then MP.pickedUp = MP.pickedUp or {}; MP.pickedUp[e.addr] = true end
                Act.run("take", { id = id }, alive and e.a or nil)
            end
        end
    end
end

-- Doors touched by a player (hook): send the new state when it changed.
local doorTouched = {}
local function checkDoors()
    if not next(doorTouched) then return end
    local list = doorTouched
    doorTouched = {}
    for _, d in pairs(list) do
        if valid(d.a) then
            local id = doorId(d.a)
            local o = doorOpen(d.a, d.prop)
            doorActors[id] = d
            if W.doors[id] ~= o then
                W.doors[id] = o
                Act.run("door", { id = id, o = o })
            end
        end
    end
end

-- Follow a just dropped/placed actor for a moment: the game finishes it (snap, lerp to the floor) after the event.
local function checkWatches()
    local t = now()
    for id, w in pairs(W.watch) do
        if t > w.untilT then W.watch[id] = nil
        elseif t >= w.nextT then
            w.nextT = t + 0.2
            local e = W.reg[id]
            if not (e and valid(e.a)) then W.watch[id] = nil
            elseif e.kind == "o" then
                if not isMoving(e.a) then
                    local x = readXf(e.a)
                    if xfDiffers(e.x, x) then e.x = x; Act.run("move", { id = id, x = x }, e.a) end
                end
            elseif e.lk == "f" and not isHeld(e.a) then
                -- physics replay: nothing while it falls (everyone else simulates the same fall); once it rests
                -- (slow twice in a row) or after K.REST_MAX_S, one final transform
                w.nextT = t + 0.1
                if t - w.t0 < K.REST_MAX_S then w.untilT = t + 1 end
                local sp = X.speedOf(e.a)
                w.slow = (sp < K.REST_V) and (w.slow or 0) + 1 or 0
                if w.slow >= 2 or t - w.t0 >= K.REST_MAX_S then
                    W.watch[id] = nil
                    local x = readXf(e.a)
                    if xfDiffers(e.x, x) or not w.sent then
                        e.x = x
                        log("rest %s: at %.0f,%.0f,%.0f after %.2f s (sent once)", id, x[1], x[2], x[3], t - w.t0)
                        Act.run("pmove", { id = id, x = x, c = e.c, r = 1 }, e.a)
                    end
                end
            end
        end
    end
end

----------------------------------------------------------------- game events (hooks)
-- Every hook only notes what happened and asks for an immediate check on the next fast tick (the game finishes
-- its own work first: snap, attach, organize). Checks run again shortly after for slow finishers.
local function kick(delay) EV.kickAt[#EV.kickAt + 1] = now() + (delay or 0) end
local function hookActive() return inSession() and W.ready and W.synced and not W.applying end

local OBJ = "/Game/BP/BuildingItems/Object_base.Object_base_C"
local PICK = "/Game/BP/PickupItems/PickupItem_Base.PickupItem_Base_C"
local PC = "/Game/BP/Player/PlayerCharacter.Playercharacter_C"
local SEC = "/Game/UI/New/Shelf/BP_ShelfStorageSection.BP_ShelfStorageSection_C"
local PLACE_CLASSES = {
    OBJ,
    "/Game/BP/Drugs/BP_ChoppingTable_base.BP_ChoppingTable_base_C",
    "/Game/BP/Drugs/BP_DealingTable.BP_DealingTable_C",
    "/Game/BP/Drugs/Weed/BP_Object_WeedPlot.BP_Object_WeedPlot_C",
    "/Game/BP/Drugs/Weed/Breeding/BP_WeedBreedingTable.BP_WeedBreedingTable_C",
    "/Game/BP/Drugs/Weed/PlanterBoxes/BP_Weedbucket.BP_Weedbucket_C",
    "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_1x3.BP_WeedPlanter_1x3_C",
    "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_1x4.BP_WeedPlanter_1x4_C",
    "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_2x3.BP_WeedPlanter_2x3_C",
    "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_2x4.BP_WeedPlanter_2x4_C",
    "/Game/BP/Drugs/Weed/PlanterBoxes/BP_WeedPlanter_2x6.BP_WeedPlanter_2x6_C",
    "/Game/BP/Drugs/Weed/Fans/Object_Fan_base.Object_Fan_base_C",
    "/Game/BP/Drugs/Weed/GrowLights/Object_Growlight_Base.Object_Growlight_Base_C",
    "/Game/BP/Drugs/Weed/GrowLights/Object_Growlight_Precision_Tier1.Object_Growlight_Precision_Tier1_C",
    "/Game/BP/Drugs/Weed/GrowLights/Object_Growlight_Precision_Tier2.Object_Growlight_Precision_Tier2_C",
    "/Game/BP/Drugs/Weed/GrowLights/Object_Growlight_Precision_Tier3.Object_Growlight_Precision_Tier3_C",
    "/Game/BP/BuildingItems/Object_ResearchTable.Object_ResearchTable_C",
    "/Game/BP/Drugs/Weed/Sprinklers/Object_Sprinkler.Object_Sprinkler_C",
    "/Game/BP/Workers_New/Object_WorkerLocker.Object_WorkerLocker_C",
}
-- { function path, what, which object (0 = self, 1 = first parameter) }
local HOOKS = {}
for _, c in ipairs(PLACE_CLASSES) do HOOKS[#HOOKS + 1] = { c .. ":PlaceObject", "place", 0 } end
for _, h in ipairs({
    { OBJ .. ":PreDestroyItem", "del", 0 },
    { "/Game/BP/Player/GameManager/GameManager.GameManager_C:SaveGame", "save", 0 }, -- parked copies never get saved
    -- bagging at a packing table: which drug row the next new baggie came from (the partner bags its own, see X.bagDonor)
    { "/Game/BP/Drugs/BP_ChoppingTable_base.BP_ChoppingTable_base_C:BagUpDrug", "bag", 0 },
    { "/Game/BP/BuildingItems/Shelf/BP_Shelf_Base.BP_Shelf_Base_C:PreDestroyItem", "del", 0 },
    { "/Game/BP/Workers_New/Object_WorkerLocker.Object_WorkerLocker_C:PreDestroyItem", "del", 0 },
    { OBJ .. ":BoxUpObject", "del", 0 },
    { OBJ .. ":CancelPlacement", "cancelplace", 0 }, -- placement ghost ends (onHook turns it into a touch)
    { PICK .. ":DropItem", "drop", 0 },
    { PICK .. ":ForceDrop", "drop", 0 },
    { PICK .. ":TraceDrop", "drop", 0 },
    { PICK .. ":DropItemInterface", "touch", 1 },
    { PICK .. ":PickupItem", "touch", 0 },
    { PICK .. ":OnPlayerPickUpItem", "touch", 1 },
    { PICK .. ":OnPickupInteract", "touch", 1 },
    { "/Game/BP/Drugs/Item_1gBaggie.Item_1gBaggie_C:PickupItem", "touch", 0 },
    { PC .. ":DropItemInHotbarSlot", "hbdrop", 1 },
    { PC .. ":OnPickupInteract", "touch", 1 },
    { PC .. ":Pick Up Item in Hotbar Slot", "touch", 1 },
    { PC .. ":InstantMoveItemsToHotbar", "touch", 0 },
    { PC .. ":OnAddItemsToHotbar", "touch", 0 },
    { PC .. ":SetItemsInHotbarSlot", "touch", 0 },
    { PC .. ":DeleteItemFromHotbar", "touch", 0 },
    { SEC .. ":AddItemToShelf", "touch", 1 },
    { SEC .. ":SetSectionInventory", "touch", 0 },
    { SEC .. ":OrganizeItems", "touch", 0 },
    -- the shelf UI (left click on a shelf): a slot widget puts the dragged stack into its section / takes it out
    { "/Game/UI/New/Shelf/UI_InventorySlot.UI_InventorySlot_C:AddItemsToShelfSection", "touch", 0 },
    { "/Game/UI/New/Shelf/UI_InventorySlot.UI_InventorySlot_C:InstantMoveToHotbarSlot", "touch", 0 },
    { "/Game/UI/New/Shelf/UI_InventorySlot.UI_InventorySlot_C:OnRemoveItemsFromSlot", "touch", 0 },
    -- shift+click on a hotbar slot inside the shelf UI: the stack moves into the shelf (never a drop)
    { "/Game/UI/Hotbar/UI_HotbarChild.UI_HotbarChild_C:InstantMoveToInventory", "uimove", 0 },
    { "/Game/UI/Hotbar/UI_HotbarChild.UI_HotbarChild_C:OnDrop", "uimove", 0 },
    { "/Game/BP/BuildingBP/BP_Door.BP_Door_C:Interact", "door", 0 },
    { "/Game/BP/BuildingBP/GarageDoor.GarageDoor_C:Interact", "door", 0 },
    { "/Game/BP/BuildingBP/GarageDoor.GarageDoor_C:ToggleOpen", "door", 0 },
    { "/Game/BP/BuildingBP/BP_GarageDoor_Locked.BP_GarageDoor_Locked_C:Interact", "door", 0 },
}) do HOOKS[#HOOKS + 1] = h end

----------------------------------------------------------------- placement, live (the green ghost)
-- While a player places a building item (a new one from a box, or a placed object picked up to move it), the game
-- holds that Object_base actor as gm.HoldingItem and draws it with Mat_Transparent_Green/Red until PlaceObject or
-- CancelPlacement. Everyone else sees it live:
--   placer:  "w_plc start" { id = netId when moving an existing object, d = its mesh parts, x } (reliable), then
--            "xf" { x } at ~15 Hz while it moves (unreliable), then "end" { r = "place"|"cancel", x } (reliable).
--            Moving an existing object first takes the MP.lock "mv:<netId>": if someone else has it, the game's
--            CancelPlacement puts it back and a red-X toast says "Being moved by <name>".
--   others:  the existing object is hidden (and its collision off) while it is carried; a translucent copy of its
--            meshes in the game's own Mat_Transparent_Green follows the placer's ghost (eased every frame). On place
--            the object is shown at its new spot (the "move" action confirms the same transform); on cancel it is
--            shown where it was. The placer's avatar holds nothing meanwhile (puppets.describeHeld).
local GHOST_MAT = "/Game/Materials/transparent/Mat_Transparent_Green.Mat_Transparent_Green"
local GHOST_BAD = "/Game/Materials/transparent/Mat_Transparent_Red.Mat_Transparent_Red" -- the game's "can't place here"
-- the placer's game says whether the spot is valid (Object_base.CanPlaceObject?, what picks green/red there)
local function canPlace(a) local ok = true; pcall(function() ok = a["CanPlaceObject?"] ~= false end); return ok end
-- a transform from the wire: 6 (or 9) finite numbers inside the map
local function saneXf(x)
    if type(x) ~= "table" then return false end
    for i = 1, 6 do local v = x[i]; if type(v) ~= "number" or v ~= v or math.abs(v) > 1e6 then return false end end
    return true
end
local PL = { mine = nil, remote = {}, denied = {}, last = 0, placedAt = {} }
World.placing = PL
local function Pup() return package.loaded["puppets"] end
local function peerLabel(peer)
    if peer == MP.me then return MP.myName or "you" end
    local p = MP.peers and MP.peers[peer]
    return (p and p.name) or "your partner"
end
local function qmulW(a, b)
    return { X = a.W * b.X + a.X * b.W + a.Y * b.Z - a.Z * b.Y, Y = a.W * b.Y - a.X * b.Z + a.Y * b.W + a.Z * b.X,
             Z = a.W * b.Z + a.X * b.Y - a.Y * b.X + a.Z * b.W, W = a.W * b.W - a.X * b.X - a.Y * b.Y - a.Z * b.Z }
end
local function qrotW(q, v)
    local tx, ty, tz = 2 * (q.Y * v.Z - q.Z * v.Y), 2 * (q.Z * v.X - q.X * v.Z), 2 * (q.X * v.Y - q.Y * v.X)
    return { X = v.X + q.W * tx + (q.Y * tz - q.Z * ty), Y = v.Y + q.W * ty + (q.Z * tx - q.X * tz),
             Z = v.Z + q.W * tz + (q.X * ty - q.Y * tx) }
end
local function nums(s) local o = {}; for v in tostring(s or ""):gmatch("[^,]+") do o[#o + 1] = tonumber(v) or 0 end; return o end
local function isPlaceable(a)
    local P = Pup()
    if not (P and P.isPlacing) then return false end
    local ok, r = pcall(P.isPlacing, a)
    return ok and r == true
end
local function placingSend(m, reliable)
    m.t, m.lvl = "w_plc", W.lvl
    if MP.toAll then MP.toAll(m, nil, reliable) end
end

-- receiver: translucent copy of the parts ("v2#<cls>#mesh|x,y,z|qx,qy,qz,qw|sx,sy,sz|...;...")
local function ghostBuild(desc, ok)
    local parts = {}
    local body = tostring(desc or ""):match("^v2#[^#]*#(.*)$")
    if not body or body == "" then return parts end
    local gps, pc = Core.gameplayStatics(), Core.playerController()
    local cls = Core.find("/Script/Engine.StaticMeshActor")
    local mat = Core.load(ok == false and GHOST_BAD or GHOST_MAT)
    if not (gps and pc and cls) then return parts end
    for part in body:gmatch("[^;]+") do
        if #parts >= 24 then break end
        local f = {}
        for v in (part .. "|"):gmatch("([^|]*)|") do f[#f + 1] = v end
        local mesh = f[1] and f[1] ~= "" and Core.load(f[1])
        if mesh then
            pcall(function()
                local t = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = -100000 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
                local a = gps:BeginDeferredActorSpawnFromClass(pc, cls, t, 1, nil, 0)
                gps:FinishSpawningActor(a, t, 0)
                local smc = a.StaticMeshComponent
                smc:SetMobility(2)
                smc:SetStaticMesh(mesh)
                smc:SetCollisionEnabled(0)
                pcall(function() smc:SetCastShadow(false) end)
                if mat then
                    local n = 1
                    pcall(function() n = smc:GetNumMaterials() end)
                    for i = 0, math.max(1, n) - 1 do pcall(function() smc:SetMaterial(i, mat) end) end
                end
                a:SetActorEnableCollision(false)
                local q = nums(f[3]); local s = nums(f[4]); local l = nums(f[2])
                parts[#parts + 1] = { a = a, rel = { X = l[1] or 0, Y = l[2] or 0, Z = l[3] or 0 },
                    q = { X = q[1] or 0, Y = q[2] or 0, Z = q[3] or 0, W = q[4] or 1 },
                    s = { X = s[1] or 1, Y = s[2] or 1, Z = s[3] or 1 } }
            end)
        end
    end
    return parts
end
local function ghostPlace(R, x)
    local Q = quat(x[4], x[5], x[6])
    for _, pt in ipairs(R.parts) do
        local wl = qrotW(Q, pt.rel)
        pcall(function()
            pt.a:K2_SetActorTransform({ Rotation = qmulW(Q, pt.q), Translation = { X = x[1] + wl.X, Y = x[2] + wl.Y, Z = x[3] + wl.Z },
                Scale3D = pt.s }, false, {}, true)
        end)
    end
end
local function ghostColour(R, ok)
    ok = ok ~= false
    if R.ok == ok then return end
    R.ok = ok
    log("placing: partner's ghost now %s", ok and "green" or "RED")
    local mat = Core.load(ok and GHOST_MAT or GHOST_BAD)
    if not mat then return end
    for _, pt in ipairs(R.parts or {}) do
        pcall(function()
            local smc = pt.a.StaticMeshComponent
            local n = 1
            pcall(function() n = smc:GetNumMaterials() end)
            for i = 0, math.max(1, n) - 1 do smc:SetMaterial(i, mat) end
        end)
    end
end
local function ghostDestroy(R)
    for _, pt in ipairs(R.parts or {}) do if valid(pt.a) then pcall(function() pt.a:K2_DestroyActor() end) end end
    R.parts = {}
end
local function showObject(e, on)
    if not (e and valid(e.a)) then return end
    pcall(function() e.a:SetActorHiddenInGame(not on) end)
    pcall(function() e.a:SetActorEnableCollision(on) end)
end
local function myPlacingActorIs(a)
    local m = PL.mine
    return m ~= nil and valid(a) and m.ad == addr(a)
end
local function remoteEnd(from, r, x)
    local R = PL.remote[from]
    if not R then return end
    PL.remote[from] = nil
    if R.e and not myPlacingActorIs(R.e.a) then
        if r == "place" and saneXf(x) then moveActor(R.e, x) end
        showObject(R.e, true)
    end
    if r == "place" and not R.e then
        -- a new object: keep the ghost a moment, until the "place" action spawns the real one
        PL.fading = PL.fading or {}
        PL.fading[#PL.fading + 1] = { R = R, at = now() + 0.8 }
    else
        ghostDestroy(R)
    end
end
function handlers.w_plc(from, m)
    if from == MP.me then return end
    if m.s == "end" then PL.endAt = PL.endAt or {}; PL.endAt[from] = now(); remoteEnd(from, m.r, m.x); return end
    if m.lvl ~= W.lvl or not W.ready then return end
    if m.s == "start" then
        -- the placer repeats "start" every 2 s (a joiner that wasn't ready for the first one missed the whole move,
        -- user test 2026-12-18 20:05): a repeat of the move I already show only refreshes it
        local R0 = PL.remote[from]
        -- (a late repeat overtaken by the reliable "end": the move is over, don't bring the ghost back)
        if m.re and not R0 and PL.endAt and PL.endAt[from] and now() - PL.endAt[from] < 1.5 then return end
        if m.re and R0 and R0.id == m.id then
            if saneXf(m.x) then R0.x, R0.at = m.x, now() end
            if m.ok ~= nil then ghostColour(R0, m.ok) end
            return
        end
        remoteEnd(from, "cancel")
        local R = { parts = {}, x = m.x, cur = m.x, at = now(), id = m.id }
        if m.id then
            local e = entry(m.id)
            -- (never hide what I am carrying myself: the lock decides between us, the loser's game cancels)
            if e and valid(e.a) and not myPlacingActorIs(e.a) then R.e = e; showObject(e, false) end
        end
        local okB, parts = pcall(ghostBuild, m.d, m.ok)
        R.parts = okB and parts or {}
        R.ok = m.ok ~= false
        if saneXf(m.x) then ghostPlace(R, m.x) else R.x, R.cur = nil, nil end
        PL.remote[from] = R
        log("placing: %s started %s%s (%d ghost parts)", peerLabel(from), m.id and ("moving " .. tostring(m.id)) or "a new object",
            R.e and ", hidden here" or "", #R.parts)
    elseif m.s == "xf" then
        local R = PL.remote[from]
        if R and saneXf(m.x) then
            R.x, R.at = m.x, now()
            if not R.cur then R.cur = m.x; ghostPlace(R, m.x) end
        end
        if R and m.ok ~= nil then ghostColour(R, m.ok) end
    end
end

-- placer side
local function placingFinish(r)
    local mine = PL.mine
    if not mine then return end
    PL.mine = nil
    local x
    if valid(mine.a) then pcall(function() x = readXf(mine.a) end) end
    placingSend({ s = "end", r = r, x = (r == "place") and x or nil, id = mine.id }, true)
    if mine.lock and MP.lock then pcall(MP.lock.release, mine.lock) end
    log("placing: %s %s", r == "place" and "placed" or "cancelled", mine.id and tostring(mine.id) or "a new object")
end
local function placingDeny(a, holder)
    local who = peerLabel(holder)
    PL.denied[addr(a)] = now()
    pcall(function() a:CancelPlacement() end)
    local okU, UIm = pcall(require, "DLT.ui")
    if okU and UIm.toast then pcall(UIm.toast, "x", "Being moved by " .. who, 2.5) end
    log("placing: refused, being moved by %s", who)
end
local function placingStart(a)
    local ad = addr(a)
    local id = W.byAddr[ad]
    local lock, denied
    if id and MP.lock then
        lock = "mv:" .. tostring(W.alias[id] or id)
        local L = MP.lock
        if L.heldByOther(lock) then placingDeny(a, L.isHeld(lock)); return end
        denied = function()
            if PL.mine and PL.mine.lock == lock then
                local holder = L.isHeld(lock)
                local act = PL.mine.a
                PL.mine.lock = nil -- not mine to release
                placingFinish("cancel")
                if valid(act) then placingDeny(act, holder) end
            end
        end
        L.claim(lock, denied)
    end
    local P = Pup()
    local d = ""
    if P and P.describeHeld then local okD, r = pcall(P.describeHeld, a, true); d = okD and r or "" end
    local x = readXf(a)
    local ok = canPlace(a)
    PL.mine = { a = a, ad = ad, id = id, lock = lock, denied = denied, beat = now(), x = x, sentAt = now(), ok = ok, d = d, startAt = now() }
    placingSend({ s = "start", id = id, d = d, x = x, ok = ok }, true)
    log("placing: started %s (%d bytes of parts)", id and ("moving " .. tostring(id)) or "a new object", #d)
end
local function placingTick()
    if not (inSession() and W.ready and W.synced) or (MP and MP.loading) then
        if PL.mine then PL.mine = nil end
        return
    end
    local gm = Core.gameManager()
    local h
    if gm then pcall(function() h = gm.HoldingItem; if not (h and h:IsValid()) then h = nil end end) end
    if h and not isPlaceable(h) then h = nil end
    local mine = PL.mine
    if mine and (not h or addr(h) ~= mine.ad) then
        local placed = PL.placedAt[mine.ad] and now() - PL.placedAt[mine.ad] < 3
        placingFinish(placed and "place" or "cancel")
        mine = nil
    end
    if h and not mine then
        local had = addr(h)
        local d, pa = PL.denied[had], PL.placedAt[had]
        -- (just placed / refused: the game may still name it as held for a moment)
        if not (d and now() - d < 1.5) and not (pa and now() - pa < 1.5) then placingStart(h) end
        return
    end
    if mine and valid(mine.a) then
        -- the host frees a lock nobody refreshed for 30 s: keep it while the move lasts
        if mine.lock and MP.lock and now() - mine.beat > 5 then mine.beat = now(); pcall(MP.lock.claim, mine.lock, mine.denied) end
        local x = readXf(mine.a)
        local ok = canPlace(mine.a)
        if ok ~= mine.ok then
            mine.ok = ok -- red <-> green: reliable, so the partner never keeps the wrong colour
            log("placing: spot is now %s here (sent)", ok and "valid (green)" or "INVALID (red)")
            mine.x, mine.sentAt = x, now()
            placingSend({ s = "xf", x = x, ok = ok }, true)
        elseif xfDiffers(mine.x, x) or now() - mine.sentAt > 1 then
            mine.x, mine.sentAt = x, now()
            placingSend({ s = "xf", x = x, ok = ok }, false)
        end
        -- repeat "start" (unreliable) so a partner that joined or became ready mid-move still gets the ghost
        if now() - mine.startAt > 2 then
            mine.startAt = now()
            placingSend({ s = "start", re = true, id = mine.id, d = mine.d, x = x, ok = ok }, false)
        end
    end
end
local function angStep(a, b, k) local d = ((b - a + 540) % 360) - 180; return a + d * k end
local lastGhostT = now()
local function ghostFrame()
    local t = now()
    local dt = math.min(0.25, t - lastGhostT)
    lastGhostT = t
    if PL.fading then
        local keep = {}
        for _, f in ipairs(PL.fading) do if t >= f.at then ghostDestroy(f.R) else keep[#keep + 1] = f end end
        PL.fading = #keep > 0 and keep or nil
    end
    for from, R in pairs(PL.remote) do
        if type(R) ~= "table" or type(R.at) ~= "number" then
            -- not a ghost this code made (crash 2026-12-19 00:38, single player): drop it, touch no actor
            PL.remote[from] = nil
            if not X.badGhostLogged then
                X.badGhostLogged = true
                local keys = {}
                if type(R) == "table" then for k in pairs(R) do keys[#keys + 1] = tostring(k) end end
                log("placing: dropped a malformed ghost entry (key %s, %s: %s)", tostring(from), type(R), table.concat(keys, ","))
            end
        elseif t - R.at > 6 or not (MP.peers and MP.peers[from]) then
            remoteEnd(from, "cancel") -- the placer went quiet or left
        elseif R.x and R.cur then
            local k = math.min(1, dt / 0.07)
            local c, x = R.cur, R.x
            local moved = false
            for i = 1, 6 do if math.abs((x[i] or 0) - (c[i] or 0)) > 0.05 then moved = true; break end end
            if moved then
                R.cur = { c[1] + (x[1] - c[1]) * k, c[2] + (x[2] - c[2]) * k, c[3] + (x[3] - c[3]) * k,
                          angStep(c[4], x[4], k), angStep(c[5], x[5], k), angStep(c[6], x[6], k) }
                ghostPlace(R, R.cur)
            end
        end
    end
end
-- a new world: ghost actors and hidden objects die with it (never touch them); my placement is over
local function placingReset()
    PL.remote, PL.fading, PL.mine, PL.placedAt = {}, nil, nil, {}
end

local hookCount = 0
local function onHook(what, obj, extra)
    if what == "save" then pcall(X.destroyParked, "save"); return end
    if what == "cancelplace" then what = "touch"; if PL.mine and obj and PL.mine.ad == addr(obj) then pcall(placingFinish, "cancel") end end
    -- nothing else before this check: level loads run PlaceObject on every saved object (no table writes then)
    if not hookActive() then return end
    if what == "place" and obj and PL.mine then
        local ad0 = addr(obj)
        if PL.mine.ad == ad0 then PL.placedAt[ad0] = now(); pcall(placingFinish, "place") end
    end
    hookCount = hookCount + 1
    local ad = obj and addr(obj)
    if what == "bag" and ad then
        local Ex = package.loaded["extras"]
        local key
        if Ex and Ex.rowKey and extra then pcall(function() key = Ex.rowKey(extra) end) end
        EV.lastBag = { ad = ad, key = key, at = now() }
        kick(0.05); kick(0.1); kick(0.25) -- the bag appears a moment after BagUpDrug
    end
    if what == "uimove" then EV.uiMove = now() + 0.6 end
    if what == "del" and ad then
        local cap
        pcall(function() local v = obj.Price; if type(v) == "number" then cap = v end end)
        EV.delMoney = EV.delMoney or {}
        EV.delMoney[ad] = { m0 = EV.lastMoney, cap = cap, t = now() }
    end
    -- while the shelf UI moves a stack, items leave the hand for a moment: that is a put, not a drop
    if (what == "drop" or what == "hbdrop") and EV.uiMove and now() < EV.uiMove then what = "touch" end
    if what == "place" and ad then EV.placed[ad] = now()
    elseif what == "drop" and ad then EV.dropped[ad] = now()
    elseif what == "hbdrop" and ad then
        if extra ~= true then EV.dropped[ad] = now() end -- DropItemInHotbarSlot(Item, Destroy?)
    elseif what == "door" and obj then
        local cls = ""
        pcall(function() cls = obj:GetClass():GetFName():ToString() end)
        doorTouched[ad] = { a = obj, prop = DOOR_CLASSES[cls] or "Open?" }
        kick(0.25); kick(0.8) -- read the state after the game toggled it
        return
    end
    kick(0); kick(0.15)
    if what == "del" or what == "drop" or what == "hbdrop" then kick(0.4) end
end

local hooked, hookTries, hooksDone = {}, 0, false
local function ensureHooks()
    if hooksDone then return end
    hookTries = hookTries + 1
    local missing = 0
    for _, h in ipairs(HOOKS) do
        local path, what, argi = h[1], h[2], h[3]
        if not hooked[path] then
            local fn = StaticFindObject(path)
            if fn and fn:IsValid() then
                local ok, err = pcall(RegisterHook, path, function(self, p1, p2)
                    local o, x
                    pcall(function() o = (argi == 1 and p1 or self):get() end)
                    if what == "hbdrop" then pcall(function() x = p2:get() end) end
                    if what == "bag" then pcall(function() x = p1:get() end) end
                    if not (o and type(o) == "userdata" and o:IsValid()) then o = nil end
                    onHook(what, o, x)
                end)
                if ok then hooked[path] = true else missing = missing + 1; log("hook %s failed: %s", path, tostring(err)) end
            else
                missing = missing + 1
            end
        end
    end
    if missing == 0 then hooksDone = true; log("all %d world hooks set", #HOOKS)
    elseif hookTries % 30 == 1 then log("world hooks: %d of %d set (rest when their classes load)", #HOOKS - missing, #HOOKS) end
end

-- Fast loop: hook kicks and watches.
local function fast()
    if not (inSession() and W.ready and W.synced) or (MP and MP.loading) then
        EV.kickAt = {}
        return
    end
    local t = now()
    local m = myMoney()
    if m then EV.lastMoney = m end -- money just before the next event (sale amount = rise after a hold-X)
    local due = false
    local keep = {}
    for _, at in ipairs(EV.kickAt) do if at <= t then due = true else keep[#keep + 1] = at end end
    EV.kickAt = keep
    if due then
        local ok, err = pcall(diff, false)
        if not ok then log("event check error: %s", tostring(err)) end
        pcall(checkDoors)
    end
    if next(W.watch) then local ok, err = pcall(checkWatches); if not ok then log("watch error: %s", tostring(err)) end end
    if X.pendingShelf and #X.pendingShelf > 0 then
        local okS, errS = pcall(X.flushPendingShelf)
        if not okS then X.pendingShelf = nil; log("pending shelf error: %s", tostring(errS)) end
    end
    if t - EV.lastPrune > 5 then
        EV.lastPrune = t
        for ad, v in pairs(EV.dropped) do if t - v > 5 then EV.dropped[ad] = nil end end
        for ad, v in pairs(EV.placed) do if t - v > 5 then EV.placed[ad] = nil end end
        for ad, v in pairs(EV.fresh) do if t - v > 5 then EV.fresh[ad] = nil end end
    end
end

----------------------------------------------------------------- level lifecycle
local function savingOrLoading()
    local busy = false
    pcall(function()
        busy = StaticFindObject("/Script/EasyMultiSave.Default__EMSFunctionLibrary"):IsSavingOrLoading(Core.gameManager())
    end)
    return busy
end

local function onReady(lvl)
    local n = seed(lvl)
    log("level %s ready: %d objects/items registered", lvl, n)
    if not isHost() and MP.role ~= "client" then
        -- solo: snapshots a past session left for this level (host quit before visiting) become part of the save
        local s = loadPersisted(lvl)
        if snapUsable(s) then reconcile(s); dropPersisted(lvl); saveGame() end
    end
    if not inSession() then W.synced = true; return end
    if isHost() then hostEnter(MP.me, lvl) else MP.send(MP.hostId, { t = "w_enter", lvl = lvl }, true) end
end

local function resetLevel(lvl)
    W.lvl, W.ticks, W.ready, W.synced = lvl, 0, false, false
    clearRegistry()
    mine = {}
    deadAddr = {}
    doorActors, doorTouched = {}, {}
    EV.kickAt, EV.dropped, EV.placed, EV.fresh = {}, {}, {}, {}
end

local function tick()
    if MP and MP.loading then if W.lvl then resetLevel(nil) end; return end
    local gm = Core.gameManager()
    if not gm then if W.lvl then resetLevel(nil) end; return end
    -- a new GameManager means a new world: registry entries point at freed actors, never touch them
    local gad = addr(gm)
    if gad ~= W.gmAddr then W.gmAddr = gad; if W.lvl then resetLevel(nil) end; return end
    if MP.role == "client" and (MP.loading or not MP.inWorld) then if W.lvl then resetLevel(nil) end; return end
    local lvl = myLevel()
    if lvl == "" or lvl:find("MainMenu") then if W.lvl then resetLevel(nil) end; return end
    if lvl ~= W.lvl then resetLevel(lvl); return end
    W.ticks = W.ticks + 1
    if not W.ready then
        if W.ticks >= READY_TICKS and not savingOrLoading() then W.ready = true; onReady(lvl) end
        return
    end
    if not inSession() or not W.synced then return end
    -- per-part timing for the profiler (main.lua): a world tick over 5 ms logs which parts took the time
    local clk = (type(DLTH_Now) == "function") and DLTH_Now or function() return os.clock() * 1000 end
    local t0, parts = clk(), {}
    local function part(name, a) local b = clk(); if b - a >= 0.5 then parts[#parts + 1] = string.format("%s %.1f", name, b - a) end; return b end
    local ta = t0
    if not hooksDone and W.ticks % 2 == 1 then ensureHooks(); ta = part("hooks", ta) end
    if W.ticks % SAFETY_EVERY == 0 then diff(true); ta = part("full diff", ta) end
    if W.ticks % 50 == 0 and next(W.parked) then pcall(X.destroyParked, "expire"); ta = part("parked", ta) end
    if not W.digAt or now() - W.digAt >= W.DIG_EVERY then
        W.digAt = now()
        local okD, errD = pcall(X.sendDigest)
        if not okD then log("digest error: %s", tostring(errD)) end
        ta = part("digest", ta)
        local okF, errF = pcall(X.fixAllSections, "periodic") -- every player: no stale/ghost shelf entries
        if not okF then log("shelf list check error: %s", tostring(errF)) end
        ta = part("shelf check", ta)
    end
    if W.ticks % 2 == 1 then
        local okT, errT = pcall(X.checkTrash); if not okT then log("trash check error: %s", tostring(errT)) end
        ta = part("trash", ta)
    end
    if isHost() and W.owners[lvl] == MP.me and W.ticks % 3 == 0 then
        local s = buildSnap(); s.src = MP.me; W.snaps[lvl] = s
        ta = part("snapshot", ta)
    end
    if not isHost() and W.owners[lvl] == MP.me and W.ticks % PUSH_EVERY == 0 then
        MP.send(MP.hostId, { t = "w_push", lvl = lvl, s = buildSnap() }, true)
        ta = part("push", ta)
    end
    if ta - t0 > 5 then
        W.slowTicks = (W.slowTicks or 0) + 1
        if W.slowTicks <= 25 or W.slowTicks % 50 == 0 then
            log("world tick %.1f ms (#%d): %s", ta - t0, W.slowTicks, #parts > 0 and table.concat(parts, ", ") or "level checks")
        end
    end
end

-- host: peers that left the session leave their level too; dirty snapshots go to disk
local function housekeeping()
    if MP and MP.loading then return end
    if not isHost() then return end
    for peer, lvl in pairs(W.where) do
        if peer ~= MP.me and not (MP.peers and MP.peers[peer]) then
            W.where[peer] = nil
            hostLeft(peer, lvl)
            log("%s left %s", tostring(peer), lvl)
        end
    end
    for lvl, s in pairs(W.snaps) do
        if s.dirty and W.where[MP.me] ~= lvl then persistSnap(lvl, s) end
    end
end

----------------------------------------------------------------- host-only systems, clock, pause (joiners)
-- Joiner clock: owned by timesync.lua.
World.freezeJoinerClock = false

local function joinerInWorld() return MP and MP.role == "client" and MP.inWorld and not MP.loading end

-- Polled from the game thread. Police and the landlord are pre-placed/pooled by the level (RaidManager keeps
-- references), so they are left alone. Haste-order customers are spawned per order and only exist on the host.
local HOST_ONLY_NPCS = { "NPC_Customer_HasteOrder_C" }
local removedNpcs = {}
local function suppressNpcs()
    if MP and MP.loading then return end
    if not (joinerInWorld() and W.ready) then return end
    -- Raids are host-only: the joiner's RaidManager is removed, and police it already spawned with it.
    for _, rm in ipairs(FindAllOf("RaidManager_C") or {}) do
        local ad = addr(rm)
        if not removedNpcs[ad] and valid(rm) then
            removedNpcs[ad] = true
            log("joiner RaidManager %s removed (raids are host-only)", fname(rm))
            pcall(function() rm:K2_DestroyActor() end)
            for _, cop in ipairs(FindAllOf("Char_Police_C") or {}) do
                if valid(cop) then pcall(function() cop:K2_DestroyActor() end) end
            end
        end
    end
    for _, cls in ipairs(HOST_ONLY_NPCS) do
        for _, obj in ipairs(FindAllOf(cls) or {}) do
            local ad = addr(obj)
            if not removedNpcs[ad] and valid(obj) then
                removedNpcs[ad] = true
                log("host-only NPC %s removed on joiner", fname(obj))
                pcall(function() obj:K2_DestroyActor() end)
            end
        end
    end
end

local function unpause()
    if MP.loading then return end
    local gm = Core.gameManager()
    if not gm then return end
    pcall(function()
        local gps = Core.gameplayStatics()
        if gps:IsGamePaused(gm) then gps:SetGamePaused(gm, false); log("pause skipped (multiplayer session)") end
    end)
end

----------------------------------------------------------------- API (stations.lua etc.)
function World.idOf(actor)
    if not valid(actor) then return nil end
    return W.byAddr[addr(actor)]
end
function World.actorOf(id)
    local e = W.reg[id]
    if e and valid(e.a) then return e.a end
    return nil
end
function World.onBound(fn) if type(fn) == "function" then boundFns[#boundFns + 1] = fn end end
-- inventory.lua: a carried item as data ({ c = class path, e = item data incl. CustomStruct }) and back
function World.describeItem(a)
    if not valid(a) then return nil end
    local c = classPath(a:GetClass())
    if not c then return nil end
    return { c = c, e = extraOf(a) }
end
function World.spawnLoose(c, e, x)
    local a = spawnActor(c, x or { 0, 0, -20000, 0, 0, 0 }, "p", e)
    if a then W.applying = true end -- the caller takes it into the hotbar at once; (cleared by World.doneLoose)
    return a
end
function World.doneLoose() W.applying = false end
function World.level() return W.lvl end
function World.isSynced() return W.ready and W.synced end

----------------------------------------------------------------- session callbacks (called by main.lua)
function World.onSessionStart(role)
    W.where, W.order, W.owners, W.snaps, W.waiters, W.handover, W.seq = {}, {}, {}, {}, {}, nil, 0
    W.synced = false
    log("session start as %s (level %s)", tostring(role), tostring(W.lvl))
    if role == "host" then
        if W.ready and W.lvl then hostEnter(MP.me, W.lvl) end
    else
        resetLevel(nil) -- level is detected again now that the joiner is in the host's world
    end
end

function World.isReady() return W.ready == true end
function World.onJoinerReady(peer)
    MP.send(peer, { t = "w_owners", map = W.owners }, true)
end

function World.onLevelLoaded()
    -- a new world (OpenLevel): forget the old level's actors and detect again
    resetLevel(nil)
end

function World.onSessionEnd()
    if isHost() then
        for lvl, s in pairs(W.snaps) do
            if lvl ~= W.lvl and (s.dirty or s.src ~= MP.me) then persistSnap(lvl, s) end
        end
    end
    W.where, W.order, W.owners, W.waiters, W.handover = {}, {}, {}, {}, nil
    W.synced = true
    log("session end")
end

----------------------------------------------------------------- diagnostics
local function status()
    local no, np = 0, 0
    for _, e in pairs(W.reg) do if e.kind == "o" then no = no + 1 elseif e.kind == "p" then np = np + 1 end end
    log("status: lvl=%s ready=%s synced=%s owner=%s auth=%s objects=%d items=%d doors=%d role=%s hooks=%d/%d hookCalls=%d",
        tostring(W.lvl), tostring(W.ready), tostring(W.synced), tostring(ownerOf()), tostring(isAuthority()), no, np,
        countKeys(W.doors), tostring(MP.role), countKeys(hooked), #HOOKS, hookCount)
    log("status: actions run %d, applied %d, rollbacks %d, section list edits %s", stats.reqs, stats.ops, stats.rollbacks, tostring(invEdits))
    for lvl, o in pairs(W.owners) do log("status: owner[%s]=%s", lvl, tostring(o)) end
    if isHost() then
        for peer, l in pairs(W.where) do log("status: where[%s]=%s", peer, l) end
        for l, s in pairs(W.snaps) do
            log("status: snap[%s] objects=%d items=%d src=%s partial=%s", l, countKeys(s.o), countKeys(s.p), tostring(s.src), tostring(s.partial))
        end
    end
end

-- Sorted id list + checksum: compare host and joiner.
local function dumpIds(verbose)
    local ids = {}
    for id, e in pairs(W.reg) do
        local where = e.kind == "p" and ("[" .. tostring(e.lk) .. "]") or ""
        ids[#ids + 1] = string.format("%s=%s@%d,%d,%d%s", id, (e.c or "?"):match("([%w_]+)$") or "?",
            math.floor(e.x[1]), math.floor(e.x[2]), math.floor(e.x[3]), where)
    end
    table.sort(ids)
    local h = 0
    for _, s in ipairs(ids) do for i = 1, #s do h = (h * 31 + s:byte(i)) % 4294967296 end end
    log("ids: %d entries, checksum %08x", #ids, h)
    if verbose then for _, s in ipairs(ids) do log("  id %s", s) end end
end

----------------------------------------------------------------- init (called by main.lua)
function World.init(mp, s)
    MP, S = mp, s
    for name, fn in pairs(handlers) do MP.on(name, fn) end
    register()
    -- before every map load (LoadMap pre-hook): forget all cached actors; a new GameManager can reuse the old address
    -- (travel needs no flag of its own: this LoadMap pre-hook is the travel point; W.traveling was never set, removed)
    UI.onWorldChange(function() if W.lvl then resetLevel(nil) end; W.gmAddr = nil; mine = {}; removedNpcs = {}; placingReset() end)
    -- live placement: the placer's ghost at ~15 Hz; the partners' ghosts eased every frame
    LoopInGameThreadWithDelay(66, function()
        local ok, err = pcall(placingTick)
        if not ok then log("placing tick error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(1, function()
        if next(X.EASE) ~= nil and not (MP and MP.loading) then
            local okE, errE = pcall(X.easeFrame)
            if not okE then log("ease frame error: %s", tostring(errE)) end
        end
        if next(PL.remote) == nil and not PL.fading then return end
        if not inSession() then -- ghosts only exist in a session; left over outside one: forget, touch nothing
            if not X.ghostIdleLogged then X.ghostIdleLogged = true; log("placing: ghost state outside a session cleared") end
            PL.remote, PL.fading = {}, nil
            return
        end
        local ok, err = pcall(ghostFrame)
        if not ok then log("ghost frame error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(SCAN_MS, function()
        local ok, err = pcall(tick)
        if not ok then log("tick error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(FAST_MS, function()
        local ok, err = pcall(fast)
        if not ok then log("fast error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(1000, function() pcall(housekeeping) end)
    -- items new to the level that no drop hook announced (shop deliveries, game spawns): shared after K.FRESH_S
    Core.onNew(PICK, function(o)
        if not hookActive() or (MP and MP.loading) then return end
        local ad = addr(o)
        if W.byAddr[ad] or levelOf(o) ~= W.lvl then return end
        EV.fresh[ad] = now()
        kick(K.FRESH_S + 0.05); kick(K.FRESH_S + 0.4)
    end)
    LoopInGameThreadWithDelay(100, function()
        if MP and MP.loading then return end
        if inSession() and W.ready then pcall(unpause) end
    end)
    LoopInGameThreadWithDelay(2000, function() pcall(suppressNpcs) end)
    -- test pairs only (netdir.txt): drive the game's own placement. dlt_world_plc move | new <classPath> | place |
    -- cancel | look <yaw delta> | state
    if Core.readFile(Core.DATA .. "netdir.txt") then
        World.trackDrops = Core.readFile(Core.DATA .. "drop_track.txt") ~= nil -- only runs that ask for it (log volume)
        RegisterConsoleCommandGlobalHandler("dlt_world_plc", function(_, p)
            ExecuteInGameThread(function()
                local gm, pc = Core.gameManager(), Core.playerController()
                if not (gm and pc) then log("plc: not in game"); return end
                local op = p[1] or "state"
                local h
                pcall(function() h = gm.HoldingItem; if not (h and h:IsValid()) then h = nil end end)
                local function st(tag)
                    local mv, cls = "?", "-"
                    pcall(function() mv = tostring(h["IsMoving?"]) end)
                    pcall(function() cls = h:GetClass():GetFName():ToString() end)
                    log("plc %s: holding=%s moving=%s mine=%s remote=%d", tag, h and cls or "nothing", mv,
                        PL.mine and tostring(PL.mine.id or "new") or "-", countKeys(PL.remote))
                end
                if op == "move" or op == "new" then
                    local a
                    if op == "move" then
                        local l, bd = gm:K2_GetActorLocation(), nil
                        -- (a fresh list of live objects: a registry handle can point at a collected actor)
                        for _, o in ipairs(scanObjects(W.lvl)) do
                            if W.byAddr[addr(o)] and not isMoving(o) and not isGhost(o) then
                                local m = o:K2_GetActorLocation()
                                local d = (m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2
                                if not bd or d < bd then a, bd = o, d end
                            end
                        end
                    else
                        local cls = Core.load(p[2] or "/Game/BP/Drugs/Weed/PlanterBoxes/BP_Weedbucket.BP_Weedbucket_C")
                        local gps = Core.gameplayStatics()
                        local l, f = gm:K2_GetActorLocation(), gm:GetActorForwardVector()
                        local xf = toTransform({ l.X + f.X * 250, l.Y + f.Y * 250, l.Z - 90, 0, 0, 0 })
                        pcall(function()
                            a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 2)
                            gps:FinishSpawningActor(a, xf, 2)
                        end)
                    end
                    if not valid(a) then log("plc %s: no object", op); return end
                    -- empty hands first (the game only moves objects with nothing in the hands): an empty hotbar slot
                    local slot = 0
                    local function emptyHands()
                        pcall(function() h = gm.HoldingItem; if not (h and h:IsValid()) then h = nil end end)
                        return h == nil
                    end
                    local function tryMove(step)
                        local held = false
                        pcall(function() local x = gm.HoldingItem; held = x and x:IsValid() and x:GetAddress() == a:GetAddress() end)
                        if held or step > 3 then
                            pcall(function() h = gm.HoldingItem end)
                            local mv = "?"
                            pcall(function() mv = tostring(a["IsMoving?"]) end)
                            st(string.format("%s (%s, id %s, step %d, object moving=%s)", op, fname(a), tostring(W.byAddr[addr(a)]), step, mv))
                            return
                        end
                        if step == 1 then pcall(function() a:MoveObject() end)
                        elseif step == 2 then pcall(function() gm:InterfaceMoveObject(a) end)
                        else pcall(function() a:StartMoving() end) end
                        ExecuteWithDelay(300, function() tryMove(step + 1) end)
                    end
                    local function clear()
                        if emptyHands() or slot >= 9 then log("plc: hands %s (slot %d)", h and "full" or "empty", slot); tryMove(1); return end
                        slot = slot + 1
                        pcall(function() gm:SwitchHotbarSlot(slot) end)
                        ExecuteWithDelay(350, clear)
                    end
                    clear()
                elseif op == "place" then
                    if not h then log("plc place: nothing held"); return end
                    -- only where the game shows green: the same check its place input makes (no forced placement)
                    if not canPlace(h) then st("place refused: the game marks this spot invalid (red)"); return end
                    local ok = pcall(function() h:PlaceObject() end)
                    st("place (" .. tostring(ok) .. ")")
                elseif op == "cancel" then
                    if h then pcall(function() h:CancelPlacement() end) end
                    st("cancel")
                elseif op == "look" then
                    pcall(function()
                        local r = pc:GetControlRotation()
                        pc:SetControlRotation({ Pitch = tonumber(p[3]) or r.Pitch, Yaw = r.Yaw + (tonumber(p[2]) or 20), Roll = 0 })
                    end)
                    st("look")
                elseif op == "trash" then
                    -- the game's own cleanup of the nearest trash that is still there (what finishing the hold-E runs)
                    local l, a, bd = gm:K2_GetActorLocation(), nil, nil
                    local n = 0
                    for _, t in ipairs(FindAllOf("BP_Trash_C") or {}) do
                        if valid(t) and not fname(t):find("^Default__") then
                            n = n + 1
                            local r = false
                            pcall(function() r = t["Removed?"] == true end)
                            local m = t:K2_GetActorLocation()
                            local d = (m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2
                            if not r and (not bd or d < bd) then a, bd = t, d end
                        end
                    end
                    if not a then log("plc trash: none left (%d in all)", n); return end
                    local fn = "BndEvt__BP_Trash_HoldInteractComponent_K2Node_ComponentBoundEvent_0_Interact success__DelegateSignature"
                    local ok, err = pcall(function() a[fn](a) end)
                    local r = false
                    pcall(function() r = a["Removed?"] == true end)
                    log("plc trash: cleaned %s (%d in all, %.0f away): call %s, Removed?=%s", fname(a), n, math.sqrt(bd), ok and "ok" or tostring(err), tostring(r))
                elseif op == "pick" then
                    -- the player's real pickup (GameManager:OnPickupInteract) of the loose item of class p[2] nearest me
                    local l = gm:K2_GetActorLocation()
                    local a, bd
                    for _, t in ipairs(FindAllOf(p[2] or "PickupItem_Base_C") or {}) do
                        if valid(t) and not isHeld(t) and not isGhost(t) and levelOf(t) == W.lvl then
                            local m = t:K2_GetActorLocation()
                            local d = (m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2
                            if not bd or d < bd then a, bd = t, d end
                        end
                    end
                    if not a then log("plc pick: no %s", tostring(p[2])); return end
                    local id = W.byAddr[addr(a)]
                    local ok, err = pcall(function() gm:OnPickupInteract(a, false, {}) end)
                    log("plc pick: %s (id %s, %.0f away) call %s t=%d", fname(a), tostring(id), math.sqrt(bd), ok and "ok" or tostring(err), wallMs())
                elseif op == "trashstate" then
                    local s = {}
                    for _, t in ipairs(FindAllOf("BP_Trash_C") or {}) do
                        if valid(t) and not fname(t):find("^Default__") then
                            local r, hid = false, false
                            pcall(function() r = t["Removed?"] == true end)
                            pcall(function() hid = t.bHidden == true end)
                            s[#s + 1] = string.format("%s=%s%s", fname(t), r and "gone" or "here", hid and "/hidden" or "")
                        end
                    end
                    table.sort(s)
                    log("plc trashstate: %d: %s", #s, table.concat(s, " "))
                elseif op == "track" then
                    -- positions of the loose item of class p[2] nearest the player, every 100 ms for 3 s (drop replay)
                    local l = gm:K2_GetActorLocation()
                    local a, bd
                    for _, t in ipairs(FindAllOf(p[2] or "PickupItem_Base_C") or {}) do
                        if valid(t) and not isHeld(t) then
                            local m = t:K2_GetActorLocation()
                            local d = (m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2
                            if not bd or d < bd then a, bd = t, d end
                        end
                    end
                    if not a then log("plc track: nothing"); return end
                    local gen, k = Core.worldGen, 0
                    local function step()
                        if Core.worldGen ~= gen or not valid(a) then return end
                        local m = a:K2_GetActorLocation()
                        log("plc track %s #%d: %.1f,%.1f,%.1f v=%.0f", fname(a), k, m.X, m.Y, m.Z, X.speedOf(a))
                        k = k + 1
                        if k <= 30 then ExecuteWithDelay(100, function() ExecuteInGameThread(step) end) end
                    end
                    step()
                else
                    st("state")
                    for from, R in pairs(PL.remote) do
                        local hid = "-"
                        if R.e and valid(R.e.a) then pcall(function() hid = tostring(R.e.a.bHidden) end) end
                        log("plc remote %s: id=%s parts=%d x=%s hidden=%s", tostring(from), tostring(R.id), #(R.parts or {}),
                            R.cur and string.format("%.0f,%.0f,%.0f", R.cur[1], R.cur[2], R.cur[3]) or "?", hid)
                    end
                end
            end)
            return true
        end)
    end
    RegisterConsoleCommandGlobalHandler("dlt_world_status", function() ExecuteInGameThread(status); return true end)
    RegisterConsoleCommandGlobalHandler("dlt_world_ids", function(_, p)
        ExecuteInGameThread(function() dumpIds(p[1] == "v") end); return true
    end)
    log("world sync ready")
end

return World
