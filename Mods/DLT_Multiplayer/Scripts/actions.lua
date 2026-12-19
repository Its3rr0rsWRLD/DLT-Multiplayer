-- actions.lua — the ONE pipeline every multiplayer gameplay interaction goes through.
--
--   local A = MP.action
--   A.define("rack_take", {
--     authority = function(args) return World.levelOwner(args.lv) end, -- peer that decides (default: host)
--     entity    = function(args) return "rack:" .. args.lv .. ":" .. args.rack end,  -- optional: versioned entity key
--     validate  = function(args, from) return ok, reason end,  -- ON THE AUTHORITY: still there? stock? slot free? money?
--     apply     = function(args, from) return result end,      -- ON THE AUTHORITY, with the game's own functions
--     delta     = function(args, result, from) return d end,   -- ON THE AUTHORITY: what everyone else must apply
--                                                              --   (prefer the entity's FULL new state: idempotent)
--     onDelta   = function(d, ctx) end,                        -- everyone else (ctx: kind, entity, v, by, authority, own)
--     predict   = function(args) return token end,             -- optional: optimistic local change on the requester
--     rollback  = function(args, reason, token, ctx) end,      -- undo predict EXACTLY (ctx.levelGone: objects are gone,
--                                                              --   only undo what is not in the level, e.g. money)
--     commit    = function(args, result, token) end,           -- optional: requester, on accept
--     timeout   = 3000,                                         -- ms before a pending request is rolled back
--     quiet     = false,                                        -- true: no on-screen notice on deny/timeout
--   })
--   local id = A.run("rack_take", { lv = ..., rack = ..., slot = 3 }, function(ok, reason, result) end)
--
-- Flow
--   * On the authority: run() goes into the same queue as remote requests and is processed in order:
--     validate -> apply -> delta to everyone else (with an entity version) -> done(true, nil, result).
--   * Elsewhere: predict(args) at once, then a reliable request { t="act_rq", id, k, a } to the authority
--     (relayed by the host if the authority is another joiner). The authority processes ALL requests from
--     ALL peers strictly in arrival order in ONE queue: validate -> apply -> reply accept/deny(reason) ->
--     delta. The requester commits on accept, rolls back on deny (+ small notice), rolls back on timeout.
--   * The requester gets the delta in the accept reply (not twice): with predict it is applied after
--     commit (so deltas should be idempotent full state); without predict it is simply applied.
-- Entity versions
--   * The authority stamps every applied action on an entity with version = previous + 1 (per authority).
--     Receivers drop deltas older than what they hold (A.newer); a delta from a different authority
--     (authority moved) is always taken.
--   * While I have a pending prediction on an entity, incoming deltas for it are HELD and applied after
--     my request resolves (after commit or rollback), so a stream never overwrites my own prediction.
--     Other modules' own state streams should check A.isPending(entityKey) and skip while it is true.
-- Edge cases (each one explicit)
--   * Same entity, same moment: first in the authority's queue wins; the second fails validate -> deny ->
--     its requester rolls back.
--   * Authority leaves mid-request: A.peerGone(peer) rolls back every request pending on it
--     ("<name> left"); the next run() asks authority() again (world.lua hands the level to the host).
--   * Requester leaves: its queued requests are dropped unprocessed; its dedupe entries are forgotten.
--   * Level unload while pending: pending entries get ctx.levelGone = true; their rollback must only
--     undo what lives outside the level. Queued requests on the authority are denied ("level changed").
--   * Duplicates/retransmits: the reliable channel delivers exactly once; on top, the authority keeps the
--     last 512 request ids per peer and answers a repeat with the cached reply without applying again.
--   * Out-of-order deltas: dropped by version.
--   * Late accept (after a timeout rolled back): predict runs again, then commit + delta, so money and
--     items change exactly once. A late deny after a timeout does nothing (already rolled back).
--   * Session ends: every pending request rolls back ("session ended"), the queue is cleared.
-- Debug: dlt_mp_actions (queues, pending predictions, denies, rollbacks).
--
-- Helpers for module streams: A.stamp(key) -> next version (authority), A.newer(key, v, auth) -> bool
-- (and remembers it), A.version(key), A.isPending(key), A.onDelta(kind, fn) to add a receiver later.
local Core = require("DLT.core")
local UI = require("DLT.ui")
local log = Core.logger("DLT_MP.act")

local A = {}
local MP
local defs = {}
local queue = {}          -- authority: { from, id, k, a, at }
local pending = {}        -- requester: [id] = { kind, args, token, auth, at, deadline, key, held = {}, levelGone, done }
local pendingByKey = {}   -- [entityKey] = count of my pending requests on it
local timedOut = {}       -- [id] = { kind, args } (rolled back on timeout; a late accept re-applies)
local seenReq = {}        -- authority: [from] = { order = {ids}, [id] = reply }
local versions = {}       -- authority: [key] = last stamped version
local seen = {}           -- receivers: [key] = { v, auth }
local recent = {}         -- last 20 outcomes for dlt_mp_actions
local stats = { run = 0, requests = 0, processed = 0, accepted = 0, denied = 0, rollbacks = 0, timeouts = 0,
                lateAccepts = 0, staleDeltas = 0, heldDeltas = 0, dupRequests = 0, deltasOut = 0, deltasIn = 0 }
A.stats = stats

local idBase = string.format("%x", math.random(0, 0xfffff))
local idN = 0
local function newId() idN = idN + 1; return idBase .. "." .. idN end
local function now() return os.clock() end

local function note(fmt, ...)
    local ok, s = pcall(string.format, fmt, ...)
    s = ok and s or tostring(fmt)
    table.insert(recent, 1, string.format("%.1f %s", now(), s))
    while #recent > 20 do table.remove(recent) end
    log("%s", s)
end

local function peerName(peer)
    if peer == MP.me then return "you" end
    local p = MP.peers and MP.peers[peer]
    return (p and p.name) or tostring(peer)
end

----------------------------------------------------------------- small on-screen notice
-- A short line at the top of the screen for ~3 s (deny / timeout). Also goes to the session log.
local toast
function A.notice(text)
    if MP.event then pcall(MP.event, "%s", text) end
    pcall(function()
        if toast and toast.gen == UI.gen then pcall(function() toast.root.widget:RemoveFromParent() end) end
        toast = nil
        local root = UI.createRoot()
        if not root then return end
        local t = UI.text(root.tree, text, 22, UI.COLOR and UI.COLOR.white or nil)
        pcall(function() t:SetJustification(1); t:SetShadowOffset({ X = 1, Y = 1 }) end)
        UI.place(root.root, t, 0.5, 0.08, 0, 0, nil, nil, 0.5, 0)
        root.widget:AddToViewport(260)
        local me = { root = root, gen = UI.gen }
        toast = me
        ExecuteWithDelay(3000, function()
            ExecuteInGameThread(function()
                if toast == me and me.gen == UI.gen then pcall(function() root.widget:RemoveFromParent() end); toast = nil end
            end)
        end)
    end)
end

----------------------------------------------------------------- definitions / versions
local deltaListeners = {}  -- [kind] = { fn, ... } extra receivers (A.onDelta)
local heldByKey = {}       -- [key] = { delta messages held while I have a prediction on key }

function A.define(kind, spec)
    assert(type(kind) == "string" and type(spec) == "table", "MP.action.define(kind, spec)")
    defs[kind] = spec
    return spec
end
function A.onDelta(kind, fn)
    deltaListeners[kind] = deltaListeners[kind] or {}
    table.insert(deltaListeners[kind], fn)
end

-- Authority: next version for an entity (for module-owned state streams too).
function A.stamp(key)
    local v = (versions[key] or 0) + 1
    versions[key] = v
    seen[key] = { v = v, auth = MP and MP.me }
    return v
end
-- Receiver: true (and remembered) if version v from authority auth is newer than what I hold.
function A.newer(key, v, auth)
    if key == nil or v == nil then return true end
    local s = seen[key]
    if s and s.auth == auth and v <= s.v then return false end
    seen[key] = { v = v, auth = auth }
    return true
end
function A.version(key) local s = seen[key]; return s and s.v, s and s.auth end
function A.isPending(key) return key ~= nil and (pendingByKey[key] or 0) > 0 end

local function authorityOf(d, args)
    if d.authority then
        local ok, r = pcall(d.authority, args)
        if ok and r then return r end
        if not ok then log("authority() error: %s", tostring(r)) end
    end
    return MP.hostId or MP.me
end
local function entityOf(d, args)
    if not d.entity then return nil end
    local ok, r = pcall(d.entity, args)
    if ok then return r end
    log("entity() error: %s", tostring(r))
    return nil
end

local function callDelta(kind, dl, ctx)
    local d = defs[kind]
    if d and d.onDelta then
        local ok, err = pcall(d.onDelta, dl, ctx)
        if not ok then log("%s onDelta error: %s", kind, tostring(err)) end
    end
    for _, fn in ipairs(deltaListeners[kind] or {}) do
        local ok, err = pcall(fn, dl, ctx)
        if not ok then log("%s delta listener error: %s", kind, tostring(err)) end
    end
end

local function applyDelta(m)
    if m.e and not A.newer(m.e, m.v, m.au) then
        stats.staleDeltas = stats.staleDeltas + 1
        return
    end
    callDelta(m.k, m.d, { kind = m.k, entity = m.e, v = m.v, by = m.by, authority = m.au, id = m.id })
end

local function releaseHeld(key)
    if not key or (pendingByKey[key] or 0) > 0 then return end
    local list = heldByKey[key]
    heldByKey[key] = nil
    for _, m in ipairs(list or {}) do applyDelta(m) end
end

----------------------------------------------------------------- authority: one queue, arrival order
local function remember(from, id, reply)
    local c = seenReq[from]
    if not c then c = { order = {} }; seenReq[from] = c end
    if c[id] == nil then
        c.order[#c.order + 1] = id
        if #c.order > 512 then c[table.remove(c.order, 1)] = nil end
    end
    c[id] = reply
end

local function process(item)
    stats.processed = stats.processed + 1
    local d = defs[item.k]
    local reply = { t = "act_rp", id = item.id, ok = false }
    local why
    if not d then
        why = "unknown action " .. tostring(item.k)
    elseif MP.role and authorityOf(d, item.a) ~= MP.me then
        why = "the level changed hands, try again"
    else
        local ok, v, reason = pcall(d.validate or function() return true end, item.a, item.from)
        if not ok then why = "validate error: " .. tostring(v)
        elseif not v then why = reason or "not allowed"
        else
            local ok2, result = pcall(d.apply or function() end, item.a, item.from)
            if not ok2 then
                why = "apply error: " .. tostring(result)
            else
                reply.ok, reply.r = true, result
                local key = entityOf(d, item.a)
                if key then reply.e, reply.v = key, A.stamp(key) end
                if d.delta then
                    local ok3, dl = pcall(d.delta, item.a, result, item.from)
                    if ok3 then reply.d = dl else log("%s delta error: %s", item.k, tostring(dl)) end
                end
                if reply.d ~= nil and MP.role and MP.toAll then
                    MP.toAll({ t = "act_dl", k = item.k, e = key, v = reply.v, d = reply.d, by = item.from, id = item.id, au = MP.me },
                        item.from ~= MP.me and item.from or nil)
                    stats.deltasOut = stats.deltasOut + 1
                end
            end
        end
    end
    if reply.ok then
        stats.accepted = stats.accepted + 1
    else
        reply.why = why
        stats.denied = stats.denied + 1
        note("denied %s for %s: %s", tostring(item.k), peerName(item.from), tostring(why))
    end
    return reply
end

local draining = false
local function drain()
    if draining then return end -- apply() may run another action: it is queued behind this one
    draining = true
    -- Never leave `draining` stuck: an error escaping one item (e.g. while sending its delta) used to lock the
    -- queue for the rest of the session, so the host stopped answering every request ("No answer from ...",
    -- user session 2026-12-18 20:07). Each item is protected and always gets a reply.
    while #queue > 0 do
        local item = table.remove(queue, 1)
        local okP, reply = pcall(process, item)
        if not okP then
            log("action %s from %s crashed in processing: %s", tostring(item.k), tostring(item.from), tostring(reply))
            reply = { t = "act_rp", id = item.id, ok = false, why = "host error, try again" }
        end
        local okR, errR = pcall(function()
        if item.from == MP.me then
            if item.cb then
                local ok, err = pcall(item.cb, reply.ok, reply.why, reply.r)
                if not ok then log("%s done() error: %s", tostring(item.k), tostring(err)) end
            end
            if not reply.ok and item.notice and not (defs[item.k] and defs[item.k].quiet) then
                A.notice(tostring(reply.why))
            end
        else
            remember(item.from, item.id, reply)
            if MP.route then MP.route(item.from, reply) end
        end
        end)
        if not okR then log("action %s reply error: %s", tostring(item.k), tostring(errR)) end
    end
    draining = false
end
A.drain = drain

----------------------------------------------------------------- requester
local function resolve(p, ok, why, m)
    if pending[p.id] ~= p then return end
    pending[p.id] = nil
    if p.key then
        pendingByKey[p.key] = (pendingByKey[p.key] or 1) - 1
        if pendingByKey[p.key] <= 0 then pendingByKey[p.key] = nil end
    end
    local d = defs[p.kind] or {}
    if ok then
        if d.commit then
            local okC, err = pcall(d.commit, p.args, m and m.r, p.token)
            if not okC then log("%s commit error: %s", p.kind, tostring(err)) end
        end
        if p.key and m and m.v then A.newer(p.key, m.v, p.auth) end
        if m and m.d ~= nil and not p.levelGone then
            callDelta(p.kind, m.d, { kind = p.kind, entity = p.key, v = m and m.v, by = MP.me, authority = p.auth, own = true, id = p.id })
        end
    else
        if d.predict then stats.rollbacks = stats.rollbacks + 1 end
        if d.rollback then
            local okR, err = pcall(d.rollback, p.args, why, p.token, { levelGone = p.levelGone, reason = why })
            if not okR then log("%s rollback error: %s", p.kind, tostring(err)) end
        end
        note("%s rolled back: %s", p.kind, tostring(why))
        if not d.quiet and not p.silent then A.notice(tostring(why)) end
    end
    releaseHeld(p.key)
    if p.done then
        local okD, err = pcall(p.done, ok, why, m and m.r)
        if not okD then log("%s done() error: %s", p.kind, tostring(err)) end
    end
end

-- Runs an action. done(ok, reason, result) is called once: at once on the authority, else on the reply.
-- Returns the request id (nil when it ran locally).
function A.run(kind, args, done)
    local d = defs[kind]
    if not d then log("run: unknown action %s", tostring(kind)); if done then pcall(done, false, "unknown action") end; return nil end
    args = args or {}
    stats.run = stats.run + 1
    if not (MP.role and MP.net) then
        -- single player / no session: the game's own behaviour, through the same validate/apply
        local ok, v, why = pcall(d.validate or function() return true end, args, MP.me)
        local okA, result = false, nil
        if ok and v then okA, result = pcall(d.apply or function() end, args, MP.me) end
        if done then pcall(done, ok and v and okA, (not ok and tostring(v)) or why or (not okA and tostring(result)) or nil, result) end
        return nil
    end
    local auth = authorityOf(d, args)
    local id = newId()
    if auth == MP.me then
        queue[#queue + 1] = { from = MP.me, id = id, k = kind, a = args, cb = done, at = now(), notice = true }
        drain()
        return nil
    end
    local key = entityOf(d, args)
    local token
    if d.predict then
        local ok, t = pcall(d.predict, args)
        if not ok then
            log("%s predict error: %s", kind, tostring(t))
            if done then pcall(done, false, "predict error") end
            return nil
        end
        token = t
    end
    local p = { id = id, kind = kind, args = args, token = token, auth = auth, at = now(),
                deadline = now() + (d.timeout or 3000) / 1000, key = key, done = done }
    pending[id] = p
    if key then pendingByKey[key] = (pendingByKey[key] or 0) + 1 end
    stats.requests = stats.requests + 1
    MP.route(auth, { t = "act_rq", id = id, k = kind, a = args })
    return id
end

----------------------------------------------------------------- messages
local function onRequest(from, m)
    if type(m.id) ~= "string" or type(m.k) ~= "string" then return end
    local c = seenReq[from]
    if c and c[m.id] ~= nil then
        stats.dupRequests = stats.dupRequests + 1
        if c[m.id] ~= true then MP.route(from, c[m.id]) end
        return
    end
    remember(from, m.id, true) -- queued: a repeat is ignored until it has an answer
    queue[#queue + 1] = { from = from, id = m.id, k = m.k, a = m.a or {}, at = now() }
    drain()
end

local function onReply(_, m)
    local p = pending[m.id]
    if p then resolve(p, m.ok == true, m.why, m); return end
    local t = timedOut[m.id]
    if not t then return end
    timedOut[m.id] = nil
    if m.ok ~= true then return end -- late deny: already rolled back
    -- late accept: the authority DID apply it; re-do my side so it happens exactly once
    stats.lateAccepts = stats.lateAccepts + 1
    local d = defs[t.kind] or {}
    local token
    if d.predict and not t.levelGone then
        local ok, tk = pcall(d.predict, t.args)
        if ok then token = tk else log("%s late predict error: %s", t.kind, tostring(tk)) end
    end
    if d.commit then pcall(d.commit, t.args, m.r, token) end
    if t.key and m.v then A.newer(t.key, m.v, t.auth) end
    if m.d ~= nil and not t.levelGone then
        callDelta(t.kind, m.d, { kind = t.kind, entity = t.key, v = m.v, by = MP.me, authority = t.auth, own = true, late = true })
    end
    note("%s: late accept re-applied", t.kind)
end

local function onDeltaMsg(_, m)
    if type(m.k) ~= "string" then return end
    stats.deltasIn = stats.deltasIn + 1
    if m.e and A.isPending(m.e) then
        heldByKey[m.e] = heldByKey[m.e] or {}
        table.insert(heldByKey[m.e], m)
        stats.heldDeltas = stats.heldDeltas + 1
        return
    end
    applyDelta(m)
end

----------------------------------------------------------------- lifecycle (main.lua calls these)
-- snapshot of pending requests (callbacks may start new ones while we walk it)
function A.pendingList()
    local l = {}
    for _, p in pairs(pending) do l[#l + 1] = p end
    return l
end
-- every frame from the pump: timeouts
function A.tick()
    local t = now()
    for _, p in ipairs(A.pendingList()) do
        if t >= p.deadline then
            stats.timeouts = stats.timeouts + 1
            timedOut[p.id] = { kind = p.kind, args = p.args, key = p.key, auth = p.auth, at = t, levelGone = p.levelGone }
            resolve(p, false, "No answer from " .. peerName(p.auth) .. ", undone", nil)
        end
    end
    for id, x in pairs(timedOut) do if t - x.at > 120 then timedOut[id] = nil end end
end

-- a peer left / timed out
function A.peerGone(peer)
    for _, p in ipairs(A.pendingList()) do
        if p.auth == peer then resolve(p, false, peerName(peer) .. " left, undone", nil) end
    end
    local keep = {}
    for _, item in ipairs(queue) do if item.from ~= peer then keep[#keep + 1] = item end end
    queue = keep
    seenReq[peer] = nil
end

-- right before a map load: the level's objects are about to be freed
function A.worldChange()
    for _, p in pairs(pending) do p.levelGone = true end
    for _, x in pairs(timedOut) do x.levelGone = true end
    heldByKey = {}
end

function A.sessionEnd()
    for _, p in ipairs(A.pendingList()) do p.silent = true; resolve(p, false, "session ended", nil) end
    pending, pendingByKey, heldByKey, timedOut, queue, seenReq = {}, {}, {}, {}, {}, {}
    versions, seen = {}, {}
end

function A.dump()
    local s = stats
    log("actions: run %d, requests %d, processed %d (accepted %d, denied %d), rollbacks %d, timeouts %d, late accepts %d",
        s.run, s.requests, s.processed, s.accepted, s.denied, s.rollbacks, s.timeouts, s.lateAccepts)
    log("actions: deltas out %d in %d, stale dropped %d, held %d, duplicate requests %d",
        s.deltasOut, s.deltasIn, s.staleDeltas, s.heldDeltas, s.dupRequests)
    local n = 0
    for _ in pairs(defs) do n = n + 1 end
    local kinds = {}
    for k in pairs(defs) do kinds[#kinds + 1] = k end
    table.sort(kinds)
    log("actions: %d kinds defined: %s", n, table.concat(kinds, ", "))
    log("actions: authority queue %d", #queue)
    for _, item in ipairs(queue) do log("  queued %s %s from %s (%.1fs)", item.k, item.id, peerName(item.from), now() - item.at) end
    for _, p in pairs(pending) do
        log("  pending %s %s -> %s key=%s age %.2fs%s", p.kind, p.id, peerName(p.auth), tostring(p.key), now() - p.at,
            p.levelGone and " (level gone)" or "")
    end
    for key, list in pairs(heldByKey) do log("  held %d deltas for %s", #list, key) end
    for _, line in ipairs(recent) do log("  recent: %s", line) end
end

function A.init(mp)
    MP = mp
    MP.action = A
    MP.on("act_rq", onRequest)
    MP.on("act_rp", onReply)
    MP.on("act_dl", onDeltaMsg)
    RegisterConsoleCommandGlobalHandler("dlt_mp_actions", function()
        ExecuteInGameThread(function() pcall(A.dump) end)
        return true
    end)
end

return A
