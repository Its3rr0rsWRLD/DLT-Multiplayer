-- autosync.lua: the host's game is the game, a joiner's game shows it (2026-12-19).
--
-- Why: before this, both games ran the whole simulation (dealers, arrests, bills, haste orders, raids...) and the mod
-- copied a hand-written list of fields and undid joiner-side events afterwards. Every gap was a bug (Ignacio
-- arrested only for Owen, "$0" deals, orders never copied). Now:
--  1. JOINER SIMULATION OFF AT THE SOURCE. On a joiner the game's own simulation functions are switched off:
--     DLTHelper (C++) turns the first bytes of each one's compiled Blueprint code into "return" (DLTH_Block), so it
--     does nothing however it is called (timer, event, other Blueprint). Restored when the session ends.
--  2. EVERYTHING SENT AUTOMATICALLY. The host reads every game (Blueprint) property of the synced objects with the
--     engine's own text export (DLTH_Snapshot: arrays of structs, maps, dates... - what Lua could not write) and
--     sends the ones that changed; the joiner writes them back with the engine's own import (DLTH_ImportMany).
--     Nothing is listed per field. EXCLUDE names the few fields other modules own (money, clock, unlocks).
--  3. OUT-OF-SYNC CHECKER. Every 5 s the host sends a fingerprint (hash) of every synced property; the joiner
--     compares and logs the exact fields that differ ("OUT OF SYNC gm.Dealers"). Console: dlt_as [stat|diff|full].
--  Kill switch: ue4ss/Mods/DLT_Data/autosync_off.txt
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.as")

local AS = { sent = 0, recv = 0, writes = 0, fails = 0, checks = 0, diffs = {}, blocked = {}, on = false }
local MP, S
local REC, SEP = "\30", "\31"
local GM_CLS = "/Game/BP/Player/GameManager/GameManager.GameManager_C"

-- synced objects: key -> function returning the live object (or nil)
local function gm() local g = Core.gameManager(); if g and g:IsValid() then return g end end
local function gmPart(name) return function() local g = gm(); if not g then return nil end
    local c; pcall(function() c = g[name] end); if c and c:IsValid() then return c end end end
-- every: seconds between change checks. A check exports every field as text (that IS the comparison), and on a
-- real save the GameManager's drug log and the bank/message histories are big: checking everything twice a
-- second made both games hitch (test.8 on Brady's save, 2026-12-19 22:09). Now one object per tick, each at its
-- own pace; the big phone histories least often.
local TARGETS = {
    { k = "gm", get = gm, own = true, every = 2 }, -- own class only: its parent is the PLAYER Blueprint (hotbar, FOV, input)
    { k = "ph.bills", get = gmPart("PhoneAppComponent_Bills"), every = 4 },
    { k = "ph.cal", get = gmPart("Phoneapp_Component_Calendar"), every = 6 },
    { k = "ph.dealers", get = gmPart("PhoneAppComponent_Dealers"), every = 4 },
    { k = "ph.workers", get = gmPart("PhoneAppComponent_Workers"), every = 6 },
    { k = "ph.bank", get = gmPart("PhoneAppComponent_Bank"), every = 6 },
    { k = "ph.msg", get = gmPart("PhoneAppComponent_Messages"), every = 4 },
    { k = "ph.haste", get = gmPart("PhoneAppComponent_HasteOrder"), every = 3 },
}
-- fields owned elsewhere (main.lua: money, level, unlocks; timesync.lua: clock and rain) or purely local visuals
local EXCLUDE = {
    gm = { Money = true, Level = true, TimeOfDay = true, TimeSpeed = true, NextRainTime = true, RainStopTime = true,
        UnlockedItems = true, ResearchedTiers = true, UnlockedWorkers = true, PurchasedRealEstate = true,
        UnlockedCars = true, UnlockedAreas = true, DefaultItems = true,
        -- holds each property's runtime preview picture (a per-machine transient texture): its text changes all
        -- the time on the host, so it was re-sent and re-written over and over
        CustomRealEstateInfo = true },
    -- the bank app's whole transaction history: it only grows, and rewriting it took 14-17 ms more each time on
    -- Brady's game as a joiner (frame drops that ramped up, test.9 2026-12-20 18:11); money itself is synced
    ["ph.bank"] = { TransactionLog = true },
}
-- synced, but not compared by the checker: each game makes its own runtime preview picture for a property
-- (/Engine/Transient texture), so the text can never match; the property names inside still sync
-- CompletedObjectiveEntries is a map: the engine's text of it can list the same entries in a different order
local CHECK_IGNORE = { gm = { CustomRealEstateInfo = true, CompletedObjectiveEntries = true } }
local function excluded(k, name)
    if name:find("^WeatherTimeLine") then return true end
    local e = EXCLUDE[k]; return e ~= nil and e[name] == true
end

-- the joiner's own simulation: switched off at the source (see 1. above). Player actions are NOT here (paying a
-- bill, hiring/firing/bailing a dealer, accepting orders: hostonly.lua forwards those to the host), nor the clock.
local BLOCK = {
    "Dealer Finish Deal", "CheckDealers", "DealerPickUpOrder", "OnDealerPickupOrder", "SpawnDealerForPickup", "ArrestDealer",
    "CheckSmuggleRoutes", "FailSmuggleRoute",
    "CheckRemoteDistributorRequests", "DistributorTakeRemoteOrder", "CheckDistributorRequests",
    "Check current distributor requests", "CheckDistributorWaiting",
    "AddPassiveProduct", "OverrideShelvesWithPassiveDrugs",
    "AddPassiveBills", "UpdateDailyBills", "AddOutStandingBills", "CheckDueBills", "SendBillWarningCharacter",
    "RaidPropertyInValue", "UnpaidBillRaid", "CheckRemoteRaid",
    "CheckHasteOrderCooldown", "CreateHasteOrderRequest",
}

----------------------------------------------------------------- helpers
local function now() return os.clock() end
local function helperOk() return type(DLTH_Snapshot) == "function" and type(DLTH_ImportMany) == "function" end
local function isHost() return MP and MP.role == "host" and MP.net ~= nil end
local function isJoiner() return MP and MP.role == "client" end
local function addr(o) local a; pcall(function() a = o:GetAddress() end); return a end

local function parse(s)
    local t, order = {}, {}
    if not s or s == "" then return t, order end
    for rec in (s .. REC):gmatch("(.-)" .. REC) do
        local name, v = rec:match("^(.-)" .. SEP .. "(.*)$")
        if name then t[name] = v; order[#order + 1] = name end
    end
    return t, order
end
local function pack(t, names)
    local out = {}
    for _, n in ipairs(names) do out[#out + 1] = n .. SEP .. t[n] end
    return table.concat(out, REC)
end
local function snapshot(o, mode)
    local a = addr(o); if not a then return nil end
    local s, err = DLTH_Snapshot(a, mode)
    if not s then log("snapshot failed: %s", tostring(err)); return nil end
    return s
end
-- only the named fields (DLTHelper's third argument: comma-separated names)
local function snapshotNames(o, mode, names)
    local a = addr(o); if not a then return nil end
    local s, err = DLTH_Snapshot(a, mode, table.concat(names, ","))
    if not s then log("snapshot failed: %s", tostring(err)); return nil end
    return s
end

----------------------------------------------------------------- 1. joiner simulation off
local blockedAll = false
local function blockAll(on)
    if type(DLTH_Block) ~= "function" then return end
    if not on then
        if next(AS.blocked) == nil and not blockedAll then return end
        local n = DLTH_UnblockAll and DLTH_UnblockAll() or 0
        AS.blocked, blockedAll = {}, false
        log("joiner simulation back on (%d functions restored)", tonumber(n) or 0)
        return
    end
    local done, missing, refused = 0, {}, {}
    for _, fn in ipairs(BLOCK) do
        if not AS.blocked[fn] then
            local r = DLTH_Block(GM_CLS .. ":" .. fn, true)
            if r == "blocked" or r == "already blocked" then AS.blocked[fn] = true; done = done + 1
            elseif r == "not found" then missing[#missing + 1] = fn
            else refused[#refused + 1] = fn .. " (" .. tostring(r) .. ")" end
        end
    end
    local total = 0; for _ in pairs(AS.blocked) do total = total + 1 end
    blockedAll = total == #BLOCK
    if done > 0 or #refused > 0 then
        log("joiner simulation off: %d/%d game functions switched off%s%s", total, #BLOCK,
            #missing > 0 and (" | not loaded yet: " .. table.concat(missing, ", ")) or "",
            #refused > 0 and (" | refused: " .. table.concat(refused, ", ")) or "")
    end
end
AS.blockAll = blockAll

----------------------------------------------------------------- 2. host: send what changed
local hostLast = {}      -- k -> { addr, hashes = {name=hash} }
local hostCheckAt = 0
local checkedAt = {}     -- k -> when its fields were last compared (hostTick)
local nextIdx, checkIdx = 1, 0
local function hostCheck(tg)
    local o = tg.get()
    if not o then return end
    local a = addr(o)
    local hs = snapshot(o, tg.own and "hash:own" or "hash")
    if not hs then return end
    local last = hostLast[tg.k]
    if not last or last.addr ~= a then last = { addr = a, hashes = {} }; hostLast[tg.k] = last end
    local h = parse(hs)
    local changed = {}
    for name, v in pairs(h) do
        if last.hashes[name] ~= v and not excluded(tg.k, name) then changed[#changed + 1] = name end
    end
    if #changed == 0 then return end
    table.sort(changed)
    -- only the changed fields are exported as text (a full second export of every field doubled the cost)
    local txt = parse(snapshotNames(o, tg.own and "text:own" or "text", changed))
    local names = {}
    for _, n in ipairs(changed) do if txt[n] then names[#names + 1] = n end end
    if #names > 0 then
        MP.broadcast({ t = "as", k = tg.k, p = pack(txt, names) }, true)
        AS.sent = AS.sent + 1
        if AS.sent <= 30 or AS.sent % 200 == 0 then
            log("host: %s sent %d field(s)%s", tg.k, #names, #names <= 6 and (": " .. table.concat(names, ", ")) or "")
        end
    end
    for _, n in ipairs(changed) do last.hashes[n] = h[n] end
end
local function hostTick()
    if not next(MP.peers or {}) then return end
    -- one object per tick (500 ms): the first one whose own interval has passed
    for _ = 1, #TARGETS do
        local tg = TARGETS[nextIdx]
        nextIdx = nextIdx % #TARGETS + 1
        if not hostLast[tg.k] or now() - (checkedAt[tg.k] or -100) >= (tg.every or 2) then
            checkedAt[tg.k] = now()
            local t0 = os.clock()
            hostCheck(tg)
            local ms = (os.clock() - t0) * 1000
            AS.slowest = math.max(AS.slowest or 0, ms)
            if ms > 4 then
                AS.slow = (AS.slow or 0) + 1
                if AS.slow <= 20 or AS.slow % 100 == 0 then log("host: checking %s took %.1f ms (#%d)", tg.k, ms, AS.slow) end
            end
            break
        end
    end
    -- 3. fingerprints for the checker: one object every 5 s, in turn (from what was already hashed: no export)
    if now() - hostCheckAt >= 5 then
        hostCheckAt = now()
        -- every other fingerprint is the GameManager's (most shared data lives there): it is compared every 10 s,
        -- the phone apps in turn in between
        checkIdx = checkIdx + 1
        local tg = TARGETS[1]
        if checkIdx % 2 == 0 then tg = TARGETS[2 + (checkIdx // 2) % (#TARGETS - 1)] end
        local last = hostLast[tg.k]
        if last then
            local names = {}
            for n in pairs(last.hashes) do if not excluded(tg.k, n) then names[#names + 1] = n end end
            table.sort(names)
            MP.broadcast({ t = "as_h", k = tg.k, p = pack(last.hashes, names) }, true)
        end
    end
end
local function hostResend(why)
    hostLast = {}
    log("host: full state goes out on the next tick (%s)", why)
end

----------------------------------------------------------------- 2. joiner: write it
local pending = {}       -- k -> { name = text } (kept while loading / object missing)
local failLogged = {}
local function joinerApply()
    if MP.loading or not MP.inWorld then return end
    for _, tg in ipairs(TARGETS) do
        local p = pending[tg.k]
        if p and next(p) then
            local o = tg.get()
            if o then
                local names = {}
                for n in pairs(p) do if not excluded(tg.k, n) then names[#names + 1] = n end end
                table.sort(names)
                local a = addr(o)
                local t0 = os.clock()
                local written, failed = DLTH_ImportMany(a, pack(p, names), tg.own == true)
                local ms = (os.clock() - t0) * 1000
                if ms > 4 then
                    AS.slow = (AS.slow or 0) + 1
                    if AS.slow <= 20 or AS.slow % 100 == 0 then
                        log("joiner: writing %s (%s) took %.1f ms", tg.k, #names <= 4 and table.concat(names, ",") or (#names .. " fields"), ms)
                    end
                end
                AS.writes = AS.writes + (tonumber(written) or 0)
                if failed and failed ~= "" then
                    for f in failed:gmatch("[^,]+") do
                        AS.fails = AS.fails + 1
                        local key = tg.k .. "." .. f
                        if not failLogged[key] then failLogged[key] = true; log("joiner: the game refused %s (logged once)", key) end
                    end
                end
                pending[tg.k] = nil
            end
        end
    end
end
local function onState(from, m)
    if not isJoiner() or from ~= MP.hostId or type(m.k) ~= "string" or type(m.p) ~= "string" then return end
    AS.recv = AS.recv + 1
    local t = parse(m.p)
    local p = pending[m.k] or {}
    for n, v in pairs(t) do p[n] = v end
    pending[m.k] = p
    joinerApply()
end

----------------------------------------------------------------- 3. joiner: compare fingerprints
local diffLogged = {}
local needAt = {}        -- joiner: [k] = when it last asked the host to resend fields that differ
local function onHashes(from, m)
    if not isJoiner() or from ~= MP.hostId or type(m.k) ~= "string" or MP.loading or not MP.inWorld then return end
    if pending[m.k] and next(pending[m.k]) then return end -- not written yet
    local tg
    for _, x in ipairs(TARGETS) do if x.k == m.k then tg = x end end
    local o = tg and tg.get()
    if not o then return end
    local mine = parse(snapshot(o, tg.own and "hash:own" or "hash"))
    local host = parse(m.p)
    local diff = {}
    for n, v in pairs(host) do
        local ign = CHECK_IGNORE[m.k] and CHECK_IGNORE[m.k][n]
        if not excluded(m.k, n) and not ign and mine[n] ~= v then diff[#diff + 1] = n end
    end
    table.sort(diff)
    AS.checks = AS.checks + 1
    AS.diffs[m.k] = diff
    if #diff > 0 then
        local sig = m.k .. ":" .. table.concat(diff, ",")
        if not diffLogged[sig] then
            diffLogged[sig] = true
            log("OUT OF SYNC %s: %s", m.k, table.concat(diff, ", "))
        end
        -- self-heal: the host only sends a field when ITS copy changes, so a change made here (my own sales go into
        -- DrugLog...) stayed different for good (Brady's log: Dealers, DrugLog, PassiveDrugs, test.11 2026-12-20).
        -- Ask the host for exactly these fields; at most once per object every 5 s.
        if now() - (needAt[m.k] or -100) >= 5 then
            needAt[m.k] = now()
            AS.heals = (AS.heals or 0) + 1
            MP.send(MP.hostId, { t = "as_need", k = m.k, n = diff }, true)
        end
    end
end
-- full text of one field on this machine (dlt_as show <key> <field>)
local function showField(k, name)
    for _, tg in ipairs(TARGETS) do
        if tg.k == k then
            local o = tg.get(); if not o then return "object not loaded" end
            local t = parse(snapshot(o, tg.own and "text:own" or "text"))
            return t[name] or "no such field"
        end
    end
    return "unknown key"
end

----------------------------------------------------------------- commands
local function registerCommands()
    pcall(RegisterConsoleCommandGlobalHandler, "dlt_as", function(_, p)
        local cmd = p and p[1] or "stat"
        if cmd == "stat" then
            local nb = 0; for _ in pairs(AS.blocked) do nb = nb + 1 end
            local nd = 0; for _, d in pairs(AS.diffs) do nd = nd + #d end
            log("stat: role=%s sent=%d recv=%d writes=%d refused=%d checks=%d out-of-sync fields=%d blocked=%d/%d",
                tostring(MP.role), AS.sent, AS.recv, AS.writes, AS.fails, AS.checks, nd, nb, #BLOCK)
        elseif cmd == "diff" then
            for k, d in pairs(AS.diffs) do log("diff %s: %s", k, #d > 0 and table.concat(d, ", ") or "in sync") end
        elseif cmd == "full" then
            if isHost() then hostResend("console") elseif isJoiner() then MP.send(MP.hostId, { t = "as_full" }, true) end
        elseif cmd == "show" and p[2] and p[3] then
            log("show %s.%s = %s", p[2], p[3], showField(p[2], p[3]))
        elseif cmd == "poke" and MP.dev and p[2] and p[3] then
            -- test pairs only: write a field on THIS machine's GameManager (e.g. "dlt_as poke DrugLog ()" empties it),
            -- to check that the checker finds the drift and the host heals it
            local g = gm()
            if g then
                local w, f = DLTH_ImportMany(addr(g), p[2] .. SEP .. p[3], true)
                log("poke %s = %s: written %s, refused '%s'", p[2], p[3], tostring(w), tostring(f))
            end
        elseif cmd == "fast" and isHost() then
            -- test only: run the host's clock fast (TimeSpeed 0.03 = about a game day a minute) so dealers, bills
            -- and orders actually change; "dlt_as fast off" puts the old speed back
            local g = gm()
            if g then
                if p[2] == "off" then if AS.oldSpeed then g.TimeSpeed = AS.oldSpeed end
                else AS.oldSpeed = AS.oldSpeed or g.TimeSpeed; g.TimeSpeed = tonumber(p[2]) or 0.03 end
                log("fast: TimeSpeed %s", tostring(g.TimeSpeed))
            end
        elseif cmd == "names" then
            for _, tg in ipairs(TARGETS) do
                local o = tg.get()
                if o then
                    local _, order = parse(snapshot(o, tg.own and "names:own" or "names"))
                    log("names %s (%d): %s", tg.k, #order, table.concat(order, ", "))
                end
            end
        end
        return true
    end)
end

----------------------------------------------------------------- module interface (main.lua)
function AS.init(mp, settings)
    MP, S = mp, settings
    if Core.readFile(Core.DATA .. "autosync_off.txt") then log("disabled by DLT_Data/autosync_off.txt"); return end
    if not helperOk() then log("DLTHelper v6 not loaded (no DLTH_Snapshot): automatic sync off"); return end
    AS.on = true
    MP.autosync = AS
    MP.on("as", onState)
    MP.on("as_h", onHashes)
    MP.on("as_full", function(from) if isHost() then hostResend("joiner asked after a load") end end)
    -- a joiner's checker found fields that differ from mine: send it exactly those, as they are now
    MP.on("as_need", function(from, m)
        if not isHost() or type(m.k) ~= "string" or type(m.n) ~= "table" then return end
        local tg
        for _, x in ipairs(TARGETS) do if x.k == m.k then tg = x end end
        local o = tg and tg.get()
        if not o then return end
        local names = {}
        for _, n in ipairs(m.n) do if type(n) == "string" and not excluded(m.k, n) then names[#names + 1] = n end end
        if #names == 0 then return end
        local txt = parse(snapshotNames(o, tg.own and "text:own" or "text", names))
        local have = {}
        for _, n in ipairs(names) do if txt[n] then have[#have + 1] = n end end
        if #have == 0 then return end
        MP.send(from, { t = "as", k = m.k, p = pack(txt, have) }, true)
        AS.healed = (AS.healed or 0) + 1
        if AS.healed <= 20 then log("host: resent %s %s to a joiner (its checker saw them differ)", m.k, table.concat(have, ", ")) end
    end)
    registerCommands()
    LoopInGameThreadWithDelay(500, function()
        if not MP.role or MP.loading then return end
        local ok, err = pcall(function()
            if isHost() then hostTick()
            elseif isJoiner() then
                if not blockedAll then blockAll(true) end
                joinerApply()
            end
        end)
        if not ok then log("tick error: %s", tostring(err)) end
    end)
    log("automatic sync ready (DLTHelper %s)", tostring(DLTH_Version and DLTH_Version() or "?"))
end
function AS.onSessionStart(role)
    hostLast, pending, AS.diffs, diffLogged = {}, {}, {}, {}
    if role == "client" then ExecuteInGameThread(function() blockAll(true) end)
    else ExecuteInGameThread(function() blockAll(false) end) end
end
function AS.onJoinerReady() hostResend("joiner ready") end
function AS.onLevelLoaded()
    if isJoiner() then
        pending = {}
        blockAll(true) -- the GameManager class may only be loaded now
        MP.send(MP.hostId, { t = "as_full" }, true)
    end
end
function AS.onSessionEnd()
    ExecuteInGameThread(function() blockAll(false) end)
    hostLast, pending = {}, {}
end

return AS
