-- DLT_Multiplayer — co-op for Drug Lord Tycoon over Steam (SteamCore P2P + lobbies).
--
-- Model: host-authoritative shared company.
--  * The host plays their own save. Joiners receive a copy of the host's save and load it.
--  * The host broadcasts the shared state (money, level/XP, time of day, time speed) and unlocks.
--  * Money/XP changes and unlocks a joiner makes are forwarded to the host, which applies them.
--  * Everyone sends their position; remote players appear as puppets.
--  * Other modules (world.lua, stations.lua, ...) plug in through MP.on / MP.send / MP.broadcast.
local Core = require("DLT.core")

-- StaticFindObject, cached for this mod's Lua state (every module here calls the global). UE4SS falls back to a
-- scan over EVERY object in the game when its fast lookup misses; the mod's timers repeated such lookups (classes
-- and widgets that are not loaded), which cost frame time that grew with the object count and crashed Brady's game:
-- the scan met an object being deleted (EXCEPTION_ACCESS_VIOLATION reading 0xffffffffffffffff in
-- UObject::GetOutermost <- FindObject <- StaticFindObject <- a Lua timer, test.9, 2026-12-20 18:11).
-- Found objects are reused while valid; a miss is remembered for 10 s. Only plain one-string calls are cached.
do
    local raw = StaticFindObject
    local hit, miss = {}, {}
    local function isValid(o) local ok, v = pcall(function() return o:IsValid() end); return ok and v end
    StaticFindObject = function(path, ...)
        if type(path) ~= "string" or select("#", ...) > 0 then return raw(path, ...) end
        local o = hit[path]
        if o ~= nil then
            if isValid(o) then return o end
            hit[path] = nil
        end
        local m = miss[path]
        if m and os.clock() - m.at < m.wait then return nil end
        o = raw(path)
        if o ~= nil and isValid(o) then hit[path] = o; miss[path] = nil; return o end
        -- a path that keeps missing is retried less and less often: 10, 20, 40 ... up to 120 s
        miss[path] = { at = os.clock(), wait = m and math.min(m.wait * 2, 120) or 10 }
        return nil
    end
    -- "find, else load, then find again" must see the loaded object: a load forgets the misses
    if type(LoadAsset) == "function" then
        local rawLoad = LoadAsset
        LoadAsset = function(...) miss = {}; return rawLoad(...) end
    end
end
-- PROFILER (test.12, user 2026-12-20 18:29: "stutters, can't tell if they're getting worse"). Wall clock from
-- DLTHelper (DLTH_Now: sub-millisecond; on Windows os.clock is elapsed wall time too, but in whole milliseconds). Every timer, game-thread callback and game-function
-- hook of this mod's modules is timed: over 5 ms -> "slow <file>:<line> <ms>" (first 5 per place, then every 50th).
-- A frame longer than 60 ms -> "frame hitch" with the mod code that ran last. Every 60 s a summary line
-- ("PROF minute: ..."), so a session's log shows whether it gets worse.
do
    local plog = Core.logger("DLT_MP.prof")
    local now = (type(DLTH_Now) == "function") and DLTH_Now or function() return os.clock() * 1000 end
    local P = { last = "-", lastAt = 0, slowN = {}, minute = { hitches = 0, worst = 0, slow = {} }, minuteAt = now(),
        names = setmetatable({}, { __mode = "k" }) }
    _G.DLT_PROF = P
    local function where(fn)
        if P.names[fn] then return P.names[fn] end
        local ok, i = pcall(debug.getinfo, fn, "S")
        if not ok or not i then return "?" end
        return ((i.short_src or "?"):match("[^/\\]+$") or "?") .. ":" .. tostring(i.linedefined)
    end
    local function record(label, dt)
        P.last, P.lastAt = label, now()
        if dt <= 5 then return end
        local n = (P.slowN[label] or 0) + 1
        P.slowN[label] = n
        P.minute.slow[label] = (P.minute.slow[label] or 0) + dt
        if n <= 5 or n % 50 == 0 then plog("slow %s %.1f ms (#%d)", label, dt, n) end
    end
    local function timed(fn, label)
        if type(fn) ~= "function" then return fn end
        return function(...)
            local t0 = now()
            local a, b, c = fn(...)
            record(label, now() - t0)
            return a, b, c
        end
    end
    local rawLoop, rawRun, rawHook = LoopInGameThreadWithDelay, ExecuteInGameThread, RegisterHook
    if type(rawLoop) == "function" then
        LoopInGameThreadWithDelay = function(ms, fn) return rawLoop(ms, timed(fn, "loop " .. where(fn))) end
    end
    if type(rawRun) == "function" then
        ExecuteInGameThread = function(fn) return rawRun(timed(fn, "run " .. where(fn))) end
    end
    if type(rawHook) == "function" then
        RegisterHook = function(path, pre, post, ...)
            local short = tostring(path):match("[^:%.]+$") or tostring(path)
            return rawHook(path, timed(pre, "hook " .. short), post and timed(post, "hook post " .. short) or post, ...)
        end
    end
    -- frame hitches: a game-thread loop every tick; a gap over 60 ms is a frame that took that long
    if type(rawLoop) == "function" then
        rawLoop(1, function()
            local t = now()
            local mp = rawget(_G, "DLT_MP")
            if P.tick and t - P.tick > 60 and not (mp and mp.loading) then
                local gap = t - P.tick
                P.hitches = (P.hitches or 0) + 1
                P.minute.hitches = P.minute.hitches + 1
                if gap > P.minute.worst then P.minute.worst = gap end
                if P.hitches <= 30 or P.hitches % 20 == 0 then
                    plog("frame hitch %.0f ms (#%d) - last mod code: %s, ended %.0f ms before the frame ended",
                        gap, P.hitches, P.last, t - P.lastAt)
                end
            end
            P.tick = t
            if t - P.minuteAt >= 60000 then
                local top, list = P.minute.slow, {}
                for k, v in pairs(top) do list[#list + 1] = { k, v } end
                table.sort(list, function(x, y) return x[2] > y[2] end)
                local parts = {}
                for i = 1, math.min(3, #list) do parts[#parts + 1] = string.format("%s %.0f ms", list[i][1], list[i][2]) end
                plog("PROF minute: %d frame hitches (worst %.0f ms); slowest mod code: %s", P.minute.hitches, P.minute.worst,
                    #parts > 0 and table.concat(parts, ", ") or "none over 5 ms")
                P.minute, P.minuteAt = { hitches = 0, worst = 0, slow = {} }, t
            end
        end)
    end
end
local Settings = require("DLT.settings")
local UI = require("DLT.ui")
local json = Core.json
local T = require("transport")
local Puppets = require("puppets")
local log = Core.logger("DLT_MP")

local PROTO = 3              -- wire protocol; host and joiners must match (3: reliable ordered channel + actions)
-- dev builds (a test pair: DLT_Data/netdir.txt present) may fake their version with DLT_Data/fakever.txt
local DEV = Core.readFile(Core.DATA .. "netdir.txt") ~= nil
local MOD_VERSION = (DEV and (Core.readFile(Core.DATA .. "fakever.txt") or ""):match("^%s*(%d+%.%d+%.%d+%S*)")) or "1.1.0-test.2" -- VERSION (build-release.ps1 stamps it)
pcall(function() require("DLT.report").setVersion("Multiplayer", MOD_VERSION) end)
local MAIN_MENU_MAP = "/Game/Maps/MainMenu/Level_MainMenu"
local HOST_TIMEOUT = 20      -- seconds without any message from the host before a joiner gives up
local JOIN_TIMEOUT = 25      -- seconds to wait for the host's welcome after joining the lobby
local SAVE_FILES = { "Slot.sav", "Player.sav", "Level.sav" }
local LEVEL_KEYS = {
    level = "Level_2_7AC561984961B1DF67C23FA3446EE28A",
    exp   = "EXP_5_11A2B3DF4B7BB28FE44A2988639BC3D6",
    sp    = "SkillPoints_8_8D0BA5084EA5F24F0F040BB0EF7C586A",
}
local LIB = "/Game/BP/Player/GameManager/GameManagerFunctions.GameManagerFunctions_C"
-- TArray<TSubclassOf<...>> on GameManager_C that make up what the company owns/has unlocked
local UNLOCK_ARRAYS = { "UnlockedItems", "ResearchedTiers", "UnlockedWorkers", "PurchasedRealEstate", "UnlockedCars", "UnlockedAreas" }

local S = Settings.define("DLT_Multiplayer", {
    title = "Multiplayer",
    description = "Play your empire together with friends over Steam. Press the menu key in-game or on the main menu.",
    options = {
        { key = "menuKey",      type = "keybind",  label = "Multiplayer menu key", default = "F7", restart = true },
        { key = "showPuppets",  type = "toggle",   label = "Show other players", default = true },
    },
})

-- Max players is picked on the host panel (2-8, remembered in DLT_Data/mp_host.json; an older Mods-menu value is the
-- first default). The state keepalive interval is internal: a dev file DLT_Data/mp_dev.json may override it.
local HOST_CFG = Core.DATA .. "mp_host.json"
local hostCfg = Core.readJson(HOST_CFG) or {}
if not tonumber(hostCfg.maxPlayers) then
    local old = Core.readJson(Settings.valuesPath("DLT_Multiplayer")) or {}
    hostCfg.maxPlayers = tonumber(old.maxPlayers) or 4
end
local devCfg = Core.readJson(Core.DATA .. "mp_dev.json") or {}
local SYNC_INTERVAL = math.max(0.2, math.min(2, tonumber(devCfg.syncInterval) or 0.5))

----------------------------------------------------------------- state
local MP = {
    role = nil,          -- nil | "host" | "client"
    net = nil,           -- transport
    me = nil,            -- my peer id
    myName = "Player",
    hostId = nil,
    lobby = nil,         -- lobby id string
    peers = {},          -- [peer] = { name, lastSeen, pos, ready }
    applying = false,    -- true while applying remote changes (hooks ignore)
    status = "Offline",
    events = {},         -- short log of this session for the panel
    eventSeq = 0,
    joinError = nil,     -- last reason a join failed (shown under the code box)
    inWorld = false,     -- joiner: playing in the host's world
    modules = {},        -- optional plug-in modules: { name, mod }
    version = MOD_VERSION,
    dev = DEV,           -- test-pair build (netdir.txt): dev shortcuts like lastcode.txt are on
}
-- "1.2.0" vs "1.2.7" are compatible; a different major or minor is not
function MP.versionsCompatible(a, b)
    -- test builds (1.1.0-test.2) change between builds: they only play with the exact same build
    if tostring(a or ""):find("-", 1, true) or tostring(b or ""):find("-", 1, true) then
        return tostring(a) == tostring(b)
    end
    local am, an = tostring(a or ""):match("^(%d+)%.(%d+)")
    local bm, bn = tostring(b or ""):match("^(%d+)%.(%d+)")
    return am ~= nil and am == bm and an == bn
end
function MP.versionText(hostV, mine)
    return string.format("Version mismatch: host %s, you %s. Both players need the same Multiplayer version.",
        (hostV and hostV ~= "") and hostV or "older", mine or MOD_VERSION)
end
-- modules switched off with DLT_Data/<name>_off.txt (sent in welcome; both sides must match)
function MP.offModules()
    local list = {}
    for _, n in ipairs({ "hostonly", "autosync", "timesync", "stations", "extras", "extras_lite" }) do
        local f = n == "extras_lite" and "extras_lite.txt" or (n .. "_off.txt")
        if Core.readFile(Core.DATA .. f) then list[#list + 1] = n end
    end
    return table.concat(list, ",")
end
_G.DLT_MP = MP -- the panel module reads this

-- host panel's "Max players" selector (2-8); the lobby member limit and the hello check use it
function MP.maxPlayers() return math.max(2, math.min(8, math.tointeger(tonumber(hostCfg.maxPlayers) or 4) or 4)) end
function MP.setMaxPlayers(n)
    n = math.max(2, math.min(8, math.tointeger(tonumber(n) or 4) or 4))
    if n == MP.maxPlayers() then return n end
    hostCfg.maxPlayers = n
    Core.writeJson(HOST_CFG, hostCfg)
    -- a running lobby takes the new limit too
    if MP.role == "host" and MP.lobby then
        pcall(function() FindFirstOf("Matchmaking"):SetLobbyMemberLimit(T.sid(MP.lobby), n) end)
    end
    return n
end

local function event(fmt, ...)
    local msg = string.format(fmt, ...)
    MP.eventSeq = MP.eventSeq + 1
    table.insert(MP.events, 1, msg)
    while #MP.events > 8 do table.remove(MP.events) end
    log("%s", msg)
end
MP.event = event

-- wraps a loop body: an error is logged the first 3 times (then every 500th), never every tick
function MP.guard(name, fn)
    local errs = 0
    local g = function(...)
        local ok, err = pcall(fn, ...)
        if not ok then
            errs = errs + 1
            if errs <= 3 or errs % 500 == 0 then log("%s loop error #%d: %s", name, errs, tostring(err)) end
        end
    end
    -- the profiler names guarded loops by this name (else they would all show as this function's line)
    if _G.DLT_PROF and _G.DLT_PROF.names then _G.DLT_PROF.names[g] = name end
    return g
end

local function now() return os.clock() end
MP.now = now

-- Calls fname on every loaded module that has it.
local function modCall(fname, ...)
    for _, m in ipairs(MP.modules) do
        local f = m.mod[fname]
        if type(f) == "function" then
            local ok, err = pcall(f, ...)
            if not ok then log("module %s.%s error: %s", m.name, fname, tostring(err)) end
        end
    end
end

----------------------------------------------------------------- send helpers
-- Networking API for modules (transport.lua has the wire details):
--   MP.send(peer, msg, reliable?)       msg = table with .t; reliable defaults to TRUE: exactly once, in order
--                                       per peer (sequence numbers, acks, retransmits, dedupe). Pass false only
--                                       for high-rate latest-wins ticks (pos, time) that may be lost.
--   MP.broadcast(msg, reliable?, except) to every direct peer (the host's joiners / a joiner's host)
--   MP.route(peer, msg, reliable?)      to ANY peer: direct if possible, otherwise relayed by the host
--                                       (receivers see the original sender as `from`)
--   MP.toAll(msg, except, reliable?)    to every other player, wherever they are (joiner -> host -> others)
--   MP.request(peer, msg, onReply, timeoutMs) -> id   reliable request; onReply(reply, err) exactly once:
--                                       err = nil with the reply, or "timeout" / "peer left" / "session ended"
--   MP.onRequest(type, fn(from, m, respond))   replier: return a reply table, or call respond(reply) later
--   MP.reply(to, req, reply)            answer a request by hand
--   MP.action                           the gameplay action pipeline (actions.lua: define / run / ...)
-- Sends are queued and flushed every frame by the pump (bundled per peer), so they cost ~nothing.
local function send(peer, msg, reliable)
    if not MP.net or not peer then return end
    MP.net:send(peer, json.encode(msg), reliable ~= false)
end
local function broadcast(msg, reliable, except)
    for peer in pairs(MP.peers) do if peer ~= except then send(peer, msg, reliable) end end
end
MP.send, MP.broadcast = send, broadcast

-- Joiners only have a link to the host: anything for another joiner goes through it (_to / _fr).
local function route(peer, msg, reliable)
    if not MP.net or not peer or peer == MP.me then return end
    if MP.role == "host" or peer == MP.hostId then send(peer, msg, reliable); return end
    msg._to = peer
    send(MP.hostId, msg, reliable)
    msg._to = nil
end
local function toAll(msg, except, reliable)
    if not MP.net then return end
    if MP.role == "host" then broadcast(msg, reliable, except); return end
    msg._bc, msg._ex = true, except
    send(MP.hostId, msg, reliable)
    msg._bc, msg._ex = nil, nil
end
MP.route, MP.toAll = route, toAll

-- Request / reply over the reliable channel.
local reqs, reqN = {}, 0
local reqBase = string.format("%x", math.random(0, 0xfffff))
function MP.request(peer, msg, onReply, timeoutMs)
    reqN = reqN + 1
    local id = reqBase .. "." .. reqN
    msg.rq = id
    reqs[id] = { cb = onReply, peer = peer, deadline = os.clock() + (timeoutMs or 5000) / 1000 }
    route(peer, msg, true)
    return id
end
local function finishReq(id, reply, err)
    local r = reqs[id]
    if not r then return end
    reqs[id] = nil
    if r.cb then
        local ok, e = pcall(r.cb, reply, err)
        if not ok then log("request reply handler error: %s", tostring(e)) end
    end
end
function MP.reply(to, req, reply)
    if not (req and req.rq) then return end
    reply = reply or {}
    reply.t, reply.re = "rp", req.rq
    route(to, reply, true)
end
local function requestsTick()
    local t, due = os.clock(), {}
    for id, r in pairs(reqs) do if t >= r.deadline then due[#due + 1] = id end end
    for _, id in ipairs(due) do finishReq(id, nil, "timeout") end
end
local function requestsPeerGone(peer, why)
    local ids = {}
    for id, r in pairs(reqs) do if peer == nil or r.peer == peer then ids[#ids + 1] = id end end
    for _, id in ipairs(ids) do finishReq(id, nil, why) end
end

----------------------------------------------------------------- game build (for the join check)
-- The pak's size changes with game updates; the main menu's "Build: N" text is what players see.
local function pakSize()
    local f = io.open("../../Content/Paks/DrugLordTycoon-Windows.pak", "rb")
    if not f then return "?" end
    local n = f:seek("end"); f:close()
    return tostring(n)
end
MP.build = { pak = pakSize(), label = nil }

----------------------------------------------------------------- overlay / notices (joiner)
local function showOverlay(title, line)
    if MP.overlay and MP.overlay.valid() then MP.overlay.set(title, line); return end
    MP.overlay = UI.overlay(title, line)
end
local function closeOverlay()
    if MP.overlay then pcall(MP.overlay.close) end
    MP.overlay = nil
end
local function hostName()
    return (MP.hostId and MP.peers[MP.hostId] and MP.peers[MP.hostId].name) or "the host"
end

-- Message box now (on the main menu), or once the main menu shows after a level change.
local function notice(title, body, later)
    local mm = FindFirstOf("UI_MainMenu_C")
    if not later and Core.gameManager() == nil and mm and mm:IsValid() then
        UI.notice(title, body, "OK")
    else
        MP.pendingNotice = { title = title, body = body }
    end
end

----------------------------------------------------------------- game state read/write
local dateTimeRegistered = false
local function registerDateTime()
    if dateTimeRegistered then return end
    dateTimeRegistered = true
    RegisterCustomProperty({ Name = "Ticks", Type = PropertyTypes.Int64Property,
        BelongsToClass = "/Script/CoreUObject.DateTime", OffsetInternal = 0 })
end

local function readState(gm)
    local st = { money = gm.Money }
    pcall(function()
        local L = gm.Level
        st.level, st.exp, st.sp = L[LEVEL_KEYS.level], L[LEVEL_KEYS.exp], L[LEVEL_KEYS.sp]
    end)
    return st
end

local function applyState(gm, st)
    MP.applying = true
    pcall(function() if st.money then gm.Money = st.money end end)
    pcall(function()
        if st.level then
            gm.Level = { [LEVEL_KEYS.level] = st.level, [LEVEL_KEYS.exp] = st.exp or 0, [LEVEL_KEYS.sp] = st.sp or 0 }
        end
    end)
    -- time of day and weather are synced by timesync.lua
    MP.applying = false
end

----------------------------------------------------------------- shared unlocks
-- Class references travel as object paths ("/Game/.../X.X_C"); the joiner resolves them locally.
local function classPath(c)
    local s
    pcall(function() s = c:GetFullName() end)
    if not s then return nil end
    return s:match("^%S+%s+(.+)$") or s
end

-- cached per world by Core.find
local function resolveClass(path) return Core.load(path) end

local function readUnlocks(gm)
    local out = {}
    for _, name in ipairs(UNLOCK_ARRAYS) do
        local list = {}
        pcall(function()
            Core.forEach(gm[name], function(_, e)
                local c = e:get()
                if c and c:IsValid() then
                    local p = classPath(c)
                    if p then list[#list + 1] = p end
                end
            end)
        end)
        table.sort(list)
        out[name] = list
    end
    return out
end

local function unlockHash(u)
    local parts = {}
    for _, name in ipairs(UNLOCK_ARRAYS) do parts[#parts + 1] = name .. "=" .. table.concat(u[name] or {}, ",") end
    return table.concat(parts, ";")
end

local function arrayCount(gm, name)
    local n = -1
    pcall(function() n = gm[name]:GetArrayNum() end)
    return n
end

-- Adds one class to a GameManager unlock array (game's own OnUnlockItem for items, so its
-- side effects run; otherwise appended directly).
local function addUnlock(gm, name, cls)
    local before = arrayCount(gm, name)
    if name == "UnlockedItems" then
        pcall(function() gm:OnUnlockItem(cls) end)
        if arrayCount(gm, name) > before then return true end
    end
    local ok = pcall(function()
        local arr = gm[name]
        arr[arr:GetArrayNum() + 1] = cls
    end)
    if ok and arrayCount(gm, name) > before then return true end
    -- fallback: assign the whole array from a Lua table
    pcall(function()
        local list = {}
        Core.forEach(gm[name], function(_, e) list[#list + 1] = e:get() end)
        list[#list + 1] = cls
        gm[name] = list
    end)
    return arrayCount(gm, name) > before
end

-- Makes sure every class in `u` (name -> list of paths) is in this game's arrays. Returns count added.
local function applyUnlocks(gm, u)
    local have = readUnlocks(gm)
    local added = 0
    MP.applying = true
    for _, name in ipairs(UNLOCK_ARRAYS) do
        local set = {}
        for _, p in ipairs(have[name] or {}) do set[p] = true end
        for _, p in ipairs(u[name] or {}) do
            if not set[p] then
                local cls = resolveClass(p)
                if cls and addUnlock(gm, name, cls) then
                    added = added + 1; set[p] = true
                else
                    log("could not apply %s %s", name, p)
                end
            end
        end
    end
    MP.applying = false
    return added
end
MP.readUnlocks, MP.applyUnlocks = readUnlocks, applyUnlocks

----------------------------------------------------------------- hooks (joiner -> host)
-- hostonly.lua sets MP.moneyGate = true once its AddMoney gate hook is registered and MP.net is wrapped
-- (false/nil when it is off). Until hostonly sets the flag at all, a wrapped net (__ho) counts as on.
function MP.moneyGateOn()
    if MP.moneyGate ~= nil then return MP.moneyGate == true and MP.net ~= nil and rawget(MP.net, "__ho") == true end
    return MP.net ~= nil and rawget(MP.net, "__ho") == true
end
-- largest single joiner income/spend the host accepts (the game's biggest payouts are far below this)
MP.MAX_ACT_MONEY = 5000000

-- Joiner money prediction (no bounce on purchases): every spend/income the joiner forwards gets an id (ms) and stays
-- "pending" until the host's state lists it as applied (state.ack[me]); until then the shown balance is
-- hostMoney + the pending deltas. hostonly drops an id the host won't apply (MP.moneyDropped). Ids never acked
-- expire after PEND_MAX s, so the balance always ends at the host's value.
local PEND_MAX = 6
MP.pending = {}   -- { { id, d, at } }
MP.pendSeq = 0
function MP.pendMoney(d)
    MP.pendSeq = MP.pendSeq + 1
    local p = MP.pending
    p[#p + 1] = { id = MP.pendSeq, d = d, at = os.clock() }
    while #p > 64 do table.remove(p, 1) end
    return MP.pendSeq
end
function MP.moneyDropped(id)
    if not id then return end
    for i = #MP.pending, 1, -1 do if MP.pending[i].id == id then table.remove(MP.pending, i) end end
end
-- host money as this joiner should show it; acked = list of ids the host has applied (from the state)
local function predictedMoney(hostMoney, acked)
    local done = {}
    for _, id in ipairs(type(acked) == "table" and acked or {}) do done[id] = true end
    local t, sum, keep = os.clock(), 0, {}
    for _, e in ipairs(MP.pending) do
        if not done[e.id] and t - e.at < PEND_MAX then keep[#keep + 1] = e; sum = sum + e.d end
    end
    MP.pending = keep
    local r = hostMoney + sum
    return math.tointeger(r) or r
end
-- host: ids applied per joiner, kept for a few seconds so every state in that window lists them
local ACK_KEEP = 3
local function noteAck(from, id)
    id = math.tointeger(id)
    local p = MP.peers[from]
    if not (id and p) then return end
    p.acks = p.acks or {}
    p.acks[#p.acks + 1] = { id = id, at = os.clock() }
    while #p.acks > 32 do table.remove(p.acks, 1) end
end
local function ackTable()
    local out, sig, t = nil, "", os.clock()
    for peer, p in pairs(MP.peers) do
        if p.acks and #p.acks > 0 then
            local keep, ids = {}, {}
            for _, a in ipairs(p.acks) do if t - a.at < ACK_KEEP then keep[#keep + 1] = a; ids[#ids + 1] = a.id end end
            p.acks = keep
            if #ids > 0 then
                out = out or {}
                out[peer] = ids
                sig = sig .. peer .. ":" .. table.concat(ids, ",") .. ";"
            end
        end
    end
    return out, sig
end
-- Host: one payout for things both sides run (veh_send's SendOnDelivery). recentIncome = joiner incomes
-- applied in the last 10 s; expected = payouts the host already made, a matching joiner copy is dropped.
MP.recentIncome, MP.expectedIncome = {}, {}
local function takeFrom(list, from, v)
    local t = os.clock()
    for i = #list, 1, -1 do
        local e = list[i]
        if t - e.at > 10 then table.remove(list, i)
        elseif e.from == from and e.v == v then table.remove(list, i); return true end
    end
    return false
end
function MP.takeRecentIncome(from, v) return takeFrom(MP.recentIncome, from, math.tointeger(v) or v) end
function MP.expectIncome(from, v)
    local l = MP.expectedIncome
    l[#l + 1] = { from = from, v = math.tointeger(v) or v, at = os.clock() }
    while #l > 32 do table.remove(l, 1) end
end

local hooked = false
local function ensureHooks()
    if hooked then return true end
    -- only in a loaded world, never LoadAsset'd by us: in the main menu nothing references GameManagerFunctions_C,
    -- so a class we loaded and hooked there was garbage collected seconds later and UE4SS freed the hooks on its
    -- own GC thread (the joiner's 0xc0000374 crash while receiving the save). The GameManager onNew callback below
    -- calls this again once the world is up.
    if not Core.gameManager() then return false end
    local lib = StaticFindObject(LIB)
    if not (lib and lib:IsValid()) then return false end
    hooked = true
    RegisterHook(LIB .. ":AddMoney", function(_, name, amount)
        if MP.role ~= "client" or MP.applying or MP.suppressIncome then return end
        -- joiner income only reaches the host through hostonly's money gate (which drops dealer/smuggling/
        -- bill income the host already earns). Without the gate nothing is forwarded: no double income.
        if not MP.moneyGateOn() then
            if not MP.noGateLogged then MP.noGateLogged = true; log("joiner income not forwarded: money gate is off") end
            return
        end
        local n = "" ; pcall(function() n = name:get():ToString() end)
        local v = amount:get()
        send(MP.hostId, { t = "act", k = "money", v = v, n = n, ms = MP.pendMoney(tonumber(v) or 0) })
    end)
    RegisterHook(LIB .. ":SpendMoney", function(_, name, amount, _, success)
        if MP.role ~= "client" or MP.applying then return end
        local ok = true; pcall(function() ok = success:get() end)
        if not ok then return end
        local n = "" ; pcall(function() n = name:get():ToString() end)
        local v = amount:get()
        send(MP.hostId, { t = "act", k = "spend", v = v, n = n, ms = MP.pendMoney(-(tonumber(v) or 0)) })
    end)
    RegisterHook(LIB .. ":AddEXP", function(_, amount)
        if MP.role ~= "client" or MP.applying then return end
        if not MP.moneyGateOn() then return end -- host-only XP (dealers, clock...) would be counted twice
        send(MP.hostId, { t = "act", k = "exp", v = amount:get() })
    end)
    log("money/XP hooks installed")
    return true
end

-- Host applies a joiner's action through the game's own functions (keeps notifications, bank log, level-ups).
local function applyAction(from, a)
    local gm = Core.gameManager()
    local lib = StaticFindObject("/Game/BP/Player/GameManager/GameManagerFunctions.Default__GameManagerFunctions_C")
    if not (gm and lib and lib:IsValid()) then return end
    local who = (MP.peers[from] and MP.peers[from].name) or "Partner"
    -- sanity limits: a joiner can't send negative, fractional-garbage or absurd amounts
    if a.k == "money" or a.k == "spend" or a.k == "exp" then
        local v = tonumber(a.v)
        if not v or v ~= v or v < 0 or v > MP.MAX_ACT_MONEY then
            log("REJECTED act %s %s from %s (out of range)", tostring(a.k), tostring(a.v), who)
            if a.k == "spend" then send(from, { t = "act_deny", k = "spend", v = a.v, n = a.n, why = "Invalid amount" }) end
            return
        end
    end
    -- a joiner's spend is checked against the SHARED balance: if the host can't pay it, the joiner is told
    -- (act_deny) so the purchase can be undone there (MP.onSpendDenied listeners) instead of being free
    if a.k == "spend" then
        local need, have = math.tointeger(a.v) or 0, nil
        pcall(function() have = gm.Money end)
        if have and need > 0 and have < need then
            log("spend %d by %s denied: shared balance %s", need, who, tostring(have))
            send(from, { t = "act_deny", k = "spend", v = a.v, n = a.n, why = "Not enough money in the shared account" })
            return
        end
    end
    MP.applying = true
    local ok, err = pcall(function()
        if a.k == "money" then
            local v = math.tointeger(a.v) or 0
            if takeFrom(MP.expectedIncome, from, v) then
                log("income %d from %s dropped: the host already paid it", v, who); return
            end
            local l = MP.recentIncome
            l[#l + 1] = { from = from, v = v, at = os.clock() }
            while #l > 32 do table.remove(l, 1) end
            lib:AddMoney(FText((a.n ~= "" and a.n or "Income") .. " (" .. who .. ")"), math.tointeger(a.v) or 0, true, gm)
        elseif a.k == "spend" then
            local before = gm.Money
            lib:SpendMoney(FText((a.n ~= "" and a.n or "Purchase") .. " (" .. who .. ")"), math.tointeger(a.v) or 0, gm, {})
            if (math.tointeger(a.v) or 0) > 0 and gm.Money == before then
                send(from, { t = "act_deny", k = "spend", v = a.v, n = a.n, why = "The shared account couldn't pay it" })
            end
        elseif a.k == "exp" then
            lib:AddEXP(tonumber(a.v) or 0, gm, {}, {})
        end
    end)
    MP.applying = false
    if not ok then log("apply %s failed: %s", tostring(a.k), tostring(err)) end
end

----------------------------------------------------------------- saves
local savedDirCache
local function saveDir()
    -- the engine's real Saved dir (honours -saveddirsuffix used by the parallel test pairs)
    if not savedDirCache then
        pcall(function()
            local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            local d = ksl:GetProjectSavedDirectory():ToString()
            if d and d ~= "" then
                if not d:match("^%a:") then d = (os.getenv("LOCALAPPDATA") or "") .. "\\DrugLordTycoon\\" .. d:gsub("^%.%./", ""):gsub("^.-Saved", "Saved") end
                savedDirCache = d:gsub("/", "\\"):gsub("\\+$", "") .. "\\SaveGames\\"
            end
        end)
    end
    return savedDirCache or ((os.getenv("LOCALAPPDATA") or "") .. "\\DrugLordTycoon\\Saved\\SaveGames\\")
end
MP.saveDir = saveDir
local function currentSlot()
    local names = {}
    -- the game instance's slot is set when this session loads a save
    pcall(function() names[#names + 1] = FindFirstOf("DrugGI_C").SaveSlotName:ToString() end)
    -- EasyMultiSave's stored "current" name (persisted in config, may be stale); a plain property read, see
    -- Core.saveSlot (no GetSlotInfoSaveGame out-param call)
    local ems = Core.saveSlot()
    if ems then names[#names + 1] = ems end
    log("slot candidates: %s", table.concat(names, " | "))
    for _, n in ipairs(names) do
        if n and n ~= "" and Core.readFile(saveDir() .. n .. "\\Slot.sav") then return n end
    end
    log("slot lookup failed, candidates: %s (dir %s)", table.concat(names, ", "), saveDir())
    return nil
end

-- New slot name with the same length as the host's (the save stores it inside a
-- fixed-size property, so length must not change) and keeping the "_DLT_V2" version tag.
local function joinSlotName(hostSlot)
    local tag = hostSlot:match("(_DLT_V%d+)$") or ""
    local base = hostSlot:sub(1, #hostSlot - #tag)
    local mine = ("MP" .. base):sub(1, #base)
    if mine == base then mine = ("CO" .. base):sub(1, #base) end
    return mine .. tag
end

-- After the host saves, EasyMultiSave's current slot is the one in play (it saved into it). Read as a property
-- (Core.saveSlot) instead of GetSortedSaveSlots' temporary TArray<FString> return value.
local function newestSlot()
    return Core.saveSlot()
end

local function packageSave(peer)
    local gm = Core.gameManager()
    -- saving can stall this frame for a while: the joiners in the game must not take it for a crash
    if MP.busy then pcall(MP.busy, 10) end
    if gm then pcall(function() gm:SaveGame() end) end
    ExecuteWithDelay(2000, function()
        ExecuteInGameThread(function()
            if not MP.peers[peer] then return end
            local slot = newestSlot()
            if not slot or not Core.readFile(saveDir() .. slot .. "\\Slot.sav") then slot = MP.loadedSlot or currentSlot() end
            if not slot or slot == "" then event("No save loaded to share"); send(peer, { t = "deny", why = "The host has no save loaded." }); return end
            log("sharing slot %s", slot)
            local files = {}
            for _, f in ipairs(SAVE_FILES) do
                local data = Core.readFile(saveDir() .. slot .. "\\" .. f)
                if not data then event("Save file missing: %s", f); send(peer, { t = "deny", why = "The host's save could not be read." }); return end
                files[f] = Core.b64encode(data)
            end
            local level = ""
            pcall(function() level = Core.gameplayStatics():GetCurrentLevelName(Core.playerController(), true):ToString() end)
            send(peer, { t = "save", slot = slot, level = level, files = files })
            event("Sent save to %s", (MP.peers[peer] and MP.peers[peer].name) or peer)
        end)
    end)
end

local function installSaveAndLoad(m)
    local newSlot = joinSlotName(m.slot)
    local dir = saveDir() .. newSlot .. "\\"
    -- folder creation without spawning a console: write a probe file through io first
    if not Core.writeFile(dir .. "probe.tmp", "") then
        local su = StaticFindObject("/Script/SteamCore.Default__SteamUtilities")
        pcall(function() su:WriteBytesToFile(true, dir .. "probe.tmp", { 0 }) end)
    end
    os.remove(dir .. "probe.tmp")
    for name, b64 in pairs(m.files) do
        local data = Core.b64decode(b64)
        if name == "Slot.sav" then
            data = data:gsub(m.slot:gsub("%p", "%%%0"), (newSlot:gsub("%%", "%%%%")))
        end
        if not Core.writeFile(dir .. name, data) then
            MP.fail("Could not write the host's save (" .. name .. ").")
            return
        end
    end
    event("Host save installed as %s, loading...", newSlot)
    -- from here on every loop leaves the world alone until the new one is up (see NotifyOnNewObject below)
    MP.loading = true
    MP.loadStarted = now()
    MP.joinCount = (MP.joinCount or 0) + 1
    if MP.closePanel then pcall(MP.closePanel) end
    showOverlay("Joining " .. hostName() .. "'s empire", "Loading the world...")
    -- give the overlay a frame to draw before the (blocking) level load
    ExecuteWithDelay(150, function()
        ExecuteInGameThread(function()
            if MP.role ~= "client" then return end
            local ok, err = pcall(function()
                local pc = Core.playerController()
                local gi = FindFirstOf("DrugGI_C")
                pcall(function() gi.SaveSlotName = newSlot end)
                pcall(function()
                    StaticFindObject("/Script/EasyMultiSave.Default__EMSFunctionLibrary"):SetCurrentSaveGameName(pc, newSlot)
                end)
                local level = (m.level and m.level ~= "") and m.level or "Level_Area_1_Weed_1"
                log("join #%d: opening %s (slot %s)", MP.joinCount, level, newSlot)
                -- what the game's own save-slot button does before opening a level: game-only input and no
                -- cursor, so the player can move the moment the level is up (the post-load hand-back stays as
                -- a safety net)
                pcall(function() Core.wbl():SetInputMode_GameOnly(pc, false) end)
                pcall(function() pc.bShowMouseCursor = false end)
                Core.gameplayStatics():OpenLevel(pc, FName(level), true, "")
            end)
            if not ok then MP.fail("Could not open the host's world: " .. tostring(err)) end
        end)
    end)
end

local function openMainMenu()
    pcall(function()
        Core.gameplayStatics():OpenLevel(Core.playerController(), FName(MAIN_MENU_MAP), true, "")
    end)
end

----------------------------------------------------------------- messages
local handlers = {}
local builtin = {}

function handlers.hello(from, m)
    if MP.role ~= "host" then return end
    -- version checks first, with a reason the joiner can act on
    if m.v ~= PROTO or not MP.versionsCompatible(MOD_VERSION, m.mod) then
        log("hello from %s refused: proto %s mod %s (mine %d %s)", tostring(from), tostring(m.v), tostring(m.mod), PROTO, MOD_VERSION)
        send(from, { t = "deny", why = MP.versionText(MOD_VERSION, tostring(m.mod or "older")) })
        return
    end
    if MP.kickedUntil and MP.kickedUntil[from] and now() < MP.kickedUntil[from] then
        send(from, { t = "deny", why = "The host removed you from this session. Try again in a minute." })
        return
    end
    if m.pak and MP.build.pak ~= "?" and m.pak ~= "?" and m.pak ~= MP.build.pak then
        local hb, jb = MP.build.label or "a different build", m.label or "a different build"
        send(from, { t = "deny", why = string.format(
            "Different game versions (host %s, you %s). Update Drug Lord Tycoon in Steam on both PCs.", hb, jb) })
        return
    end
    -- joiners repeat hello until welcomed: answer the first one only
    if MP.peers[from] and MP.peers[from].helloAt and now() - MP.peers[from].helloAt < 60 then return end
    local count = 0 for _ in pairs(MP.peers) do count = count + 1 end
    if count + 1 >= MP.maxPlayers() and not MP.peers[from] then send(from, { t = "deny", why = "The session is full." }); return end
    MP.peers[from] = { name = m.name or from, lastSeen = now(), helloAt = now() }
    event("%s joined", MP.peers[from].name)
    send(from, { t = "welcome", name = MP.myName, v = PROTO, mod = MOD_VERSION, off = MP.offModules() })
    packageSave(from)
end

function handlers.welcome(from, m)
    if MP.role ~= "client" then return end
    if m.mod and not MP.versionsCompatible(m.mod, MOD_VERSION) then
        MP.fail(MP.versionText(tostring(m.mod), MOD_VERSION)); return
    end
    -- the DLT_Data/*_off.txt kill switches must match, or the two sides run different modules
    if m.off ~= nil and m.off ~= MP.offModules() then
        local msg = string.format("Warning: the host's disabled modules (%s) differ from yours (%s). Some things won't sync.",
            m.off ~= "" and m.off or "none", MP.offModules() ~= "" and MP.offModules() or "none")
        event("%s", msg)
        if MP.action and MP.action.notice then pcall(MP.action.notice, msg) end
        MP.moduleWarning = msg
    end
    MP.hostId = from
    MP.welcomed = true
    MP.peers[from] = { name = m.name or "Host", lastSeen = now() }
    MP.status = "Connected to " .. MP.peers[from].name
    event("Connected to %s, receiving save...", MP.peers[from].name)
    showOverlay("Joining " .. MP.peers[from].name .. "'s empire", "Downloading the save...")
end

function handlers.deny(_, m)
    if MP.role ~= "client" then return end
    MP.fail(tostring(m.why or "The host refused the connection."))
end

function handlers.save(_, m)
    if MP.role ~= "client" then return end
    installSaveAndLoad(m)
end

function handlers.ready(from)
    if MP.role ~= "host" or not MP.peers[from] then return end
    MP.peers[from].ready = true
    MP.unlockHash = nil -- resend unlocks to everyone (cheap; covers anything bought while they loaded)
    event("%s is in the game", MP.peers[from].name)
    -- "<name> joined the game" in everyone's chat, once the player has loaded in (not at the first hello)
    if not MP.peers[from].announced then
        MP.peers[from].announced = true
        local who = MP.peers[from].name or "A player"
        if MP.chatSystem then pcall(MP.chatSystem, who .. " joined the game") end
        broadcast({ t = "pjoin", n = who }, true, from)
    end
    pcall(function() local gm = Core.gameManager(); if gm and MP.hotbarCount then log("host hotbar: %d items (unchanged by joins)", MP.hotbarCount(gm)) end end)
    modCall("onJoinerReady", from)
end

function handlers.state(_, m)
    if MP.role ~= "client" or MP.loading then return end
    if m.sq then
        if MP.lastStateSq and m.sq <= MP.lastStateSq then return end
        MP.lastStateSq = m.sq
    end
    local gm = Core.gameManager()
    if gm and type(m.s) == "table" then
        -- skill points belong to the empire (host). Points I spent since the last state are sent to the
        -- host as a request; until it answers, the host's number is shown minus what is owed.
        local localSp
        pcall(function() localSp = gm.Level[LEVEL_KEYS.sp] end)
        if localSp and MP.lastSp and localSp < MP.lastSp then
            local used = MP.lastSp - localSp
            MP.spOwed = (MP.spOwed or 0) + used
            log("joiner: spent %d skill point(s), asking the host", used)
            MP.request(MP.hostId, { t = "sp_use", n = used }, function(reply, err)
                MP.spOwed = math.max(0, (MP.spOwed or 0) - used)
                if err or not (reply and reply.ok) then
                    local why = err and ("no answer from the host (" .. err .. ")") or (reply and reply.why) or "denied"
                    if MP.action then MP.action.notice("Skill point not spent: " .. why) else event("Skill point not spent: %s", why) end
                end
            end, 5000)
        end
        if m.s.sp and (MP.spOwed or 0) > 0 then m.s.sp = math.max(0, m.s.sp - MP.spOwed) end
        -- my own purchases/incomes the host hasn't applied yet stay on top of its balance (no bounce)
        if tonumber(m.s.money) then
            m.s.money = predictedMoney(m.s.money, type(m.ack) == "table" and m.ack[MP.me] or nil)
        end
        applyState(gm, m.s)
        MP.lastSp = m.s.sp
    end
    -- player list from host
    if m.players then
        for peer, name in pairs(m.players) do
            if peer ~= MP.me then MP.peers[peer] = MP.peers[peer] or { name = name, lastSeen = now() }; MP.peers[peer].name = name end
        end
    end
end

function handlers.act(from, m)
    if MP.role ~= "host" then return end
    applyAction(from, m)
    -- applied (or refused): the next state's money already says so, the joiner stops predicting it
    if m.ms then noteAck(from, m.ms) end
end

-- host -> joiners: full unlock lists (only sent when they change)
function handlers.unlocks(_, m)
    if MP.role ~= "client" or type(m.u) ~= "table" then return end
    MP.hostUnlocks = {}
    for name, list in pairs(m.u) do
        local set = {}
        for _, p in ipairs(list) do set[p] = true end
        MP.hostUnlocks[name] = set
    end
    MP.pendingUnlocks = m.u
    local gm = Core.gameManager()
    if gm and not MP.loading then
        local n = applyUnlocks(gm, m.u)
        MP.pendingUnlocks = nil
        if n > 0 then log("applied %d unlocks from host", n) end
    end
end

-- joiner -> host: something the joiner unlocked/bought
function handlers.unlock(from, m)
    if MP.role ~= "host" or not m.a or not m.p then return end
    local gm = Core.gameManager()
    if not gm then return end
    local valid = false
    for _, n in ipairs(UNLOCK_ARRAYS) do if n == m.a then valid = true end end
    if not valid then return end
    local n = applyUnlocks(gm, { [m.a] = { m.p } })
    if n > 0 then
        local who = (MP.peers[from] and MP.peers[from].name) or "Partner"
        log("%s unlocked %s %s", who, m.a, m.p)
    end
end

function handlers.pos(from, m)
    local who = m.id or from
    if who == MP.me then return end
    local p = MP.peers[who] or { name = m.name or who }
    MP.peers[who] = p
    p.lastSeen, p.pos, p.area = now(), m, m.area
    -- held travels only when it changes: remember it, so a puppet made later (after a level
    -- change, or when the partner comes into this area) still gets the item in its hand
    if m.held ~= nil then p.held = m.held end
    -- into the puppet's snapshot buffer right away (drawn ~100 ms in the past, every frame)
    local okP, errP = pcall(Puppets.push, who, m)
    if not okP then log("puppet push error: %s", tostring(errP)) end
    -- host relays positions so joiners see each other
    if MP.role == "host" then m.id = from; broadcast(m, false, from) end
end

function handlers.bye(from)
    local p = MP.peers[from]
    if from == MP.hostId and MP.role == "client" then
        local name = p and p.name or "The host"
        MP.leave({ quiet = true, notice = { title = "Session ended", body = name .. " ended the session." } })
        return
    end
    if p and MP.dropPeer then MP.dropPeer(from, "left"); return end
    if p then event("%s left", p.name or from) end
    MP.peers[from] = nil
    Puppets.remove(from)
    if MP.peerGone then MP.peerGone(from) end
end

-- heartbeat (unreliable, 4/s) or "busy" (reliable, before a blocking load). Any message refreshes lastSeen.
function handlers.hb(from, m)
    local p = MP.peers[from]
    if not p then return end
    local n = tonumber(m.n) or 0
    if m.busy then
        p.busyUntil, p.busyN = now() + math.min(120, tonumber(m.busy) or 60), n
    else
        -- a heartbeat from before the busy note can arrive after it (the lanes are not ordered): only a newer one ends it
        if p.busyUntil and n > (p.busyN or -1) then p.busyUntil = nil end
        p.hbN = n
    end
end

-- host -> joiners: another player left or lost connection
function handlers.left(from, m)
    if MP.role ~= "client" or from ~= MP.hostId or not m.id or m.id == MP.me then return end
    if MP.peers[m.id] and MP.dropPeer then
        MP.dropPeer(m.id, (m.why == "lost" or m.why == "kicked") and m.why or "left")
    end
end

-- host -> one joiner: the host removed you from the session (Multiplayer screen > Players > Kick)
function handlers.kicked(from)
    if MP.role ~= "client" or from ~= MP.hostId then return end
    local h = MP.peers[MP.hostId]
    local name = (h and h.name) or "The host"
    log("kicked by the host")
    MP.leave({ quiet = true, notice = { title = "Removed from the session", body = name .. " removed you from the session." } })
end

for k in pairs(handlers) do builtin[k] = true end

-- Extension point: modules add message types. Built-in types can't be replaced.
function MP.on(msgType, fn)
    if builtin[msgType] then log("MP.on: '%s' is built in, ignored", tostring(msgType)); return false end
    handlers[msgType] = fn
    return true
end

-- Replier helper: fn(from, m, respond) returns a reply table, or calls respond(reply) later (once).
function MP.onRequest(msgType, fn)
    return MP.on(msgType, function(from, m)
        local answered = false
        local function respond(reply)
            if answered then return end
            answered = true
            MP.reply(from, m, reply)
        end
        local r = fn(from, m, respond)
        if r ~= nil then respond(r) end
    end)
end

-- Joiner: the host refused a forwarded spend. The money itself is corrected by the next state; modules that
-- know what was bought undo it through MP.onSpendDenied(fn(amount, name, why)).
MP.spendDeniedListeners = {}
function MP.onSpendDenied(fn) table.insert(MP.spendDeniedListeners, fn) end
MP.on("act_deny", function(_, m)
    if MP.role ~= "client" then return end
    local why = tostring(m.why or "Not enough money")
    log("host refused spend %s (%s): %s", tostring(m.v), tostring(m.n), why)
    if MP.action then MP.action.notice("Purchase refused: " .. why) else event("Purchase refused: %s", why) end
    for _, fn in ipairs(MP.spendDeniedListeners) do
        local ok, err = pcall(fn, m.v, m.n, why)
        if not ok then log("onSpendDenied listener error: %s", tostring(err)) end
    end
end)

-- Host: a joiner spent skill points (they belong to the empire, so the host's count is the truth).
MP.onRequest("sp_use", function(from, m)
    if MP.role ~= "host" then return { ok = false, why = "not the host" } end
    local gm = Core.gameManager()
    local n = math.tointeger(m.n) or 0
    if not gm or n <= 0 then return { ok = false, why = "no game loaded" } end
    local cur
    pcall(function() cur = gm.Level[LEVEL_KEYS.sp] end)
    if not cur or cur < n then return { ok = false, why = "no skill points left (shared)" } end
    local ok = pcall(function()
        local L = gm.Level
        gm.Level = { [LEVEL_KEYS.level] = L[LEVEL_KEYS.level], [LEVEL_KEYS.exp] = L[LEVEL_KEYS.exp], [LEVEL_KEYS.sp] = cur - n }
    end)
    log("%s spent %d skill point(s): %d -> %d (%s)", (MP.peers[from] and MP.peers[from].name) or from, n, cur, cur - n, ok and "ok" or "failed")
    return { ok = ok, sp = cur - n }
end)

local function onMessage(from, raw)
    local ok, m = pcall(json.decode, raw)
    if not ok or type(m) ~= "table" or not m.t then return end
    if MP.peers[from] then MP.peers[from].lastSeen = now() end
    -- relaying (host): addressed to someone else, or for everyone
    if m._to ~= nil then
        if MP.role == "host" and m._to ~= MP.me then
            m._fr = m._fr or from
            send(m._to, m, true)
            return
        end
        if m._fr then from = m._fr end
    elseif m._bc then
        if MP.role == "host" then
            local ex = m._ex
            m._fr = m._fr or from
            for peer in pairs(MP.peers) do
                if peer ~= from and peer ~= ex then send(peer, m, true) end
            end
            if ex == MP.me then return end
        end
        if m._fr then from = m._fr end
    elseif m._fr then
        from = m._fr
    end
    if m.t == "rp" and m.re then finishReq(m.re, m, nil); return end
    local h = handlers[m.t]
    if h then
        local ok2, err = pcall(h, from, m)
        if not ok2 then log("handler %s error: %s", m.t, tostring(err)) end
    end
end

-- The gameplay action pipeline (MP.action), loaded before the modules so they can define actions in init.
local Actions
do
    local okA, modA = pcall(require, "actions")
    if okA and type(modA) == "table" then
        Actions = modA
        local okI, errI = pcall(Actions.init, MP)
        if not okI then log("actions init failed: %s", tostring(errI)); Actions = nil end
    else
        log("actions failed to load: %s", tostring(modA))
    end
end
local function actionsCall(fname, ...)
    if Actions and Actions[fname] then
        local ok, err = pcall(Actions[fname], ...)
        if not ok then log("actions.%s error: %s", fname, tostring(err)) end
    end
end
-- A peer is gone (bye / timeout): its requests, actions and transport state go with it.
local function peerGone(peer)
    actionsCall("peerGone", peer)
    requestsPeerGone(peer, "peer left")
    if MP.net and MP.net.forget then pcall(MP.net.forget, MP.net, peer) end
end
MP.peerGone = peerGone

----------------------------------------------------------------- heartbeats / lost peers
-- Everyone in a session sends {t="hb"} on the unreliable lane 4x a second (any message counts as a sign of life).
-- A player in the game that is silent for LOST_AFTER s crashed, was force-closed or lost its connection: its puppet,
-- locks (hostonly frees locks of players not in MP.peers), pending actions and requests go at once, and the others
-- are told. Before a blocking map load a player says {t="hb", busy=s} (reliable), so a storage door or the
-- host's save for a new joiner is not mistaken for a crash; its next heartbeat ends that.
local HB_EVERY = 0.25
local LOST_AFTER = 3.0      -- host: a joiner in the game
local HOST_LOST_AFTER = 4.0 -- joiner: the host (a little more slack: the host also saves for new joiners)
local hbAt, hbN = 0, 0
local function toast(text)
    pcall(function() UI.toast("i", text, 3) end)
end
-- a peer (not the host, seen from the host or a joiner) is gone: forget it everywhere
local function dropPeer(peer, why)
    local p = MP.peers[peer]
    if not p then return end
    local name = p.name or tostring(peer)
    MP.peers[peer] = nil
    pcall(Puppets.remove, peer)
    peerGone(peer)
    local text = why == "lost" and (name .. " lost connection") or why == "kicked" and (name .. " was removed from the session") or (name .. " left the game")
    event("%s", text)
    if MP.inWorld or MP.role == "host" then
        toast(text)
        if MP.chatSystem then pcall(MP.chatSystem, text) end -- and in the chat feed, like the join line
    end
    -- the host tells everyone else (joiners only see each other through it)
    if MP.role == "host" then broadcast({ t = "left", id = peer, name = name, why = why }) end
end
MP.dropPeer = dropPeer
-- host: remove a player from the session. He gets a notice and is sent back to the main menu; his rejoins are
-- refused for 60 s (so a kick sticks; after that he can join again with the code).
MP.kickedUntil = {}
function MP.kick(peer)
    if MP.role ~= "host" or not MP.peers[peer] or peer == MP.me then return false end
    local name = MP.peers[peer].name or tostring(peer)
    log("kicking %s (%s)", name, tostring(peer))
    send(peer, { t = "kicked" }, true)
    if MP.net and MP.net.flush then pcall(MP.net.flush, MP.net) end
    MP.kickedUntil[peer] = now() + 60
    dropPeer(peer, "kicked")
    return true
end
local function lostHost(why)
    local h = MP.peers[MP.hostId]
    local name = (h and h.name) or "the host"
    log("host %s: %s", tostring(MP.hostId), why)
    MP.leave({ quiet = true, notice = { title = "Connection lost", body = "Lost the connection to " .. name .. "." } })
end
-- before a blocking load (map change, the host's save): "expect silence for up to s seconds"
function MP.busy(s)
    if not (MP.role and MP.net) then return end
    local m = { t = "hb", busy = s or 60, n = hbN }
    if MP.role == "host" then broadcast(m, true) elseif MP.hostId and MP.welcomed then send(MP.hostId, m, true) end
    if MP.net and MP.net.flush then pcall(MP.net.flush, MP.net) end
end
local hbLastRun = nil
function MP.heartbeat()
    local t = now()
    -- this game thread itself stalled (a load, a save): silence during it says nothing about the others
    if hbLastRun and t - hbLastRun > 1 then
        for _, p in pairs(MP.peers) do p.lastSeen = math.max(p.lastSeen or 0, t) end
    end
    hbLastRun = t
    if t - hbAt >= HB_EVERY then
        hbAt = t
        hbN = hbN + 1
        if MP.role == "host" then
            if next(MP.peers) ~= nil then broadcast({ t = "hb", n = hbN }, false) end
        elseif MP.role == "client" and MP.welcomed and MP.hostId then
            send(MP.hostId, { t = "hb", n = hbN }, false)
        end
    end
    -- silence check, right after this frame's poll (a hitch of OUR game thread delivers the backlog first)
    if MP.role == "host" then
        local lost
        for peer, p in pairs(MP.peers) do
            if p.ready and p.hbN and not (p.busyUntil and t < p.busyUntil) and t - (p.lastSeen or t) > LOST_AFTER then
                lost = lost or {}
                lost[#lost + 1] = peer
            end
        end
        for _, peer in ipairs(lost or {}) do
            log("peer %s silent for %.1f s: lost", tostring(peer), t - (MP.peers[peer].lastSeen or t))
            dropPeer(peer, "lost")
        end
    elseif MP.role == "client" and MP.inWorld and not MP.loading then
        local h = MP.peers[MP.hostId]
        if h and h.hbN and not (h.busyUntil and t < h.busyUntil) and t - (h.lastSeen or t) > HOST_LOST_AFTER then
            lostHost(string.format("silent for %.1f s", t - (h.lastSeen or t)))
        end
    end
end
-- Steam says the P2P session to a peer failed
function MP.sessionFailed(peer, err)
    if not (MP.role and peer) then return end
    log("steam: P2P session to %s failed (error %s)", tostring(peer), tostring(err))
    if MP.role == "client" and peer == MP.hostId and MP.welcomed then lostHost("P2P session failed")
    elseif MP.role == "host" and MP.peers[peer] then dropPeer(peer, "lost") end
end
-- a map load is about to block this game thread: tell the others (trip to the main menu = leaving now)
UI.onWorldChange(function()
    if not (MP.role and MP.net) then return end
    local dest = tostring(UI.nextMap or "")
    if dest:find("MainMenu", 1, true) and (MP.role == "host" or MP.inWorld) then
        log("map load to the main menu: saying bye now")
        MP.byeSent = true
        broadcast({ t = "bye" })
        if MP.net.flush then pcall(MP.net.flush, MP.net) end
        return
    end
    MP.busy(60)
end)

----------------------------------------------------------------- lobby (Steam)
-- Lobby codes: 6 characters from an alphabet without look-alikes (no 0/O/1/I). The host's lobby is
-- PUBLIC and carries the lobby data dlt_code=<code>; a joiner finds it with RequestLobbyList and a
-- string filter on dlt_code (worldwide), then joins the result. 32^6 = ~1 billion codes.
local CODE_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
local CODE_LEN = 6
local function newCode()
    local t = {}
    for i = 1, CODE_LEN do
        local k = math.random(1, #CODE_ALPHABET)
        t[i] = CODE_ALPHABET:sub(k, k)
    end
    return table.concat(t)
end
local function mm() return FindFirstOf("Matchmaking") end
local function lobbyData(lobby, key)
    local v
    pcall(function() v = mm():GetLobbyData(T.sid(lobby), key) end)
    if v ~= nil and type(v) ~= "string" then
        local s
        pcall(function() s = v:ToString() end)
        v = s
    end
    return type(v) == "string" and v or ""
end
local function versionMismatch(lobby)
    return MP.versionText(lobbyData(lobby, "dlt_ver"), MOD_VERSION)
end
-- lobby data says the host runs a compatible build (protocol and major.minor mod version)
local function lobbyCompatible(lobby)
    local v = lobbyData(lobby, "dlt_mp")
    if v ~= "" and v ~= tostring(PROTO) then return false end
    local hv = lobbyData(lobby, "dlt_ver")
    return hv == "" or MP.versionsCompatible(hv, MOD_VERSION)
end

local function sendHello()
    if MP.role ~= "client" or not MP.hostId then return end
    MP.helloAt = now()
    send(MP.hostId, { t = "hello", v = PROTO, mod = MP.devFakeVersion or MOD_VERSION, pak = MP.build.pak, label = MP.build.label,
        name = MP.myName .. (MP.nameSuffix or "") })
end
MP.sendHello = sendHello

-- Steam can't deliver P2P packets from a SteamID to itself, so a second window on the SAME Steam
-- account talks to the host over the local folder (the host always listens there too).
local function joinLocal(why, owner)
    log("same Steam account -> local transport (%s, folder %s)", why, T.netDir())
    event("Same Steam account: connecting on this PC")
    MP.localJoin = true
    -- the host calls itself by its SteamID in every message, so this joiner does too; the host calls
    -- this joiner "client"
    MP.net = T.reliable(T.file("client", owner))
    MP.me = "client"
    MP.hostId = owner
    MP.nameSuffix = " (2)"
    MP.status = "Contacting host..."
    MP.joinStarted = now()
    sendHello()
end

local function contactHost(owner)
    MP.hostId = owner
    MP.net:accept(owner)
    MP.status = "Contacting host..."
    MP.joinStarted = now()
    log("steam: lobby %s owner %s, sending hello over P2P (me %s)", tostring(MP.lobby), owner, tostring(MP.me))
    sendHello()
    event("Joined lobby, contacting host")
end

local function joinLobbyId(lobby)
    MP.status = "Joining lobby..."
    MP.phaseStarted = now()
    log("steam: JoinLobbyAsync(%s)", lobby)
    StaticFindObject("/Script/SteamCore.Default__SteamCoreMatchmakingAsyncActionJoinLobby")
        :JoinLobbyAsync(Core.playerController(), T.sid(lobby), 15.0):Activate()
end

local lobbyHooks = false
local function ensureLobbyHooks()
    if lobbyHooks then return end
    lobbyHooks = true
    -- SteamIDs inside the callback data are struct references: read them with T.peerOfRef
    RegisterHook("/Script/SteamCore.SteamCoreMatchmakingAsyncActionCreateLobby:HandleCallback", function(_, data, success)
        if MP.role ~= "host" or MP.lobby then return end
        local d = data:get()
        if not success:get() then
            event("Could not create the Steam lobby"); MP.status = "Lobby failed"; return
        end
        local id = T.peerOfRef(d.SteamIDLobby)
        if not id then event("Steam gave no lobby id"); MP.status = "Lobby failed"; return end
        MP.lobby = id
        MP.code = MP.code or newCode()
        MP.status = "Hosting"
        log("steam: lobby %s created", id)
        event("Lobby ready. Code: %s", MP.code)
        ExecuteInGameThread(function()
            if MP.role ~= "host" or MP.lobby ~= id then return end
            local ok, err = pcall(function()
                local m, L = mm(), T.sid(id)
                m:SetLobbyData(L, "dlt_code", MP.code)
                m:SetLobbyData(L, "dlt_mp", tostring(PROTO))
                m:SetLobbyData(L, "dlt_ver", MOD_VERSION)
                m:SetLobbyData(L, "dlt_owner", MP.me)
                m:SetLobbyData(L, "host", MP.myName)
                m:SetLobbyJoinable(L, true)
            end)
            log("steam: lobby data set (%s), dlt_code read back = '%s'", ok and "ok" or tostring(err), lobbyData(id, "dlt_code"))
            local okRP, rp = pcall(function() return FindFirstOf("Friends"):SetRichPresence("connect", "+connect_lobby " .. id) end)
            log("steam: rich presence connect=+connect_lobby %s (%s %s)", id, tostring(okRP), tostring(rp))
            if MP.dev then Core.writeFile(T.netDir() .. "lastcode.txt", MP.code) end -- dev test pairs read the code here
            modCall("onSessionStart", "host")
        end)
    end)
    RegisterHook("/Script/SteamCore.SteamCoreMatchmakingAsyncActionRequestLobbyList:HandleCallback", function(_, data, success)
        if MP.role ~= "client" or not MP.searchCode then return end
        local code = MP.searchCode
        MP.searchCode = nil
        local okS, n = success:get(), 0
        pcall(function() n = data:get().LobbiesMatching end)
        log("steam: lobby search dlt_code=%s -> success=%s matches=%s", code, tostring(okS), tostring(n))
        ExecuteInGameThread(function()
            if MP.role ~= "client" then return end
            if not okS then MP.fail("Couldn't search Steam for the lobby. Is Steam online?"); return end
            local lobby
            for i = 0, (n or 0) - 1 do
                local id
                pcall(function() id = T.peerOf(mm():GetLobbyByIndex(i)) end)
                if id and id ~= "0" and lobbyData(id, "dlt_code") == code then lobby = id; break end
            end
            if not lobby then MP.fail("No lobby with that code. Check it and try again."); return end
            MP.lobby = lobby
            if lobbyData(lobby, "dlt_mp") ~= tostring(PROTO) or not lobbyCompatible(lobby) then MP.fail(versionMismatch(lobby)); return end
            local owner = lobbyData(lobby, "dlt_owner")
            log("steam: found lobby %s (owner %s, me %s)", lobby, owner, tostring(MP.me))
            if owner ~= "" and owner == MP.me then joinLocal("lobby owner is me", owner); return end
            joinLobbyId(lobby)
        end)
    end)
    RegisterHook("/Script/SteamCore.SteamCoreMatchmakingAsyncActionJoinLobby:HandleCallback", function(_, data, success)
        if MP.role ~= "client" or MP.hostId then return end
        local d = data:get()
        local ok = success:get()
        local id = T.peerOfRef(d.SteamIDLobby)
        log("steam: JoinLobby callback success=%s lobby=%s", tostring(ok), tostring(id))
        if not ok then MP.fail("Couldn't join that lobby. It may be full or closed."); return end
        if id then MP.lobby = id end
        ExecuteInGameThread(function()
            if MP.role ~= "client" or MP.hostId then return end
            local owner
            pcall(function() owner = T.peerOf(mm():GetLobbyOwner(T.sid(MP.lobby))) end)
            if not owner or owner == "0" then owner = lobbyData(MP.lobby, "dlt_owner") end
            if owner == "" or owner == "0" then MP.fail("That lobby has no host any more."); return end
            if not lobbyCompatible(MP.lobby) then MP.fail(versionMismatch(MP.lobby)); return end
            if owner == MP.me then joinLocal("joined my own lobby", owner); return end
            contactHost(owner)
        end)
    end)
end

-- Steam events that work without a lobby of ours: invites / "Join Game" from the friends list while
-- the game runs, and P2P session requests (the host accepts anyone who reached it through the lobby).
local function steamEventHooks()
    local function tryHook(fn, cb)
        local ok, err = pcall(RegisterHook, fn, cb)
        log("hook %s: %s", fn, ok and "ok" or "not hookable (delegate only), skipped")
    end
    local function joinFromSteam(lobby, src)
        log("steam: %s -> lobby %s (role %s)", src, tostring(lobby), tostring(MP.role))
        if not lobby or MP.role or not S.enabled() then return end
        ExecuteInGameThread(function() if not MP.role then MP.join(lobby) end end)
    end
    tryHook("/Script/SteamCore.Friends:OnGameLobbyJoinRequested", function(_, data)
        local id
        pcall(function() id = T.peerOfRef(data:get().SteamIDLobby) end)
        joinFromSteam(id, "GameLobbyJoinRequested")
    end)
    tryHook("/Script/SteamCore.Friends:OnGameRichPresenceJoinRequested", function(_, data)
        local id
        pcall(function() id = data:get().Connect:ToString():match("%+connect_lobby%s+(%d+)") end)
        joinFromSteam(id, "GameRichPresenceJoinRequested")
    end)
    tryHook("/Script/SteamCore.Networking:OnP2PSessionRequest", function(_, data)
        local id
        pcall(function() id = T.peerOfRef(data:get().SteamIDRemote) end)
        log("steam: P2P session request from %s (role %s)", tostring(id), tostring(MP.role))
        if id and MP.role and MP.net and MP.net.accept then MP.net:accept(id) end
    end)
    tryHook("/Script/SteamCore.Networking:OnP2PSessionConnectFail", function(_, data)
        local id, e
        pcall(function() local d = data:get(); id = T.peerOfRef(d.SteamIDRemote); e = d.P2PSessionError end)
        if id then ExecuteInGameThread(function() pcall(MP.sessionFailed, id, e) end) end
    end)
end
MP.steamEventHooks = steamEventHooks

----------------------------------------------------------------- session control
local function startTransport(kind, role)
    MP.localJoin, MP.nameSuffix = false, ""
    MP.lingerNet = nil -- a new session owns the folder/Steam reads from now on
    if kind == "file" then
        MP.net = T.reliable(T.file(role))
        MP.me = role
        if role == "client" and not MP.trailerName then MP.nameSuffix = " (test)" end
    else
        local st = T.steam()
        if not st then return false end
        MP.me = st:selfId()
        pcall(function() MP.myName = FindFirstOf("Friends"):GetPersonaName():ToString() end)
        -- a host also listens on the local folder for a second window on the same Steam account
        MP.net = T.reliable(role == "host" and T.multi(st, T.file("host")) or st)
    end
    return true
end

local function resetSession()
    MP.events, MP.joinError, MP.welcomed, MP.joinStarted = {}, nil, false, nil
    MP.hostUnlocks, MP.pendingUnlocks, MP.sentUnlocks, MP.unlockHash = nil, nil, {}, nil
    MP.code, MP.searchCode, MP.helloAt, MP.phaseStarted = nil, nil, nil, nil
    MP.lastStateSq, MP.lastSp, MP.spOwed = nil, nil, 0
    MP.pending = {}
end

-- Accepts "abc234", "ABC-234", "abc 234". Old 18-digit Steam lobby ids (1097...) still work.
function MP.checkCode(code)
    local s = (tostring(code or ""):upper():gsub("[%s%-]", ""))
    if s == "" then return nil, "Enter the host's lobby code." end
    if s:match("^%d+$") then
        if #s == 17 and s:sub(1, 4) == "7656" then return nil, "That's a Steam profile ID, not a lobby code." end
        if #s == 18 and s:sub(1, 3) == "109" then return s end
    end
    if #s ~= CODE_LEN then return nil, "Lobby codes are 6 characters, like K7M2QX." end
    if s:find("[^" .. CODE_ALPHABET .. "]") then
        return nil, "That isn't a lobby code. Codes use A-Z (no I or O) and 2-9."
    end
    return s
end

function MP.host(kind)
    if MP.removed then MP.joinError = "Multiplayer was removed. Restart the game."; return end
    if MP.role then return end
    if not Core.gameManager() then MP.joinError = "Load your save first, then host."; return end
    if not startTransport(kind, "host") then MP.joinError = "Steam is not available. Is Steam running?"; return end
    resetSession()
    MP.role, MP.hostId, MP.peers = "host", MP.me, {}
    ensureHooks()
    if kind == "file" then
        MP.status = "Hosting (local test)"; event("Hosting over local files")
        modCall("onSessionStart", "host")
        return
    end
    ensureLobbyHooks()
    MP.code = newCode()
    MP.status = "Creating lobby..."
    log("steam: creating public lobby for code %s (max %d players, me %s)", MP.code, MP.maxPlayers(), tostring(MP.me))
    StaticFindObject("/Script/SteamCore.Default__SteamCoreMatchmakingAsyncActionCreateLobby")
        :CreateLobbyAsync(Core.playerController(), 2, MP.maxPlayers(), 15.0):Activate()
end

function MP.join(code, kind)
    if MP.removed then MP.joinError = "Multiplayer was removed. Restart the game."; return end
    if MP.role then return end
    -- validate before anything starts, so a bad code never opens (and then closes) a session
    if kind ~= "file" then
        local c, err = MP.checkCode(code)
        if not c then MP.joinError = err; return end
        code = c
    end
    if not startTransport(kind, "client") then MP.joinError = "Steam is not available. Is Steam running?"; return end
    resetSession()
    MP.role, MP.peers = "client", {}
    ensureHooks()
    if kind == "file" then
        MP.hostId = "host"
        MP.status = "Joining (local test)..."
        MP.joinStarted = now()
        sendHello()
        return
    end
    ensureLobbyHooks()
    MP.phaseStarted = now()
    if #code == CODE_LEN then
        MP.searchCode = code
        MP.status = "Looking for lobby " .. code .. "..."
        local ok, err = pcall(function()
            local m = mm()
            m:AddRequestLobbyListStringFilter("dlt_code", code, 2) -- Equal
            m:AddRequestLobbyListDistanceFilter(3)                 -- Worldwide
            m:AddRequestLobbyListResultCountFilter(10)
        end)
        log("steam: searching lobbies with dlt_code=%s (filters %s, me %s)", code, ok and "ok" or tostring(err), tostring(MP.me))
        StaticFindObject("/Script/SteamCore.Default__SteamCoreMatchmakingAsyncActionRequestLobbyList")
            :RequestLobbyListAsync(Core.playerController(), 15.0):Activate()
        return
    end
    joinLobbyId(code)
end

-- opts.quiet: don't log "Left the session"; opts.notice = { title, body } shown to the player;
-- a joiner who is in the host's world goes back to the main menu.
function MP.leave(opts)
    opts = opts or {}
    local was, inWorld, wasLoading = MP.role, MP.inWorld, MP.loading
    if was then
        -- modules push their last changes first; "bye" goes last on the ordered channel, so the other
        -- side has everything before it forgets us
        modCall("onSessionEnd")
        broadcast({ t = "bye" })
        -- a same-account joiner shares the host's Steam identity: leaving the lobby or clearing
        -- rich presence would end the HOST's lobby
        if not MP.localJoin then
            if MP.lobby then pcall(function() mm():LeaveLobby(T.sid(MP.lobby)) end) end
            pcall(function() FindFirstOf("Friends"):SetRichPresence("connect", "") end)
        end
        actionsCall("sessionEnd")
        requestsPeerGone(nil, "session ended")
        -- keep the closing transport pumping for a few seconds, so "bye" and the modules' last pushes
        -- (made in onSessionEnd above) are delivered and acked instead of dying with the session
        if MP.net and MP.net.flush then
            pcall(MP.net.flush, MP.net)
            MP.lingerNet, MP.lingerUntil = MP.net, now() + 3
        end
    end
    Puppets.clear()
    closeOverlay()
    MP.role, MP.net, MP.hostId, MP.lobby, MP.peers, MP.loading, MP.inWorld = nil, nil, nil, nil, {}, false, false
    MP.code, MP.searchCode, MP.localJoin, MP.helloAt, MP.phaseStarted = nil, nil, false, nil, nil
    MP.status = "Offline"
    if was and not opts.quiet then event("Left the session") end
    if was == "client" and (inWorld or wasLoading) then
        if MP.closePanel then pcall(MP.closePanel) end
        if opts.notice then MP.pendingNotice = opts.notice end
        openMainMenu()
    elseif opts.notice then
        notice(opts.notice.title, opts.notice.body)
    end
end

-- A join that can't go on: reason under the code box, plus a message if the panel is closed.
function MP.fail(reason)
    local panelOpen = MP.panelIsOpen and MP.panelIsOpen()
    MP.leave({ quiet = true, notice = (not panelOpen) and { title = "Couldn't join", body = reason } or nil })
    MP.joinError = reason
    log("join failed: %s", reason)
end

function MP.invite()
    if not MP.lobby then return end
    pcall(function() FindFirstOf("Friends"):ActivateGameOverlayInvitedialog(T.sid(MP.lobby)) end)
end

----------------------------------------------------------------- loops
-- Network pump, every frame (10 ms loop = once per frame at any normal frame rate): read EVERY waiting
-- packet, dispatch in order, let the action queue/timeouts run, then flush all queued sends (bundled) and
-- acks/retransmits. One-way delivery = sender's next frame + receiver's next frame.
MP.netStats = { ticks = 0, maxBatch = 0 }
LoopInGameThreadWithDelay(10, function()
    local ln = MP.lingerNet
    if ln then
        -- a closed session's transport: deliver what is left, then let it go
        pcall(function() ln:poll(); ln:flush() end)
        local left = 0
        pcall(function() left = ln:unacked() end)
        if left == 0 or now() > (MP.lingerUntil or 0) then MP.lingerNet = nil end
    end
    if not MP.net then return end
    local net = MP.net
    -- breakdown for the profiler: which part of a slow pump took the time (logged over 5 ms, see PROFILER)
    local clk = (type(DLTH_Now) == "function") and DLTH_Now or function() return os.clock() * 1000 end
    local t0 = clk()
    local byType = {}
    local ok, pkts = xpcall(net.poll, debug.traceback, net)
    local tPoll = clk()
    if not ok then
        MP.netStats.pollErrors = (MP.netStats.pollErrors or 0) + 1
        if MP.netStats.pollErrors <= 3 then
            log("poll error: %s (poll=%s inner=%s)", tostring(pkts), type(net.poll), tostring(net.inner and type(net.inner.poll)))
        end
        pkts = {}
    end
    MP.netStats.ticks = MP.netStats.ticks + 1
    if #pkts > MP.netStats.maxBatch then MP.netStats.maxBatch = #pkts end
    for _, pkt in ipairs(pkts) do
        local m0 = clk()
        onMessage(pkt.from, pkt.msg)
        local ty = type(pkt.msg) == "table" and tostring(pkt.msg.t) or "?"
        byType[ty] = (byType[ty] or 0) + (clk() - m0)
        if MP.net ~= net then break end -- the session ended inside a handler
    end
    local tMsgs = clk()
    actionsCall("tick")
    requestsTick()
    local tActs = clk()
    if MP.net == net then
        local okH, errH = pcall(MP.heartbeat)
        if not okH then MP.hbErrs = (MP.hbErrs or 0) + 1; if MP.hbErrs <= 3 then log("heartbeat error: %s", tostring(errH)) end end
    end
    local tHb = clk()
    if not MP.net then return end
    if MP.devNetTick then pcall(MP.devNetTick) end
    if MP.net and MP.net.flush then
        local okF, err = pcall(MP.net.flush, MP.net)
        if not okF then log("flush error: %s", tostring(err)) end
    end
    local tEnd = clk()
    if tEnd - t0 > 5 then
        MP.pumpSlow = (MP.pumpSlow or 0) + 1
        if MP.pumpSlow <= 25 or MP.pumpSlow % 50 == 0 then
            local parts = {}
            for k, v in pairs(byType) do if v >= 0.5 then parts[#parts + 1] = string.format("%s %.1f", k, v) end end
            table.sort(parts)
            log("net pump %.1f ms (#%d): read %.1f (%d msgs), handlers %.1f [%s], actions %.1f, heartbeat %.1f, send %.1f",
                tEnd - t0, MP.pumpSlow, tPoll - t0, #pkts, tMsgs - tPoll, table.concat(parts, ", "), tActs - tMsgs,
                tHb - tActs, tEnd - tHb)
        end
    end
end)

LoopInGameThreadWithDelay(1000, MP.guard("session", function()
    if MP.role == "host" and MP.lobby and MP.net and MP.net.accept then
        pcall(function()
            local mm = FindFirstOf("Matchmaking")
            local n = mm:GetNumLobbyMembers(T.sid(MP.lobby))
            for i = 0, n - 1 do
                local peer = T.peerOf(mm:GetLobbyMemberByIndex(T.sid(MP.lobby), i))
                if peer and peer ~= MP.me then MP.net:accept(peer) end
            end
        end)
    end
    if MP.role == "host" then
        -- drop joiners we have not heard from in 60 s (a joiner loading the save goes quiet for a while)
        for peer, p in pairs(MP.peers) do
            if now() - (p.lastSeen or 0) > 60 then
                log("%s timed out (60 s)", p.name or peer); dropPeer(peer, "lost")
            end
        end
    elseif MP.role == "client" and MP.loading then
        -- a load that never finishes must not leave the player on the joining screen forever
        if MP.loadStarted and now() - MP.loadStarted > 120 then
            MP.loadStarted = nil
            MP.fail("Loading the host's world took too long.")
        end
    elseif MP.role == "client" then
        if not MP.welcomed then
            if MP.joinStarted and now() - MP.joinStarted > JOIN_TIMEOUT then
                log("no welcome after %ds (host %s, local=%s)", JOIN_TIMEOUT, tostring(MP.hostId), tostring(MP.localJoin))
                MP.fail("Host didn't answer. They may have closed the game, or Steam couldn't connect you.")
            elseif MP.joinStarted and MP.helloAt and now() - MP.helloAt > 3 then
                -- P2P sessions can take a moment to open: say hello again until the host answers
                local sendHello = MP.sendHello
                if sendHello then sendHello() end
            elseif not MP.joinStarted and MP.phaseStarted and now() - MP.phaseStarted > 30 then
                MP.fail("Steam didn't answer. Check your connection and try again.")
            end
        else
            local h = MP.peers[MP.hostId]
            if not h or now() - (h.lastSeen or 0) > HOST_TIMEOUT then
                MP.leave({ quiet = true, notice = { title = "Connection lost",
                    body = "Lost the connection to " .. ((h and h.name) or "the host") .. "." } })
            end
        end
    end
end))

-- Host: broadcast shared state.
-- Sent at once when money/level/XP/skill points change (checked every 50 ms, so a joiner's balance is
-- never more than a frame or two stale), and every syncInterval as a latest-wins keepalive.
local lastState, lastStateKey = 0, nil
LoopInGameThreadWithDelay(50, MP.guard("state", function()
    if MP.role ~= "host" or next(MP.peers) == nil then return end
    local gm = Core.gameManager()
    if not gm then return end
    local st = readState(gm)
    local ack, ackSig = ackTable()
    local key = string.format("%s|%s|%s|%s|%s", tostring(st.money), tostring(st.level), tostring(st.exp), tostring(st.sp), ackSig)
    if key == lastStateKey and now() - lastState < SYNC_INTERVAL then return end
    local changed = key ~= lastStateKey
    lastState, lastStateKey = now(), key
    local players = { [MP.me] = MP.myName }
    for peer, p in pairs(MP.peers) do players[peer] = p.name end
    -- a change goes reliable (it must arrive); the keepalive is latest-wins. sq lets the joiner drop an
    -- older state that arrives after a newer one (the two lanes are not ordered against each other).
    MP.stateSeq = (MP.stateSeq or 0) + 1
    broadcast({ t = "state", s = st, players = players, sq = MP.stateSeq, ack = ack }, changed)
end))

-- Unlocks: host sends its lists when they change; a joiner forwards anything new it unlocked.
LoopInGameThreadWithDelay(2000, MP.guard("unlocks", function()
    if not MP.role then return end
    local gm = Core.gameManager()
    if not gm then return end
    if MP.role == "host" then
        if next(MP.peers) == nil then return end
        local u = readUnlocks(gm)
        local h = unlockHash(u)
        if h ~= MP.unlockHash then
            MP.unlockHash = h
            broadcast({ t = "unlocks", u = u })
        end
    elseif not MP.loading and MP.inWorld and MP.hostUnlocks then
        if MP.pendingUnlocks then
            applyUnlocks(gm, MP.pendingUnlocks); MP.pendingUnlocks = nil
        end
        local u = readUnlocks(gm)
        for name, list in pairs(u) do
            local hostSet = MP.hostUnlocks[name] or {}
            for _, p in ipairs(list) do
                if not hostSet[p] and not MP.sentUnlocks[p] then
                    MP.sentUnlocks[p] = true
                    send(MP.hostId, { t = "unlock", a = name, p = p })
                    log("forwarding unlock %s %s", name, p)
                end
            end
        end
    end
end))

-- Everyone: send own position (30 Hz snapshots, unreliable); keep puppets spawned / dressed. The puppets
-- themselves are drawn every frame by puppets.lua from their snapshot buffers.
local lastPos = 0
local lastHeld, heldAt, heldAddr, heldDesc, heldDescAt = nil, 0, nil, "", 0
local areaCache, areaAt = "", -1
local function myArea()
    local t = now()
    if t - areaAt < 0.5 then return areaCache end
    areaAt = t
    local a = ""
    pcall(function() a = Core.gameplayStatics():GetCurrentLevelName(Core.playerController(), true):ToString() end)
    areaCache = a
    return a
end
UI.onWorldChange(function() areaAt = -1 end)
MP.myArea = myArea
local POS_HZ = 30
local lastSent -- { x, y, z, vx, vy, vz, ts }
local function nowMs() return os.clock() * 1000 end
-- what I hold, described by puppets.lua (every visible mesh part + material params): that walks every component
-- and material, so it is only rebuilt when the held actor changes, and once a second while it stays the same
local function heldNow(gm)
    local h, ad = nil, nil
    pcall(function() h = gm.HoldingItem; if h and h:IsValid() then ad = h:GetAddress() else h = nil end end)
    if MP.devHold then pcall(function() if MP.devHold:IsValid() then h = MP.devHold; ad = h:GetAddress() end end) end
    local t = now()
    if ad ~= heldAddr or t - heldDescAt >= 1 then
        heldAddr, heldDescAt = ad, t
        local ok, d = pcall(Puppets.describeHeld, h)
        heldDesc = ok and d or ""
    end
    return heldDesc
end
local function sendPos(gm, t)
    -- every frame: location + velocity only (is a snapshot due?); the rest is read when one goes out
    local l = gm:K2_GetActorLocation()
    local v = { X = 0, Y = 0, Z = 0 }
    pcall(function() local vv = gm:GetVelocity(); v = { X = vv.X, Y = vv.Y, Z = vv.Z } end)
    local ts = nowMs()
    local half = MP.lastHalf or 90
    local x, y, z = l.X, l.Y, l.Z - half
    if Puppets.latLog and Puppets.latLog.on and t - (MP.latS or 0) >= 0.02 then MP.latS = t; log("LAT S %s %.1f %.1f", tostring(Puppets.wallMs()), x, y) end
    local due = t - lastPos >= 1 / POS_HZ - 0.004
    local tp = false
    if lastSent then
        -- off the path the receiver predicts (a jump, a stop, a teleport through a door): send now
        local dt = (ts - lastSent.ts) / 1000
        local px, py, pz = lastSent.x + lastSent.vx * dt, lastSent.y + lastSent.vy * dt, lastSent.z + lastSent.vz * dt
        local ex, ey, ez = x - px, y - py, z - pz
        local err2 = ex * ex + ey * ey + ez * ez
        local dvx, dvy, dvz = v.X - lastSent.vx, v.Y - lastSent.vy, v.Z - lastSent.vz
        if (err2 > 25 * 25 or dvx * dvx + dvy * dvy + dvz * dvz > 250 * 250) and t - lastPos >= 0.012 then due = true end
        local jx, jy, jz = x - lastSent.x, y - lastSent.y, z - lastSent.z
        if jx * jx + jy * jy + jz * jz > (400 + 1500 * math.max(dt, 0.033)) ^ 2 then tp, due = true, true end
    end
    if not due then return false end
    local yaw, pitch = 0, 0
    -- first person: the way you face is the control rotation, not the actor's
    pcall(function() local r = Core.playerController():GetControlRotation(); yaw = r.Yaw; pitch = r.Pitch end)
    if pitch > 180 then pitch = pitch - 360 end -- control pitch is 0..360; send -90..90 (up = positive)
    -- feet = capsule bottom (crouching shrinks the capsule and lowers the actor, the bottom stays put)
    local crouch = false
    pcall(function() half = gm.CapsuleComponent:GetScaledCapsuleHalfHeight() end)
    pcall(function() crouch = gm.bIsCrouched == true end)
    if not crouch then pcall(function() crouch = gm.CharacterMovement:IsCrouching() == true end) end
    MP.lastHalf = half
    z = l.Z - half
    MP.standHalf = math.max(MP.standHalf or 0, half)
    if not crouch and half < MP.standHalf * 0.8 then crouch = true end -- a capsule-only crouch
    lastPos = t
    lastSent = { x = x, y = y, z = z, vx = v.X, vy = v.Y, vz = v.Z, ts = ts }
    local r1 = function(n) return math.floor(n * 10 + 0.5) / 10 end
    local m = { t = "pos", ts = math.floor(ts), x = r1(x), y = r1(y), z = r1(z), vx = r1(v.X), vy = r1(v.Y), vz = r1(v.Z),
                yaw = r1(yaw), pitch = r1(pitch), name = MP.myName, area = myArea(), crouch = crouch, tp = tp or nil }
    -- held ("" = empty hands): sent on change and every 2 s (pos is unreliable)
    local held = heldNow(gm)
    if held ~= lastHeld or t - heldAt >= 2 then m.held = held; lastHeld = held; heldAt = t end
    if MP.role == "host" then broadcast(m, false) else send(MP.hostId, m, false) end
    if MP.selfPuppet then -- dev corner camera: my own body is drawn like a partner's
        MP.selfPos = m
        pcall(Puppets.push, "self", m)
    end
    -- out this frame, not with the next frame's pump
    if MP.net and MP.net.flush then pcall(MP.net.flush, MP.net) end
    return true
end
UI.onWorldChange(function() lastSent = nil end)
LoopInGameThreadWithDelay(1, function()
    if not MP.role or MP.loading then return end
    local gm = Core.gameManager()
    if not gm then return end
    local t = now()
    local okS, errS = pcall(sendPos, gm, t)
    if not okS then
        MP.posErrs = (MP.posErrs or 0) + 1
        if MP.posErrs <= 5 then log("pos send error: %s", tostring(errS)) end
    end
    if S.get("showPuppets") then
        local area = myArea()
        for peer, p in pairs(MP.peers) do
            if p.pos then
                -- spawn / respawn, name, look, held item (cheap when nothing changed)
                if p.held ~= nil then p.pos.held = p.held end
                local ok, err = pcall(Puppets.update, peer, p.name, p.pos)
                if not ok then log("puppet update error: %s", tostring(err)) end
                pcall(Puppets.setVisible, peer, p.area == area)
            end
        end
    end
    if MP.selfPuppet and MP.selfPos then
        MP.selfPos.held = lastHeld
        pcall(Puppets.update, "self", MP.myName, MP.selfPos)
    end
end)

-- Right before ANY map load (joining, a storage door, quitting to the menu): every actor and widget
-- of the old world is about to be freed. Forget them here, without touching them afterwards.
UI.onWorldChange(function()
    MP.overlay = nil
    -- puppet actors, tags and held props die with the world; a fresh list makes P.update respawn them
    Puppets.list = {}
    MP.worldGen = (MP.worldGen or 0) + 1
    -- pending actions keep waiting for their answer, but their rollback may no longer touch the level
    actionsCall("worldChange")
    -- whatever is queued goes out now, before the (blocking) load
    if MP.net and MP.net.flush then pcall(MP.net.flush, MP.net) end
end)

-- Each player keeps their own inventory: the joiner's copy of the host's save still holds
-- the host's hotbar, so those items are removed (through the game's own function) on load.
local HOTBAR_ACTORS = "Actors_4_55AAC2234773BCDFF49A6EA44BB324A6"
-- Every item actor in the hotbar (HotbarSlots is a TArray of structs, each a TArray of soft actor pointers).
local function hotbarItems(gm)
    local ksl, items = Core.ksl(), {}
    pcall(function()
        Core.forEach(gm.HotbarSlots, function(_, elem)
            pcall(function()
                Core.forEach(elem:get()[HOTBAR_ACTORS], function(_, sp)
                    local obj = ksl:Conv_SoftObjectReferenceToObject(sp:get())
                    if obj and obj:IsValid() then items[#items + 1] = obj end
                end)
            end)
        end)
    end)
    return items
end
MP.hotbarCount = function(gm) return #hotbarItems(gm) end

-- Removes the host's items from this joiner's hotbar. onlyKnown: remove only items whose object name was
-- seen in the host's copy before (the game re-creates them under the same name when a level reloads from
-- the save), so things the joiner picked up himself stay. Names of removed items are remembered.
local function clearHotbar(gm, onlyKnown, why)
    if MP.devKeepHotbar then log("dev: keeping the host's hotbar on this joiner"); return 0 end
    MP.hostItemNames = MP.hostItemNames or {}
    local items, removed = hotbarItems(gm), 0
    local before = #items
    for _, obj in ipairs(items) do
        local nm = ""
        pcall(function() nm = obj:GetFName():ToString() end)
        local restored = MP.restoredItems and MP.restoredItems[obj:GetAddress()]
        local picked = MP.pickedUp and MP.pickedUp[obj:GetAddress()]
        if not restored and not picked and (not onlyKnown or MP.hostItemNames[nm]) then
            MP.hostItemNames[nm] = true
            local ok = pcall(function() gm:DeleteItemFromHotbar(obj, {}) end)
            if ok then removed = removed + 1 end
            pcall(function() if obj:IsValid() then obj:K2_DestroyActor() end end)
        end
    end
    -- (no SetItemsInHotbarSlot with a Lua table here: a table holding an empty array passed to a native
    -- function is a known UE4SS crash. DeleteItemFromHotbar + SaveHotbar empty the slots on their own.)
    if removed > 0 then
        pcall(function() gm:SaveHotbar() end)
        -- redraw every slot: the emptied slots kept the host's item pictures until scrolled over (user test 21:02)
        local n = 0
        pcall(function() n = gm.HotbarSlots:GetArrayNum() end)
        for i = 0, math.max(n, 9) - 1 do
            pcall(function() gm:FixBrokenHotbarRefs(i) end)
            pcall(function() gm:SetupHotbarVisual(i) end)
        end
    end
    log("hotbar (%s): %d items before, removed %d host items, %d left", why or "clear", before, removed, #hotbarItems(gm))
    return removed
end
MP.clearHotbar = clearHotbar

-- The game fills the hotbar from the save a little after the GameManager appears, and again after every
-- level change, so the joiner's hotbar is checked several times after each load.
-- On the first join every pass used to remove EVERYTHING in the hotbar, so what the joiner harvested or picked up in
-- those 10 s was deleted as "host items" (Brady as joiner: 26 plants gone at +10 s, test.9 2026-12-20 18:13). Now
-- once a pass has found the host's items, the later passes only remove items with those names (the save re-creates
-- them under the same names); items the player picked up are never removed (MP.pickedUp, world.lua).
local function scheduleHotbarClear(firstJoin)
    local gen = UI.gen
    local found = false
    for _, ms in ipairs({ 0, 2000, 5000, 10000 }) do
        ExecuteWithDelay(ms + 1, function()
            ExecuteInGameThread(function()
                if gen ~= UI.gen or MP.role ~= "client" or not MP.inWorld or MP.loading then return end
                local gm = Core.gameManager()
                if not gm then return end
                -- the save fills the hotbar right at the start (Brady's log: 1 host item at +0 ms), so after 2 s only
                -- known host names go, even when the host's hotbar was empty
                local onlyKnown = (not firstJoin) or found or ms > 2000
                local ok, n = pcall(clearHotbar, gm, onlyKnown, (firstJoin and "join" or "level") .. " +" .. ms .. "ms")
                if ok and (tonumber(n) or 0) > 0 then found = true end
            end)
        end)
    end
end

-- A world finished loading (also: a joiner finished loading the host's save).
Core.onNew("/Game/BP/Player/GameManager/GameManager.GameManager_C", function()
    -- keep the joining screen up while the world settles
    if MP.role == "client" and MP.loading then
        ExecuteInGameThread(function() showOverlay("Joining " .. hostName() .. "'s empire", "Almost there...") end)
    end
    ExecuteWithDelay(3000, function()
        ExecuteInGameThread(function()
            pcall(registerDateTime)
            local okH, errH = pcall(ensureHooks)
            if not okH then log("ensureHooks error: %s", tostring(errH)) end
            -- remember which save this game session is playing (what a host would share)
            if MP.role ~= "client" and not MP.loadedSlot then MP.loadedSlot = currentSlot() end
            if MP.role == "client" and MP.inWorld and not MP.loading then
                scheduleHotbarClear(false) -- a level change: the host's items can come back from the save
            end
            if MP.role == "client" and MP.loading then
                MP.loading = false
                MP.inWorld = true
                MP.hostItemNames = {}
                -- each step guarded: whatever fails, the host must still get "ready"
                local function step(name, fn, ...)
                    local okS, errS = pcall(fn, ...)
                    if not okS then log("joiner load step %s error: %s", name, tostring(errS)) end
                end
                step("puppets", Puppets.clear)
                local gm = Core.gameManager()
                step("hotbar", scheduleHotbarClear, true)
                if gm and MP.pendingUnlocks then step("unlocks", applyUnlocks, gm, MP.pendingUnlocks); MP.pendingUnlocks = nil end
                if MP.peers[MP.hostId] then MP.peers[MP.hostId].lastSeen = now() end
                send(MP.hostId, { t = "ready" })
                MP.status = "Playing with " .. hostName()
                event("Loaded host's empire")
                closeOverlay()
                -- the join started from our (UI-only) panel and the level was opened directly, so the
                -- game's own "start playing" step never ran: hand input back to the game
                pcall(function()
                    local pc = Core.playerController()
                    Core.wbl():SetInputMode_GameOnly(pc, false)
                    pc.bShowMouseCursor = false
                    pcall(function() pc:SetIgnoreMoveInput(false); pc:SetIgnoreLookInput(false) end)
                    pcall(function() pc:ResetIgnoreInputFlags() end)
                    pcall(function() local gm = Core.gameManager(); if gm then gm:EnableInput(pc) end end)
                    log("joiner: input handed back to the game")
                end)
                modCall("onSessionStart", "client")
            end
            modCall("onLevelLoaded")
        end)
    end)
end)

-- Main menu: read the game build, end sessions that can't continue there, show pending messages.
Core.onNew("/Game/UI/MainMenu/UI_MainMenu.UI_MainMenu_C", function(menu)
    local gen = UI.gen
    ExecuteWithDelay(600, function()
        ExecuteInGameThread(function()
            pcall(function()
                if gen ~= UI.gen or not menu:IsValid() then return end
                local t = menu.Text_Default_C_0:GetText():ToString()
                if t and t ~= "" then MP.build.label = t end
            end)
            -- the host went back to the main menu, or a joiner quit to it from the pause menu
            if MP.role == "host" or (MP.role == "client" and MP.inWorld) then
                MP.leave({ quiet = true })
            end
            if MP.pendingNotice then
                local n = MP.pendingNotice
                MP.pendingNotice = nil
                ExecuteWithDelay(400, function()
                    ExecuteInGameThread(function() UI.notice(n.title, n.body, "OK") end)
                end)
            end
        end)
    end)
end)

----------------------------------------------------------------- commands
RegisterConsoleCommandGlobalHandler("dlt_mp_host", function(_, p) ExecuteInGameThread(function() MP.host(p[1]) end); return true end)
RegisterConsoleCommandGlobalHandler("dlt_mp_join", function(_, p)
    ExecuteInGameThread(function()
        if p[1] == "file" then MP.join(nil, "file") else MP.join(p[1]) end
        if MP.joinError then log("join refused: %s", MP.joinError) end
    end)
    return true
end)
-- Dev: join by code the way the panel's Join button does. With no code, reads the code the host
-- wrote to <netdir>/lastcode.txt (two-window tests).
RegisterConsoleCommandGlobalHandler("dlt_mp_join_code", function(_, p)
    ExecuteInGameThread(function()
        local raw = table.concat(p or {}, " ")
        if raw == "" then raw = (Core.readFile(T.netDir() .. "lastcode.txt") or ""):gsub("%s+", "") end
        log("join_code: '%s'", raw)
        if MP.setCode then MP.setCode(raw) end
        local code, err = MP.checkCode(raw)
        MP.joinError = err
        if code then MP.join(code) end
        if MP.joinError then log("join refused: %s", MP.joinError) end
    end)
    return true
end)
-- Dev: teleport yourself in front of the host (for checking puppets in tests).
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_front", function()
    ExecuteInGameThread(function()
        local h = MP.hostId and MP.peers[MP.hostId]
        local gm = Core.gameManager()
        if not (h and h.pos and gm) then log("dev_front: no host position"); return end
        local yaw = math.rad(h.pos.yaw or 0)
        local x, y = h.pos.x + math.cos(yaw) * 400, h.pos.y + math.sin(yaw) * 400
        pcall(function() Core.playerController():SetControlRotation({ Pitch = 0, Yaw = (h.pos.yaw or 0) + 180, Roll = 0 }) end)
        gm:K2_SetActorLocationAndRotation({ X = x, Y = y, Z = h.pos.z + 100 },
            { Pitch = 0, Yaw = (h.pos.yaw or 0) + 180, Roll = 0 }, false, {}, true)
        log("dev_front: moved to %.0f %.0f", x, y)
    end)
    return true
end)

-- Dev: a joiner keeps the host's hotbar (to test held items from the joiner's side).
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_keephotbar", function() MP.devKeepHotbar = true; return true end)
-- Dev: "dlt_mp_dev_fakever 1.9.0" makes this joiner's hello claim that version (no argument: back to normal)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_fakever", function(_, p)
    MP.devFakeVersion = (p[1] and p[1] ~= "") and p[1] or nil
    log("dev: hello version = %s", tostring(MP.devFakeVersion or MOD_VERSION))
    return true
end)

RegisterConsoleCommandGlobalHandler("dlt_mp_dev_clearhotbar", function()
    ExecuteInGameThread(function() local gm = Core.gameManager(); if gm then clearHotbar(gm) end end)
    return true
end)

-- Dev: unlock counts, and "dlt_mp_dev_unlocks drop <Array>" removes the last entry of an array
-- (to test that the host's lists are re-applied on a joiner).
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_unlocks", function(_, p)
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not gm then log("unlocks: no gm"); return end
        if p[1] == "drop" and p[2] then
            pcall(function()
                local list = {}
                Core.forEach(gm[p[2]], function(_, e) list[#list + 1] = e:get() end)
                local last = table.remove(list)
                gm[p[2]] = list
                log("unlocks: dropped %s from %s", last and classPath(last) or "?", p[2])
            end)
        end
        local u = readUnlocks(gm)
        for _, name in ipairs(UNLOCK_ARRAYS) do log("unlocks %s = %d", name, #(u[name] or {})) end
    end)
    return true
end)

-- Dev (screenshots): a camera up in a corner looking down at you and the first other player, with your own body
-- shown as a puppet. dlt_mp_dev_cam corner [side 1|-1] [distance cm] [height cm] | off
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_cam", function(_, p)
    ExecuteInGameThread(function()
        local gm, pc = Core.gameManager(), Core.playerController()
        if not (gm and pc) then return end
        if p[1] == "off" then
            pcall(function() pc:SetViewTargetWithBlend(gm, 0.3, 0, 0, false) end)
            if MP.devCam then pcall(function() MP.devCam:K2_DestroyActor() end); MP.devCam = nil end
            MP.selfPuppet, MP.selfPos = false, nil
            pcall(Puppets.remove, "self")
            log("dev cam off")
            return
        end
        local side, dist, height = tonumber(p[2]) or 1, tonumber(p[3]) or 450, tonumber(p[4]) or 300
        local l = gm:K2_GetActorLocation()
        local o = nil
        for _, peer in pairs(MP.peers) do if peer.pos then o = peer.pos; break end end
        local mx, my, mz = l.X, l.Y, l.Z
        local dx, dy = 1, 0
        if o then
            mx, my, mz = (l.X + o.x) / 2, (l.Y + o.y) / 2, (l.Z + o.z + 90) / 2
            local len = math.sqrt((o.x - l.X) ^ 2 + (o.y - l.Y) ^ 2)
            if len > 1 then dx, dy = (o.x - l.X) / len, (o.y - l.Y) / len end
        end
        -- off to one side of the line between the two players, a little behind me, up high
        local cx = mx - dy * dist * side - dx * dist * 0.35
        local cy = my + dx * dist * side - dy * dist * 0.35
        local cz = mz + height
        if p[1] == "auto" then
            -- try directions around the players (mostly behind where I face), 35 degrees down onto them; keep the one
            -- with the most open space, and stop short of any wall or roof on the way
            local want = tonumber(p[2]) or 450
            local fy = 0
            pcall(function() fy = pc:GetControlRotation().Yaw end)
            local best, bestD = nil, -1
            for _, off in ipairs({ 0, 25, -25, 50, -50, 75, -75, 110, -110, 180 }) do
                local yawR = math.rad(fy + 180 + off)
                local el = math.rad(35)
                local tx = mx + math.cos(yawR) * math.cos(el) * want
                local ty = my + math.sin(yawR) * math.cos(el) * want
                local tz = mz + 60 + math.sin(el) * want
                local free = want
                local hit, out
                pcall(function()
                    hit, out = Core.ksl():LineTraceSingle(pc, { X = mx, Y = my, Z = mz + 60 }, { X = tx, Y = ty, Z = tz }, 0, false,
                        { gm }, 0, {}, true, { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0)
                end)
                if hit then
                    pcall(function() free = out.Distance end)
                    if type(free) ~= "number" then free = 0 end
                end
                -- prefer straight behind when it's nearly as open
                local score = free - math.abs(off) * 0.6
                if score > bestD then bestD, best = score, { yaw = yawR, el = el, d = math.max(120, math.min(want, free - 45)) } end
            end
            cx = mx + math.cos(best.yaw) * math.cos(best.el) * best.d
            cy = my + math.sin(best.yaw) * math.cos(best.el) * best.d
            cz = mz + 60 + math.sin(best.el) * best.d
            mz = mz + 20 -- aim at the bodies, a little above the middle
            log("dev cam auto: %d cm free (asked %d)", math.floor(best.d), want)
        end
        local yaw = math.deg(math.atan(my - cy, mx - cx))
        local pitch = -math.deg(math.atan(cz - mz, math.sqrt((mx - cx) ^ 2 + (my - cy) ^ 2)))
        if not MP.devCam or not Core.valid(MP.devCam) then
            local cls = StaticFindObject("/Script/Engine.CameraActor")
            local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = cx, Y = cy, Z = cz }, Scale3D = { X = 1, Y = 1, Z = 1 } }
            local gps = Core.gameplayStatics()
            pcall(function() MP.devCam = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0); gps:FinishSpawningActor(MP.devCam, xf, 0) end)
        end
        if not Core.valid(MP.devCam) then log("dev cam: spawn failed"); return end
        pcall(function() MP.devCam:K2_SetActorLocationAndRotation({ X = cx, Y = cy, Z = cz }, { Pitch = pitch, Yaw = yaw, Roll = 0 }, false, {}, false) end)
        pcall(function() MP.devCam.CameraComponent:SetFieldOfView(80) end)
        MP.selfPuppet = true
        pcall(function() pc:SetViewTargetWithBlend(MP.devCam, 0, 0, 0, false) end)
        log("dev cam at %.0f %.0f %.0f pitch %.0f yaw %.0f", cx, cy, cz, pitch, yaw)
    end)
    return true
end)

-- Dev (trailer): smooth camera moves around the midpoint of me and the first other player, in WORLD angles (so a shot
-- doesn't depend on where anyone faces), easing in and out, pulled in front of any wall every frame.
--   dlt_mp_dev_campath orbit <seconds> <radius> <height> <fromDeg> <toDeg>
--   dlt_mp_dev_campath push  <seconds> <deg> <height> <fromRadius> <toRadius>
--   dlt_mp_dev_campath crane <seconds> <deg> <radius> <fromHeight> <toHeight>
-- Each logs "TRAILER shot <mode> start/end" with the time, for cutting the recording.
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_campath", function(_, p)
    ExecuteInGameThread(function()
        local gm, pc = Core.gameManager(), Core.playerController()
        if not (gm and pc and MP.dev) then return end
        local mode, secs = p[1] or "orbit", tonumber(p[2]) or 6
        local a, b, c, d = tonumber(p[3]) or 300, tonumber(p[4]) or 170, tonumber(p[5]) or 0, tonumber(p[6]) or 60
        local function center()
            if MP.camCenter then return MP.camCenter[1], MP.camCenter[2], MP.camCenter[3] end
            local l = gm:K2_GetActorLocation()
            for _, peer in pairs(MP.peers) do
                if peer.pos then return (l.X + peer.pos.x) / 2, (l.Y + peer.pos.y) / 2, (l.Z + peer.pos.z + 90) / 2 end
            end
            return l.X, l.Y, l.Z
        end
        if not MP.devCam or not Core.valid(MP.devCam) then
            local cls = StaticFindObject("/Script/Engine.CameraActor")
            local l = gm:K2_GetActorLocation()
            local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z + 200 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
            local gps = Core.gameplayStatics()
            pcall(function() MP.devCam = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0); gps:FinishSpawningActor(MP.devCam, xf, 0) end)
            pcall(function() MP.devCam.CameraComponent:SetFieldOfView(75) end)
        end
        if not Core.valid(MP.devCam) then log("campath: no camera"); return end
        MP.selfPuppet = true
        pcall(function() pc:SetViewTargetWithBlend(MP.devCam, 0, 0, 0, false) end)
        MP.camPathId = (MP.camPathId or 0) + 1
        local id, t0 = MP.camPathId, os.clock()
        log("TRAILER shot %s start %.3f", mode, os.clock())
        local function ease(t) return t * t * (3 - 2 * t) end
        local function step()
            if MP.camPathId ~= id or not Core.valid(MP.devCam) then return end
            local t = math.min(1, (os.clock() - t0) / secs)
            local k = ease(t)
            local mx, my, mz = center()
            local deg, rad, h
            if mode == "orbit" then deg, rad, h = c + (d - c) * k, a, b
            elseif mode == "push" then deg, h, rad = a, b, c + (d - c) * k
            else deg, rad, h = a, b, c + (d - c) * k end
            local r = math.rad(deg)
            local tx, ty, tz = mx + math.cos(r) * rad, my + math.sin(r) * rad, mz + h
            -- stay in front of walls / under roofs: trace from the subject out to the camera spot
            pcall(function()
                local hit, out = Core.ksl():LineTraceSingle(pc, { X = mx, Y = my, Z = mz + 40 }, { X = tx, Y = ty, Z = tz }, 0, false,
                    { gm }, 0, {}, true, { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0)
                if hit and out and type(out.Distance) == "number" then
                    local full = math.sqrt((tx - mx) ^ 2 + (ty - my) ^ 2 + (tz - mz - 40) ^ 2)
                    local f = math.max(0.25, (out.Distance - 35) / full)
                    tx, ty, tz = mx + (tx - mx) * f, my + (ty - my) * f, mz + 40 + (tz - mz - 40) * f
                end
            end)
            local yaw = math.deg(math.atan(my - ty, mx - tx))
            local pitch = -math.deg(math.atan(tz - mz, math.sqrt((mx - tx) ^ 2 + (my - ty) ^ 2)))
            pcall(function() MP.devCam:K2_SetActorLocationAndRotation({ X = tx, Y = ty, Z = tz }, { Pitch = pitch, Yaw = yaw, Roll = 0 }, false, {}, false) end)
            if t < 1 then ExecuteWithDelay(16, step) else log("TRAILER shot %s end %.3f", mode, os.clock()) end
        end
        step()
    end)
    return true
end)
-- Dev (trailer): game HUD off/on (the mod's own chat feed stays), and the name other players see on my tag
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_hud", function(_, p)
    ExecuteInGameThread(function()
        local vis = (p[1] == "on") and 4 or 1 -- SelfHitTestInvisible / Collapsed
        MP.trailer = p[1] ~= "on"
        local n = 0
        for _, w in ipairs(FindAllOf("HUDUI_C") or {}) do
            if w:IsValid() then pcall(function() w:SetVisibility(vis) end); n = n + 1 end
        end
        log("hud %s (%d)", p[1] or "off", n)
    end)
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_name", function(_, p)
    if MP.dev and p[1] then MP.myName = table.concat(p, " "); MP.trailerName = true; log("name -> %s", MP.myName) end
    return true
end)
-- Dev (trailer): pin the camera's subject point. "here" = midpoint of the players now, "x y z" = a world point,
-- "off" = follow the players again.
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_camcenter", function(_, p)
    ExecuteInGameThread(function()
        if p[1] == "off" then MP.camCenter = nil
        elseif p[1] == "self" then
            local gm = Core.gameManager()
            if not gm then return end
            local l = gm:K2_GetActorLocation()
            MP.camCenter = { l.X + (tonumber(p[2]) or 0), l.Y + (tonumber(p[3]) or 0), l.Z + (tonumber(p[4]) or 0) }
        elseif p[1] == "here" then
            local gm = Core.gameManager()
            if not gm then return end
            local l = gm:K2_GetActorLocation()
            local c = { l.X, l.Y, l.Z }
            for _, peer in pairs(MP.peers) do
                if peer.pos then c = { (l.X + peer.pos.x) / 2, (l.Y + peer.pos.y) / 2, (l.Z + peer.pos.z + 90) / 2 }; break end
            end
            MP.camCenter = c
        else MP.camCenter = { tonumber(p[1]) or 0, tonumber(p[2]) or 0, tonumber(p[3]) or 0 } end
        log("cam center %s", MP.camCenter and string.format("%.0f %.0f %.0f", MP.camCenter[1], MP.camCenter[2], MP.camCenter[3]) or "follow")
    end)
    return true
end)
-- Dev (trailer): walk my character to a WORLD point (x y) at <speed> cm/s, facing the way it walks, then turn to face
-- <faceX faceY> if given. Moves are swept, so walls stop it rather than letting it pass through.
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_walkto", function(_, p)
    local tx, ty, speed = tonumber(p[1]), tonumber(p[2]), tonumber(p[3]) or 250
    local fx, fy = tonumber(p[4]), tonumber(p[5])
    if not (tx and ty) then return true end
    MP.walkId = (MP.walkId or 0) + 1
    if speed >= 2000 then -- teleport (no sweep: through closed doors), then face the given point
        ExecuteInGameThread(function()
            local gm, pc = Core.gameManager(), Core.playerController()
            if not gm then return end
            local l = gm:K2_GetActorLocation()
            pcall(function() gm:K2_SetActorLocation({ X = tx, Y = ty, Z = l.Z + 5 }, false, {}, true) end)
            if fx and fy and pc then pcall(function() pc:SetControlRotation({ Pitch = -5, Yaw = math.deg(math.atan(fy - ty, fx - tx)), Roll = 0 }) end) end
            log("walkto teleported to %.0f %.0f", tx, ty)
        end)
        return true
    end
    local id, last = MP.walkId, os.clock()
    local function step()
        if MP.walkId ~= id then return end
        local gm, pc = Core.gameManager(), Core.playerController()
        if not (gm and pc) then return end
        local now = os.clock()
        local dt = math.min(0.1, now - last); last = now
        local l = gm:K2_GetActorLocation()
        local dx, dy = tx - l.X, ty - l.Y
        local d = math.sqrt(dx * dx + dy * dy)
        local mv = speed * dt
        if d <= mv + 1 then
            pcall(function() gm:K2_SetActorLocation({ X = tx, Y = ty, Z = l.Z }, true, {}, true) end)
            if fx and fy then pcall(function() pc:SetControlRotation({ Pitch = -15, Yaw = math.deg(math.atan(fy - ty, fx - tx)), Roll = 0 }) end) end
            log("walkto done at %.0f %.0f", tx, ty)
            return
        end
        pcall(function()
            gm:K2_SetActorLocation({ X = l.X + dx / d * mv, Y = l.Y + dy / d * mv, Z = l.Z }, true, {}, true)
            pc:SetControlRotation({ Pitch = -10, Yaw = math.deg(math.atan(dy, dx)), Roll = 0 })
        end)
        ExecuteWithDelay(16, function() ExecuteInGameThread(step) end)
    end
    ExecuteInGameThread(step)
    return true
end)
-- Dev (demo): walk for real (the pawn's own movement input, so the game animates and the camera follows) to a
-- WORLD point x y, turning the view smoothly toward the walk direction; then look at <faceX faceY> if given.
--   dlt_mp_dev_go <x> <y> [faceX faceY] [speed 0..1]
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_go", function(_, p)
    local tx, ty = tonumber(p[1]), tonumber(p[2])
    local fx, fy, sp = tonumber(p[3]), tonumber(p[4]), tonumber(p[5]) or 0.55
    if not (tx and ty) then return true end
    MP.goId = (MP.goId or 0) + 1
    local id, t0 = MP.goId, os.clock()
    ExecuteInGameThread(function()
        local pc = Core.playerController()
        if not pc then return end
        local ig = false
        pcall(function() ig = pc:IsMoveInputIgnored() end)
        pcall(function() pc:ResetIgnoreMoveInput(); pc:SetIgnoreMoveInput(false) end)
        pcall(function() Core.wbl():SetInputMode_GameOnly(pc, false) end)
        local mm = "?"
        pcall(function() mm = tostring(Core.gameManager().CharacterMovement.MovementMode) end)
        log("go: move input was %s, movement mode %s", ig and "IGNORED" or "on", mm)
    end)
    local function turnTo(pc, yaw, rate)
        pcall(function()
            local r = pc:GetControlRotation()
            local d = (yaw - r.Yaw + 540) % 360 - 180
            local pitch = r.Pitch > 180 and r.Pitch - 360 or r.Pitch
            pc:SetControlRotation({ Pitch = pitch * 0.9 - 4 * 0.1, Yaw = r.Yaw + d * rate, Roll = 0 })
        end)
    end
    local function step()
        if MP.goId ~= id then return end
        local gm, pc = Core.gameManager(), Core.playerController()
        if not (gm and pc) then return end
        local l = gm:K2_GetActorLocation()
        local dx, dy = tx - l.X, ty - l.Y
        local d = math.sqrt(dx * dx + dy * dy)
        if d < 25 or os.clock() - t0 > 20 then
            if fx and fy then
                local yaw = math.deg(math.atan(fy - l.Y, fx - l.X))
                local n = 0
                local function face()
                    n = n + 1
                    local pc2 = Core.playerController()
                    if pc2 and MP.goId == id and n < 90 then turnTo(pc2, yaw, 0.05); ExecuteWithDelay(16, function() ExecuteInGameThread(face) end) end
                end
                face()
            end
            pcall(function() if MP.goSpeed0 then gm.CharacterMovement.MaxWalkSpeed = MP.goSpeed0 end end)
            log("go done at %.0f %.0f", l.X, l.Y)
            return
        end
        turnTo(pc, math.deg(math.atan(dy, dx)), 0.1)
        if not MP.goNav or MP.goNav ~= id then
            -- path-following walk on the level's nav mesh (the game animates it like a player walking)
            MP.goNav = id
            pcall(function()
                local cm = gm.CharacterMovement
                MP.goSpeed0 = MP.goSpeed0 or cm.MaxWalkSpeed
                cm.MaxWalkSpeed = 170 * (sp / 0.55)
            end)
            local ok = pcall(function()
                StaticFindObject("/Script/AIModule.Default__AIBlueprintHelperLibrary"):SimpleMoveToLocation(pc, { X = tx, Y = ty, Z = l.Z })
            end)
            log("go: nav move %s", ok and "started" or "failed")
        end
        ExecuteWithDelay(16, function() ExecuteInGameThread(step) end)
    end
    ExecuteInGameThread(step)
    return true
end)
-- Dev (demo): keep the view smoothly on the partner (their chest) until "off"
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_track", function(_, p)
    MP.trackId = (MP.trackId or 0) + 1
    if p[1] == "off" then return true end
    local id = MP.trackId
    local function step()
        if MP.trackId ~= id then return end
        local gm, pc = Core.gameManager(), Core.playerController()
        if gm and pc then
            for _, peer in pairs(MP.peers) do
                if peer.pos then
                    pcall(function()
                        local l, r = gm:K2_GetActorLocation(), pc:GetControlRotation()
                        local dx, dy, dz = peer.pos.x - l.X, peer.pos.y - l.Y, (peer.pos.z + 120) - (l.Z + 60)
                        local yaw = math.deg(math.atan(dy, dx))
                        local pitch = math.deg(math.atan(dz, math.sqrt(dx * dx + dy * dy)))
                        local cp = r.Pitch > 180 and r.Pitch - 360 or r.Pitch
                        local d = (yaw - r.Yaw + 540) % 360 - 180
                        pc:SetControlRotation({ Pitch = cp + (pitch - cp) * 0.08, Yaw = r.Yaw + d * 0.08, Roll = 0 })
                    end)
                    break
                end
            end
        end
        ExecuteWithDelay(16, function() ExecuteInGameThread(step) end)
    end
    ExecuteInGameThread(step)
    return true
end)
-- Dev (trailer): hide placed props whose class name contains <text> within <radius> cm of me (e.g. a fan in the shot)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_hideprop", function(_, p)
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not (gm and p[1]) then return end
        local want, rad = p[1]:lower(), tonumber(p[2]) or 800
        local l = gm:K2_GetActorLocation()
        local n = 0
        for _, a in ipairs(FindAllOf("Actor") or {}) do
            if a:IsValid() then
                local ok, name = pcall(function() return a:GetClass():GetFName():ToString() end)
                if ok and name and name:lower():find(want, 1, true) then
                    local al = a:K2_GetActorLocation()
                    if (al.X - l.X) ^ 2 + (al.Y - l.Y) ^ 2 < rad * rad then
                        pcall(function() a:SetActorHiddenInGame(true) end); n = n + 1
                        log("hid %s at %.0f %.0f", name, al.X, al.Y)
                    end
                end
            end
        end
        log("hideprop %s: %d hidden", want, n)
    end)
    return true
end)
-- Dev: list placed actor classes near me (to find a prop's class name)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_near", function(_, p)
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not gm then return end
        local rad = tonumber(p[1]) or 600
        local l = gm:K2_GetActorLocation()
        local seen = {}
        for _, a in ipairs(FindAllOf("Actor") or {}) do
            if a:IsValid() then
                pcall(function()
                    local al = a:K2_GetActorLocation()
                    if (al.X - l.X) ^ 2 + (al.Y - l.Y) ^ 2 < rad * rad then
                        local name = a:GetClass():GetFName():ToString()
                        if not seen[name] then seen[name] = true; log("near: %s at %.0f %.0f %.0f", name, al.X, al.Y, al.Z) end
                    end
                end)
            end
        end
    end)
    return true
end)
-- Dev (grip review): camera at <fwd> <right> <up> cm from me in MY facing frame, looking at my centre + <lookUp> cm
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_camrel", function(_, p)
    ExecuteInGameThread(function()
        local gm, pc = Core.gameManager(), Core.playerController()
        if not (gm and pc and MP.dev) then return end
        local f, r, u, lu = tonumber(p[1]) or 150, tonumber(p[2]) or 0, tonumber(p[3]) or 0, tonumber(p[4]) or 0
        local l = gm:K2_GetActorLocation()
        local yaw = 0
        pcall(function() yaw = pc:GetControlRotation().Yaw end)
        local a = math.rad(yaw)
        local fx, fy, rx, ry = math.cos(a), math.sin(a), -math.sin(a), math.cos(a)
        local cx, cy, cz = l.X + fx * f + rx * r, l.Y + fy * f + ry * r, l.Z + u
        local tx, ty, tz = l.X, l.Y, l.Z + lu
        local cyaw = math.deg(math.atan(ty - cy, tx - cx))
        local cp = math.deg(math.atan(tz - cz, math.sqrt((tx - cx) ^ 2 + (ty - cy) ^ 2)))
        if not MP.devCam or not Core.valid(MP.devCam) then
            local cls = StaticFindObject("/Script/Engine.CameraActor")
            local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = cx, Y = cy, Z = cz }, Scale3D = { X = 1, Y = 1, Z = 1 } }
            local gps = Core.gameplayStatics()
            pcall(function() MP.devCam = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0); gps:FinishSpawningActor(MP.devCam, xf, 0) end)
        end
        if not Core.valid(MP.devCam) then return end
        pcall(function() MP.devCam:K2_SetActorLocationAndRotation({ X = cx, Y = cy, Z = cz }, { Pitch = cp, Yaw = cyaw, Roll = 0 }, false, {}, false) end)
        pcall(function() MP.devCam.CameraComponent:SetFieldOfView(tonumber(p[5]) or 50) end)
        MP.selfPuppet = true
        pcall(function() pc:SetViewTargetWithBlend(MP.devCam, 0, 0, 0, false) end)
    end)
    return true
end)
-- Dev (grip review): show <class path> as the item I hold on my own puppet (the item is spawned far below the map)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_hold", function(_, p)
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not (gm and MP.dev) then return end
        if MP.devHold then pcall(function() if MP.devHold:IsValid() then MP.devHold:K2_DestroyActor() end end); MP.devHold = nil end
        if not p[1] or p[1] == "off" then return end
        local cls = Core.load(p[1])
        if not (cls and cls:IsValid()) then pcall(LoadAsset, (p[1]:gsub("%.[^/]*$", ""))); cls = StaticFindObject(p[1]) end
        if not (cls and cls:IsValid()) then log("hold: no class %s", p[1]); return end
        local l = gm:K2_GetActorLocation()
        local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z - 8000 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
        local gps, a = Core.gameplayStatics(), nil
        pcall(function() a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0); gps:FinishSpawningActor(a, xf, 0) end)
        if not (a and a:IsValid()) then log("hold: spawn failed"); return end
        pcall(function() a:SetActorHiddenInGame(true) end)
        pcall(function() a:SetActorEnableCollision(false) end)
        pcall(function() a.StaticMesh:SetSimulatePhysics(false) end)
        MP.devHold = a
        log("hold %s", p[1])
    end)
    return true
end)
-- Dev: list the mesh components of the dev-held item (why an item shows nothing on a puppet)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_comps", function()
    ExecuteInGameThread(function()
        local a = MP.devHold
        if not (a and a:IsValid()) then log("comps: no dev item"); return end
        local addr = a:GetAddress()
        local all = {}
        for _, k in ipairs({ "StaticMeshComponent", "SkeletalMeshComponent", "InstancedStaticMeshComponent" }) do
            for _, c in ipairs(FindAllOf(k) or {}) do
                pcall(function() if c:GetOwner():GetAddress() == addr then all[#all + 1] = c end end)
            end
        end
        log("comps: %d", #all)
        for _, c in ipairs(all) do
            local okc, errc = pcall(function()
                local cc = c
                local sm, nm = "", cc:GetClass():GetFName():ToString()
                pcall(function() sm = cc.StaticMesh:GetFName():ToString() end)
                pcall(function() if sm == "" then sm = "SK:" .. cc.SkeletalMeshAsset:GetFName():ToString() end end)
                local vis, hid, bb = "?", "?", "?"
                pcall(function() vis = tostring(cc:IsVisible()) end)
                pcall(function() hid = tostring(cc.bHiddenInGame) end)
                pcall(function() local b = cc.StaticMesh:GetBoundingBox(); bb = string.format("%.1f %.1f %.1f", b.Max.X - b.Min.X, b.Max.Y - b.Min.Y, b.Max.Z - b.Min.Z) end)
                log("comp %s %s mesh=%s visible=%s hidden=%s size=%s", cc:GetFName():ToString(), nm, sm, vis, hid, bb)
            end)
            if not okc then log("comp error %s", tostring(errc)) end
        end
    end)
    return true
end)
-- Dev (trailer): log the wall clock for cutting the recording
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_mark", function(_, p)
    log("TRAILER mark %s %.3f", tostring(p[1]), os.clock())
    return true
end)

-- Dev: turn the camera to face the first other player.
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_look", function()
    ExecuteInGameThread(function()
        local gm, pc = Core.gameManager(), Core.playerController()
        for _, p in pairs(MP.peers) do
            if p.pos and gm and pc then
                local l = gm:K2_GetActorLocation()
                local yaw = math.deg(math.atan(p.pos.y - l.Y, p.pos.x - l.X))
                pc:SetControlRotation({ Pitch = -5, Yaw = yaw, Roll = 0 })
                return
            end
        end
    end)
    return true
end)

-- Dev: walk sideways for 3 s at ~300 cm/s (to check the puppet walk animation).
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_walk", function()
    local n = 0
    local h
    h = LoopInGameThreadWithDelay(33, function()
        n = n + 1
        local gm = Core.gameManager()
        if gm then
            pcall(function()
                local l, r = gm:K2_GetActorLocation(), gm:K2_GetActorRotation()
                local yr = math.rad(r.Yaw + 90)
                gm:K2_SetActorLocation({ X = l.X + math.cos(yr) * 10, Y = l.Y + math.sin(yr) * 10, Z = l.Z }, false, {}, true)
            end)
        end
        if n >= 90 then CancelDelayedAction(h) end
    end)
    return true
end)

-- Dev: a purchase the way the game's shop pays (PlayerCharacter.InterfaceSpendMoney), and a 2.5 s watch of the
-- balance every frame (logs each change and the whole sequence: a bounce shows as up-down-up).
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_spend", function(_, p)
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not gm then return end
        local n = math.tointeger(tonumber(p[1]) or 50) or 50
        local before = gm.Money
        local ok, err = pcall(function() gm:InterfaceSpendMoney(FText("Test purchase"), n, {}) end)
        log("dev spend %d: %s -> %s (%s)", n, tostring(before), tostring(gm.Money), ok and "ok" or tostring(err))
    end)
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_moneywatch", function()
    ExecuteInGameThread(function()
        local seq, last, frames, t0, h = {}, nil, 0, now(), nil
        h = LoopInGameThreadWithDelay(1, function()
            frames = frames + 1
            local v
            pcall(function() v = Core.gameManager().Money end)
            if v ~= last then seq[#seq + 1] = tostring(v); last = v end
            if now() - t0 > 2.5 then
                CancelDelayedAction(h)
                log("MONEYSEQ %d frames: %s", frames, table.concat(seq, " -> "))
            end
        end)
    end)
    return true
end)
-- Dev: the host panel's Copy button action (same function)
RegisterConsoleCommandGlobalHandler("dlt_mp_copy", function()
    ExecuteInGameThread(function()
        if MP.copyCode and MP.code then MP.copyCode(MP.code) else log("copy: no code") end
    end)
    return true
end)

RegisterConsoleCommandGlobalHandler("dlt_mp_leave", function() ExecuteInGameThread(function() MP.leave() end); return true end)

----------------------------------------------------------------- network stats / dev tests
-- dlt_mp_net: RTT, messages per second, retransmits, out-of-order, duplicates, queue sizes.
local function netReport()
    local net = MP.net
    if not (net and net.stats) then log("net: no session"); return end
    local s = net:stats()
    local t = s.totals
    log("net: out %.1f msg/s, in %.1f msg/s | sent %d recv %d | packets out %d in %d | bytes out %d in %d",
        s.outPerSec, s.inPerSec, t.sentMsgs, t.recvMsgs, t.packetsOut, t.packetsIn, t.bytesOut, t.bytesIn)
    log("net: retransmits %d, out-of-order buffered %d, duplicates dropped %d, stream resets %d, nacks %d, oversize unreliable %d, sim-dropped %d (drop rate %.0f%%)",
        t.retrans, t.ooo, t.dups, t.resets, t.nacks, t.oversize or 0, t.simDropped, (s.dropRate or 0) * 100)
    log("net: pump ticks %d, biggest batch %d", MP.netStats.ticks, MP.netStats.maxBatch)
    for peer, p in pairs(s.peers) do
        log("net: peer %s rtt %s ms (last %s, var %s) | unacked %d (%d bytes) | rx buffered %d next %d | tx next %d | sent %d recv %d retx %d ooo %d dup %d",
            peer, p.srtt and string.format("%.1f", p.srtt) or "-", p.lastRtt and string.format("%.1f", p.lastRtt) or "-",
            p.rttvar and string.format("%.1f", p.rttvar) or "-", p.unacked, p.unackedBytes, p.rxBuffered, p.rxExpected, p.txNext,
            p.st.sent, p.st.recv, p.st.retrans, p.st.ooo, p.st.dups)
    end
    if MP.pingStats and MP.pingStats.n > 0 then
        local ps = MP.pingStats
        log("net: ping %d samples: rtt avg %.1f ms min %.1f max %.1f | one-way avg %.1f ms min %.1f max %.1f%s",
            ps.n, ps.rtt / ps.n, ps.rttMin, ps.rttMax, ps.ow / math.max(1, ps.owN), ps.owMin or 0, ps.owMax or 0,
            ps.owN > 0 and " (wall clock)" or " (one-way n/a)")
    end
end
RegisterConsoleCommandGlobalHandler("dlt_mp_net", function()
    ExecuteInGameThread(function() pcall(netReport) end)
    return true
end)

-- dlt_mp_net_drop <percent>: drop that share of MY outgoing packets (data AND acks), to test recovery.
RegisterConsoleCommandGlobalHandler("dlt_mp_net_drop", function(_, p)
    ExecuteInGameThread(function()
        if MP.net then MP.net.dropRate = (tonumber(p[1]) or 0) / 100 end
        log("net: simulated send drop %s%%", tostring(p[1] or 0))
    end)
    return true
end)

-- Wall clock in ms (UTC, 0.1 µs ticks) shared by both windows on one PC; nil if it can't be read.
local function wallMs()
    local ms
    pcall(function()
        registerDateTime()
        local dt = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):UtcNow()
        local ticks = dt.Ticks
        if type(dt) == "userdata" and dt.get then ticks = dt:get().Ticks end
        if ticks then ms = (ticks % 864000000000) / 10000 end -- ms within the day (keeps float precision)
    end)
    return ms
end

-- dlt_mp_net_ping [n]: n reliable pings (one per frame-ish, 50 ms apart) to every direct peer.
-- RTT from my clock; one-way from the UTC wall clock both windows share.
MP.on("np", function(from, m)
    local w = wallMs()
    route(from, { t = "npr", id = m.id, c = m.c, w0 = m.w, w1 = w })
end)
MP.on("npr", function(_, m)
    local ps = MP.pingStats
    if not ps then return end
    local rtt = (os.clock() - (m.c or os.clock())) * 1000
    ps.n, ps.rtt = ps.n + 1, ps.rtt + rtt
    ps.rttMin, ps.rttMax = math.min(ps.rttMin, rtt), math.max(ps.rttMax, rtt)
    if m.w0 and m.w1 then
        local ow = m.w1 - m.w0
        if ow < -43200000 then ow = ow + 86400000 end
        if ow >= 0 and ow < 10000 then
            ps.owN, ps.ow = ps.owN + 1, ps.ow + ow
            ps.owMin, ps.owMax = math.min(ps.owMin or ow, ow), math.max(ps.owMax or ow, ow)
        end
    end
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_net_ping", function(_, p)
    local count = tonumber(p[1]) or 20
    MP.pingStats = { n = 0, rtt = 0, rttMin = math.huge, rttMax = 0, owN = 0, ow = 0 }
    local i, h = 0, nil
    h = LoopInGameThreadWithDelay(50, function()
        i = i + 1
        if MP.net then broadcast({ t = "np", id = i, c = os.clock(), w = wallMs() }, true) end
        if i >= count then
            CancelDelayedAction(h)
            ExecuteWithDelay(1500, function() ExecuteInGameThread(function() pcall(netReport) end) end)
        end
    end)
    return true
end)

-- dlt_mp_dev_flood [n]: n reliable numbered messages to every direct peer in one go. The receiver checks
-- that every one arrives exactly once and in order, and logs "flood rx ... RESULT".
local floodRx = {}
MP.on("nf", function(from, m)
    local r = floodRx[from .. ":" .. tostring(m.run)]
    if not r then
        r = { next = 1, got = 0, dup = 0, order = 0, seen = {}, total = m.n, started = os.clock() }
        floodRx[from .. ":" .. tostring(m.run)] = r
    end
    if r.seen[m.i] then r.dup = r.dup + 1 else r.seen[m.i] = true; r.got = r.got + 1 end
    if m.i ~= r.next then r.order = r.order + 1 end
    r.next = m.i + 1
    if r.got == r.total and not r.done then
        r.done = true
        local ok = r.dup == 0 and r.order == 0
        log("flood rx from %s run %s: %d/%d arrived, %d duplicates, %d out of order, %.0f ms -> RESULT %s",
            from, tostring(m.run), r.got, r.total, r.dup, r.order, (os.clock() - r.started) * 1000, ok and "PASS" or "FAIL")
    end
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_flood", function(_, p)
    ExecuteInGameThread(function()
        local n = tonumber(p[1]) or 500
        local run = math.random(1000, 9999)
        for i = 1, n do broadcast({ t = "nf", run = run, i = i, n = n }, true) end
        log("flood tx run %d: %d reliable messages queued to %d peer(s)", run, n, (function() local c = 0 for _ in pairs(MP.peers) do c = c + 1 end return c end)())
        -- report what never completed after 15 s
        ExecuteWithDelay(15000, function() ExecuteInGameThread(function() pcall(netReport) end) end)
    end)
    return true
end)
-- Dev: the action pipeline on a fake "rack" (stock owned by the host). Both players spam takes; exactly
-- `stock` takes must win in total, every loser must roll back, and both views must end equal.
--   dlt_mp_dev_stock <n>     (anyone) set the stock through an action
--   dlt_mp_dev_take <n>      run n takes at once
--   dlt_mp_dev_takecheck     log my view / held / pending
local devRack = { view = 0, held = 0, auth = 0 }
MP.devRack = devRack
if MP.action then
    MP.action.define("dev_stock", {
        entity = function() return "dev:rack" end,
        apply = function(a) devRack.auth = math.tointeger(a.n) or 0; devRack.view = devRack.auth; return devRack.auth end,
        delta = function(_, r) return { stock = r } end,
        onDelta = function(d) devRack.view = d.stock end,
    })
    MP.action.define("dev_take", {
        entity = function() return "dev:rack" end,
        validate = function() if devRack.auth <= 0 then return false, "rack is empty" end return true end,
        apply = function(_, from)
            devRack.auth = devRack.auth - 1
            devRack.view = devRack.auth
            if from == MP.me then devRack.held = devRack.held + 1 end
            return devRack.auth
        end,
        delta = function(_, r) return { stock = r } end,
        onDelta = function(d) devRack.view = d.stock end,
        predict = function() devRack.view = devRack.view - 1; devRack.held = devRack.held + 1; return true end,
        rollback = function() devRack.view = devRack.view + 1; devRack.held = devRack.held - 1 end,
        quiet = true,
    })
end
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_stock", function(_, p)
    ExecuteInGameThread(function() if MP.action then MP.action.run("dev_stock", { n = tonumber(p[1]) or 5 }) end end)
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_take", function(_, p)
    ExecuteInGameThread(function()
        if not MP.action then return end
        local n, ok, bad = tonumber(p[1]) or 10, 0, 0
        for _ = 1, n do
            MP.action.run("dev_take", {}, function(acc)
                if acc then ok = ok + 1 else bad = bad + 1 end
                if ok + bad == n then log("dev_take: %d accepted, %d denied (held %d, view %d)", ok, bad, devRack.held, devRack.view) end
            end)
        end
    end)
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_takecheck", function()
    ExecuteInGameThread(function()
        log("dev rack: view %d held %d authority-stock %d pending %s", devRack.view, devRack.held, devRack.auth,
            tostring(MP.action and MP.action.isPending("dev:rack")))
    end)
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_floodcheck", function()
    for key, r in pairs(floodRx) do
        log("flood rx %s: %d/%d, %d duplicates, %d out of order%s", key, r.got, r.total or 0, r.dup, r.order, r.done and " (complete)" or " (INCOMPLETE)")
    end
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_status", function()
    local n = 0 for _ in pairs(MP.peers) do n = n + 1 end
    log("status: role=%s status=%s peers=%d lobby=%s joinError=%s", tostring(MP.role), MP.status, n, tostring(MP.lobby), tostring(MP.joinError))
    for peer, p in pairs(MP.peers) do log("  peer %s name=%s area=%s", peer, tostring(p.name), tostring(p.area)) end
    return true
end)

-- Steam "Join game" when the game was started by an invite: +connect_lobby <id>
ExecuteWithDelay(12000, function()
    ExecuteInGameThread(function()
        local cl = ""
        pcall(function() cl = Core.ksl():GetCommandLine():ToString() end)
        local id = cl:match("%+connect_lobby%s+(%d+)")
        if id and S.enabled() then log("joining from Steam invite"); MP.join(id) end
    end)
end)

if not S.enabled() then log("disabled in Mods menu") else
    T.registerSteamId()
    pcall(steamEventHooks)
    -- "Join game" / invite accepted in Steam while the game runs: the Blueprint delegates above can't be hooked
    -- from Lua, so DLTHelper registers the Steam callbacks itself and hands us the lobby id here.
    if type(DLTH_SteamJoin) == "function" then
        log("steam join requests: %s", tostring(DLTH_SteamJoin("state")))
        LoopInGameThreadWithDelay(500, function()
            local ok, id = pcall(DLTH_SteamJoin)
            if not ok or not id then return end
            log("steam: join request from Steam -> lobby %s (role %s)", tostring(id), tostring(MP.role))
            if MP.role then
                if MP.lobby == id then return end
                if MP.action and MP.action.notice then pcall(MP.action.notice, "Leave this session first to join that friend.") end
                return
            end
            MP.join(id)
        end)
    else
        log("steam join requests: DLTHelper too old (Join game only works when Steam starts the game)")
    end
    local okPanel, Panel = pcall(require, "panel")
    if okPanel then
        Panel.init(MP, S)
        MP.closePanel = Panel.close
        MP.panelIsOpen = Panel.isOpen
    else
        log("panel failed to load: %s", tostring(Panel))
    end
    -- optional modules that plug in through MP.on / MP.send / MP.broadcast and the session callbacks
    for _, name in ipairs({ "world", "stations", "timesync", "hostonly", "autosync", "extras", "chat", "inventory", "backup", "devshots" }) do
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" then
            MP.modules[#MP.modules + 1] = { name = name, mod = mod }
            if mod.init then
                local ok2, err = pcall(mod.init, MP, S)
                if not ok2 then log("module %s init failed: %s", name, tostring(err)) end
            end
            log("module %s loaded", name)
        elseif ok then
            log("module %s loaded (returned no module table, so no session callbacks)", name)
        elseif tostring(mod):find("not found") then
            log("module %s not present, skipped", name)
        else
            log("module %s failed to load: %s", name, tostring(mod))
        end
    end
end

-- Mod Manager dependency: install it if missing and tell the player on the main menu.
local Deps = require("deps")
Core.onNew("/Game/UI/MainMenu/UI_MainMenu.UI_MainMenu_C", function()
    ExecuteWithDelay(1500, function()
        ExecuteInGameThread(function()
            local ok, installed = pcall(Deps.ensure)
            if not ok then log("dependency check failed: %s", tostring(installed)) end
            if Deps.pendingNotice() then
                Deps.showPopup(function()
                    MP.leave({ quiet = true })
                    MP.removed = true
                end)
            end
        end)
    end)
    return true
end)
log("loaded (protocol %d, version %s)", PROTO, MOD_VERSION)

-- last line: nothing of this mod runs on the game thread before main.lua is done (see Core.start in DLT/core.lua)
Core.start()
