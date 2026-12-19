-- DLT.Core — shared helpers for Drug Lord Tycoon UE4SS mods.
-- Each UE4SS Lua mod has its own Lua state, so anything shared between mods
-- goes through files in ue4ss/Mods/DLT_Data plus the "dlt_notify" console command.
local json = require("DLT.json")

local Core = { json = json }
local DATA = "ue4ss/Mods/DLT_Data/"
Core.DATA = DATA

----------------------------------------------------------------- logging
function Core.logger(tag)
    return function(fmt, ...)
        local ok, msg = pcall(string.format, fmt, ...)
        print(string.format("[%s] %s\n", tag, ok and msg or tostring(fmt)))
    end
end
local log = Core.logger("DLT.Core")

----------------------------------------------------------------- threads
-- UE4SS 4.0 runs ExecuteWithDelay callbacks on its async thread (a Lua thread of this same state), with no
-- lock against the game thread's hooks, loops and ExecuteInGameThread callbacks. Two threads in one Lua state
-- corrupt its heap (crashes in luaH_getshortstr / luaH_getstr / luaV_execute / luaC_checkfinalizer). Every
-- ExecuteWithDelay in our mods only waits and then goes to the game thread anyway, so run the wait there.
--
-- One scheduler per Lua state (final stability pass, 2026-12-18). Every soak crash with -dx11 was a GameThread
-- crash inside UE4SS's process_simple_actions -> call_function (an ExecuteInGameThread callback), right after a
-- console command handler had queued it (dlt_wt_* / dlt_mp_* handlers all do ExecuteInGameThread(fn)): UE4SS 4.0
-- runs the queued function later through the Lua context that queued it, and a handler's / hook's context is not
-- one that outlives the call. So no Lua code queues UE4SS actions any more: ExecuteInGameThread, ExecuteWithDelay,
-- ExecuteInGameThreadWithDelay and LoopInGameThreadWithDelay all go into this plain Lua table, and ONE UE4SS loop,
-- registered here from the mod's main chunk (its own long-lived context), runs what is due every tick on the game
-- thread. CancelDelayedAction accepts the handles these return. Errors are logged, never thrown into UE4SS.
if type(LoopInGameThreadWithDelay) == "function" and not Core.sched then
    local realLoop, realCancel = LoopInGameThreadWithDelay, CancelDelayedAction
    local tasks, nextId = {}, 0
    local clock = os.clock
    local errs = 0
    local function add(ms, every, fn)
        if type(fn) ~= "function" then return nil end
        nextId = nextId + 1
        local t = { id = nextId, at = clock() + math.max(0, tonumber(ms) or 0) / 1000, every = every, fn = fn, __dlt = true }
        tasks[#tasks + 1] = t
        return t
    end
    -- test-only trace (DLT_Data/trace.txt exists): every task about to run is appended + flushed to
    -- DLT_Data/trace_<mod>.txt, so the last line before a crash names the running loop
    local trace
    do
        local f = io.open(DATA .. "trace.txt", "rb")
        if f then
            f:close()
            local src = (debug and debug.getinfo and debug.getinfo(1, "S").source) or ""
            local mod = src:match("Mods[/\\]([%w_]+)[/\\]") or tostring(math.random(100000))
            trace = io.open(DATA .. "trace_" .. mod .. ".txt", "wb")
        end
    end
    local function short(fn)
        local ok, i = pcall(debug.getinfo, fn, "S")
        if not ok or not i then return "?" end
        return (i.short_src:match("[^/\\]+$") or "?") .. ":" .. tostring(i.linedefined)
    end
    local function tagOf(fn)
        local s = short(fn)
        for k = 1, 6 do
            local okU, nm, v = pcall(debug.getupvalue, fn, k)
            if not okU or not nm then break end
            if type(v) == "string" and #v < 40 then s = s .. " '" .. v .. "'"
            elseif type(v) == "function" then s = s .. " >" .. short(v) end
        end
        return s
    end
    local function tick()
        local n = #tasks
        if n == 0 then return end
        local t0 = clock()
        local keep, due = {}, {}
        for i = 1, n do
            local t = tasks[i]
            if not t.dead then
                if t.at <= t0 then due[#due + 1] = t end
                if t.every or t.at > t0 then keep[#keep + 1] = t end
            end
        end
        for i = n + 1, #tasks do keep[#keep + 1] = tasks[i] end -- added while we sorted (none: single thread)
        tasks = keep
        for _, t in ipairs(due) do
            if not t.dead then
                if t.every then t.at = t0 + t.every / 1000 end
                if trace then
                    t.tag = t.tag or tagOf(t.fn)
                    trace:write(string.format("%.3f %d %s\n", t0, t.id, t.tag)); trace:flush()
                end
                local ok, err = pcall(t.fn)
                if not ok then
                    errs = errs + 1
                    if errs <= 5 or errs % 200 == 0 then log("scheduled callback error #%d: %s", errs, tostring(err)) end
                end
            end
        end
    end
    Core.sched = { count = function() return #tasks end }
    Core.schedHandle = realLoop(1, function()
        local ok, err = pcall(tick)
        if not ok then log("scheduler error: %s", tostring(err)) end
    end)
    ExecuteInGameThread = function(fn) add(0, nil, fn) end
    ExecuteWithDelay = function(ms, fn) return add(ms, nil, fn) end
    ExecuteInGameThreadWithDelay = function(ms, fn) return add(ms, nil, fn) end
    LoopInGameThreadWithDelay = function(ms, fn) return add(ms, math.max(1, tonumber(ms) or 1), fn) end
    CancelDelayedAction = function(h)
        if type(h) == "table" and h.__dlt then h.dead = true; return true end
        if realCancel then return realCancel(h) end
    end
end

-- LoadMap hooks: ONE real pre-hook and ONE real post-hook per Lua state, registered here (main chunk). Every host
-- crash on the first level load had its Lua heap corrupted during LoadMap (trace 2026-12-18 19:44: victim
-- puppets' P.list on the first tick after it, single player, P.tick never ran). The only mod code inside LoadMap is
-- these hooks, and UE4SS 4.0 builds Lua values for their params (FURL, FString& Error, world context) on each call.
-- So the real hooks take no params and are registered once; RegisterLoadMapPreHook/PostHook only add a Lua
-- callback to a list (called with no arguments: no DLT callback uses them).
if type(RegisterLoadMapPreHook) == "function" and not rawget(_G, "__DLT_rawLoadMapPre") then
    local rawPre, rawPost = RegisterLoadMapPreHook, rawget(_G, "RegisterLoadMapPostHook")
    _G.__DLT_rawLoadMapPre = rawPre
    local pres, posts = {}, {}
    local function dispatch(list, what)
        for i = 1, #list do
            local ok, err = pcall(list[i])
            if not ok then log("LoadMap %s callback error: %s", what, tostring(err)) end
        end
    end
    local okPre, errPre = pcall(rawPre, function() dispatch(pres, "pre") end)
    if not okPre then log("RegisterLoadMapPreHook unavailable: %s", tostring(errPre)) end
    local okPost = false
    if type(rawPost) == "function" then okPost = pcall(rawPost, function() dispatch(posts, "post") end) end
    RegisterLoadMapPreHook = function(fn)
        if not okPre then error("RegisterLoadMapPreHook unavailable") end
        if type(fn) == "function" then pres[#pres + 1] = fn end
    end
    RegisterLoadMapPostHook = function(fn)
        if not okPost then error("RegisterLoadMapPostHook unavailable") end
        if type(fn) == "function" then posts[#posts + 1] = fn end
    end
end

-- TArray:ForEach replacement. UE4SS 4.0's ForEach pushes the callback and every element on the caller's Lua stack
-- from a data pointer taken before the loop (its own source has a TODO: "large arrays crash ... stack corruption
-- or the lua_object being garbage collected"). Every remaining Lua crash (luaV_execute OP_GETUPVAL reading a
-- freed upvalue, luaH_getshortstr on a freed table) came from commands that walk struct arrays with ForEach
-- (r2stat, hastestat, hasteprep). Same callback shape: fn(i, elem) with elem:get(), 1-based i, return true = stop.
function Core.forEach(arr, fn)
    local n = arr:GetArrayNum()
    for i = 1, n do
        if i > arr:GetArrayNum() then break end
        local v = arr[i]
        if fn(i, { get = function() return v end }) == true then break end
    end
end

----------------------------------------------------------------- files
function Core.readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("a"); f:close()
    return s
end

function Core.writeFile(path, data)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then log("write failed %s: %s", path, tostring(err)); return false end
    f:write(data); f:close()
    os.remove(path)
    return os.rename(tmp, path) ~= nil
end

function Core.readJson(path)
    local s = Core.readFile(path)
    if not s or s == "" then return nil end
    local ok, v = pcall(json.decode, s)
    if not ok then log("bad json in %s: %s", path, tostring(v)); return nil end
    return v
end

function Core.writeJson(path, value)
    return Core.writeFile(path, json.encode(value))
end

----------------------------------------------------------------- base64
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64DEC = {}
for i = 1, 64 do B64DEC[B64:byte(i)] = i - 1 end

function Core.b64encode(s)
    local out, n = {}, #s
    for i = 1, n, 3 do
        local a, b, c = s:byte(i, i + 2)
        local v = (a << 16) | ((b or 0) << 8) | (c or 0)
        local i1, i2, i3, i4 = (v >> 18) & 63, (v >> 12) & 63, (v >> 6) & 63, v & 63
        out[#out + 1] = B64:sub(i1 + 1, i1 + 1) .. B64:sub(i2 + 1, i2 + 1)
            .. (b and B64:sub(i3 + 1, i3 + 1) or "=") .. (c and B64:sub(i4 + 1, i4 + 1) or "=")
    end
    return table.concat(out)
end

function Core.b64decode(s)
    s = s:gsub("[^%w%+/=]", "")
    local out = {}
    for i = 1, #s, 4 do
        local c1, c2, c3, c4 = s:byte(i, i + 3)
        local v = (B64DEC[c1] << 18) | (B64DEC[c2] << 12) | ((B64DEC[c3] or 0) << 6) | (B64DEC[c4] or 0)
        out[#out + 1] = string.char((v >> 16) & 255)
        if c3 ~= 61 then out[#out + 1] = string.char((v >> 8) & 255) end
        if c4 ~= 61 then out[#out + 1] = string.char(v & 255) end
    end
    return table.concat(out)
end

----------------------------------------------------------------- game access
-- pcall'd: a cached handle can turn into a bare userdata (no methods) across a world change
local function isValidOf(o) return o:IsValid() end -- no closure per call (valid() runs in every loop)
local function valid(o)
    if o == nil then return false end
    local ok, r = pcall(isValidOf, o)
    return ok and r == true
end
Core.valid = valid

-- Core.onNew(classPath, fn): fn(obj, name) for every new live, non-default object of classPath (or a subclass).
-- Every mod uses this instead of NotifyOnNewObject, which no DLT mod calls any more. Why (UE4SS.dll checked with its
-- PDB): UE4SS 4.0's object-created listener queues the object and runs the Lua callbacks from
-- process_pending_notify_on_new_object_callbacks inside process_event_hook, i.e. on WHATEVER thread calls
-- ProcessEvent next (the async loading thread during level loads and joins), under a lock that the game thread's
-- console handlers and RegisterLoadMapPreHook callbacks don't take: two threads in one Lua state (heap corruption,
-- luaH_getshortstr / traversetable crashes, all around joins). By the time it runs, the object can also be dead.
-- Here instead: game-thread polling. Each watched class is listed with FindAllOf every POLL_MS (and on demand with
-- Core.pollNew), diffed by address against the previous list; only addresses that were not there before are new.
-- Objects that already exist when a class is first watched are not new. fn returning true unregisters it.
local POLL_MS = 250
local watches, watchOrder = {}, {}
local function shortClass(path) return path:match("%.([%w_]+)$") or path:match("([%w_]+)$") or path end
local function addrOf(o) return o:GetAddress() end
local function nameOf(o) return o:GetFName():ToString() end
local function scanWatch(w, fire)
    local list = FindAllOf(w.short) or {}
    local seen = {}
    for _, o in ipairs(list) do
        local ok, ad = pcall(addrOf, o)
        if ok and ad then
            seen[ad] = true
            if fire and not w.seen[ad] and valid(o) then
                local okN, name = pcall(nameOf, o)
                if okN and name and not name:find("^Default__") then
                    local keep = {}
                    for _, fn in ipairs(w.fns) do
                        local okF, r = pcall(fn, o, name)
                        if not okF then
                            w.errs = w.errs + 1
                            if w.errs <= 3 or w.errs % 200 == 0 then log("onNew(%s) error #%d: %s", w.short, w.errs, tostring(r)) end
                        end
                        if not (okF and r == true) then keep[#keep + 1] = fn end
                    end
                    w.fns = keep
                end
            end
        end
    end
    w.seen = seen
end
-- Run the diff now (game thread only): callers that need a spawn seen in the same frame (a BagUpDrug they just
-- ran, a mirrored spawn while world.lua is applying) call this right after. No class = every watched class.
function Core.pollNew(classPath)
    if classPath then
        local w = watches[classPath]
        if w and #w.fns > 0 then pcall(scanWatch, w, true) end
        return
    end
    for _, w in ipairs(watchOrder) do if #w.fns > 0 then pcall(scanWatch, w, true) end end
end
-- A world change (UI.worldChanging, right before LoadMap): everything in the next world is new, as it was for
-- NotifyOnNewObject (which fired for every object the load constructed). Also covers a new object that reuses a
-- freed one's address across the load (the next GameManager_C, typically).
function Core.resetNew() for _, w in ipairs(watchOrder) do w.seen = {} end end
local pollLoop = false
function Core.onNew(classPath, fn)
    if type(fn) ~= "function" then return false end
    local w = watches[classPath]
    if not w then
        w = { short = shortClass(classPath), fns = {}, seen = {}, errs = 0 }
        watches[classPath] = w
        watchOrder[#watchOrder + 1] = w
        pcall(scanWatch, w, false) -- what exists now is not new
    end
    w.fns[#w.fns + 1] = fn
    if not pollLoop then
        pollLoop = true
        LoopInGameThreadWithDelay(POLL_MS, function() Core.pollNew() end)
    end
    return true
end

----------------------------------------------------------------- cached object lookups
-- Crash 2026-12-18 17:30 (user's own session): GameThread -> Lua pcall -> StaticFindObject -> UE4SS
-- UObjectGlobals::FindObject -> ObjectSearcherSlowInternal -> ForEachUObject -> GetOutermost on a dying object.
-- UE4SS 4.0's StaticFindObject falls back to a walk over EVERY UObject (reading each one's outer chain) whenever the
-- native lookup misses, so a path that isn't loaded (yet), looked up from a loop, walked the whole object array
-- several times a second, and one walk during GC/streaming hit a half-destroyed object. Now every lookup goes
-- through Core.find: one real lookup per path, cached.
--  * /Script/ objects (native classes, their CDOs, their functions) never die: cached forever.
--  * Anything else (Blueprint classes, BP CDOs, instance paths) is cached for the current world only: a world change
--    drops the entry WITHOUT touching the object (a GC'd handle crashes on any method call, see DLT.ui).
--  * A miss is cached too: retried at most every NEG_RETRY seconds, or right after a LoadAsset of its package (the
--    global LoadAsset is wrapped below; each package is asked for at most once per world).
-- The global StaticFindObject is replaced by Core.find, so every call in every file of this Lua state is cached;
-- the real one is only reachable as Core.rawFind (used by Core.find alone).
Core.worldGen = 0
local rawFind = rawget(_G, "__DLT_rawStaticFindObject") or StaticFindObject
_G.__DLT_rawStaticFindObject = rawFind
Core.rawFind = rawFind
local rawLoad = rawget(_G, "__DLT_rawLoadAsset") or LoadAsset
_G.__DLT_rawLoadAsset = rawLoad
local NEG_RETRY = 5
local findCache = {}   -- path -> { o = obj|false, gen = worldGen|nil (permanent), at = clock of a miss }
local loadTried = {}   -- package -> worldGen it was asked for
Core.findStats = { real = 0, hit = 0, miss = 0 }
local function permanent(path) return path:sub(1, 8) == "/Script/" end
function Core.find(path)
    if type(path) ~= "string" or path == "" or not rawFind then return nil end
    local e = findCache[path]
    local now = os.clock()
    if e and (e.gen == nil or e.gen == Core.worldGen) then
        if e.o == false then
            if now - e.at < NEG_RETRY then Core.findStats.miss = Core.findStats.miss + 1; return nil end
        elseif valid(e.o) then
            Core.findStats.hit = Core.findStats.hit + 1
            return e.o
        end
    end
    Core.findStats.real = Core.findStats.real + 1
    local ok, o = pcall(rawFind, path)
    if ok and valid(o) then
        findCache[path] = { o = o, gen = (not permanent(path)) and Core.worldGen or nil }
        return o
    end
    findCache[path] = { o = false, gen = Core.worldGen, at = now }
    return nil
end
-- Core.class / Core.cdo: same cache (names kept for readers); a CDO path is "/Pkg/X.Default__X_C".
Core.class = Core.find
Core.cdo = Core.find
StaticFindObject = Core.find
if type(rawLoad) == "function" then
    LoadAsset = function(pkg, ...)
        if type(pkg) ~= "string" then return rawLoad(pkg, ...) end
        if loadTried[pkg] == Core.worldGen then return nil end
        loadTried[pkg] = Core.worldGen
        local r = rawLoad(pkg, ...)
        for p, e in pairs(findCache) do -- the package may now hold what was missing
            if e.o == false and p:sub(1, #pkg) == pkg then findCache[p] = nil end
        end
        return r
    end
end
-- Called by DLT.ui right before every map load (old world still alive; nothing cached is touched).
function Core.worldChanged()
    Core.worldGen = Core.worldGen + 1
    for p, e in pairs(findCache) do if e.gen ~= nil then findCache[p] = nil end end
end

----------------------------------------------------------------- hooks across map loads
-- Join/load heap-corruption crashes (2026-12-18: joiner 0xc0000374 in table.insert, host luaH_getshortstr ~1-4 s
-- after a map load, with no MP session needed): UE4SS 4.0 frees the callbacks of a hook whose UFunction (or linked
-- object) died on its OWN thread, FCallbackGarbageCollector::StartGCThread (checked in UE4SS.pdb; it is what logs
-- "Freed invalid callbacks!"), while the game thread is running hooks and Lua. Every BP class of the old world dies
-- in LoadMap (main menu -> level kills UI_MainMenu_C:Construct, level -> level kills the level's actor classes), and
-- a class we LoadAsset'd ourselves dies at the next GC. So: no /Game/ hook is ever left for that thread to free.
-- RegisterHook is wrapped; right before every map load (LoadMap pre-hook, game thread, old classes still alive)
-- each /Game/ hook is unregistered by us, and once the new world has settled (2 s) it is registered again, same
-- path and same Lua callbacks, as soon as its class exists. Modules keep their own "hooked" flags untouched, so
-- nothing is hooked twice. /Script/ (native) functions never die and are left alone.
if type(RegisterHook) == "function" and not rawget(_G, "__DLT_rawRegisterHook") then
    local realReg, realUnreg = RegisterHook, rawget(_G, "UnregisterHook")
    _G.__DLT_rawRegisterHook = realReg
    local hooks = {}
    local parkedAt = nil
    Core.hookStats = { parked = 0, restored = 0, failed = 0 }
    RegisterHook = function(path, ...)
        local pre, post = realReg(path, ...)
        if type(path) == "string" and path:sub(1, 6) == "/Game/" and realUnreg then
            hooks[#hooks + 1] = { path = path, cls = path:match("^(.-):") or path, args = table.pack(...),
                pre = pre, post = post, live = true, fails = 0 }
        end
        return pre, post
    end
    UnregisterHook = function(path, pre, post, ...)
        for _, h in ipairs(hooks) do
            if h.path == path and h.pre == pre and h.post == post then h.dead = true; h.live = false end
        end
        if realUnreg then return realUnreg(path, pre, post, ...) end
    end
    local function park()
        local n = 0
        for _, h in ipairs(hooks) do
            if h.live and not h.dead then
                local ok, err = pcall(realUnreg, h.path, h.pre, h.post)
                if ok then h.live = false; n = n + 1
                else log("unhook %s failed (left registered): %s", h.path, tostring(err)) end
            end
        end
        parkedAt = os.clock()
        Core.hookStats.parked = Core.hookStats.parked + n
        if n > 0 then log("map load: %d /Game/ hooks unregistered until the new world is up", n) end
    end
    local function restore()
        if not parkedAt or os.clock() - parkedAt < 2 then return end
        local pending, n = 0, 0
        for _, h in ipairs(hooks) do
            if not h.live and not h.dead then
                if Core.find(h.cls) then
                    local ok, pre, post = pcall(realReg, h.path, table.unpack(h.args, 1, h.args.n))
                    if ok then h.pre, h.post, h.live = pre, post, true; n = n + 1
                    else
                        h.fails = h.fails + 1
                        if h.fails >= 3 then h.dead = true; Core.hookStats.failed = Core.hookStats.failed + 1 end
                        log("rehook %s failed (try %d): %s", h.path, h.fails, tostring(pre))
                    end
                end
                if not h.live and not h.dead then pending = pending + 1 end
            end
        end
        Core.hookStats.restored = Core.hookStats.restored + n
        if n > 0 then log("re-registered %d hooks (%d waiting for their class)", n, pending) end
        if pending == 0 then parkedAt = nil end
    end
    local okP, errP = pcall(RegisterLoadMapPreHook, function() pcall(park) end)
    if not okP then log("RegisterLoadMapPreHook unavailable, hooks not parked: %s", tostring(errP)) end
    LoopInGameThreadWithDelay(500, function() pcall(restore) end)
end

-- FindFirstOf walks the object array too (no outer chain, but still a full walk when nothing matches): cached
-- per class for the current world, re-checked with IsValid on use; a miss is retried at most twice a second.
local firstCache = {}
function Core.findFirst(className)
    local e = firstCache[className]
    local now = os.clock()
    if e and e.gen == Core.worldGen then
        if e.o == false then
            if now - e.at < 0.5 then return nil end
        elseif valid(e.o) then
            return e.o
        end
    end
    local ok, o = pcall(FindFirstOf, className)
    if ok and valid(o) then firstCache[className] = { o = o, gen = Core.worldGen }; return o end
    firstCache[className] = { o = false, gen = Core.worldGen, at = now }
    return nil
end
-- find, and if missing ask the asset registry for its package once per world, then find again
function Core.load(path, pkg)
    if type(path) ~= "string" or path == "" then return nil end
    local o = Core.find(path)
    if o then return o end
    pcall(LoadAsset, pkg or path:match("^(.-)%.") or path)
    return Core.find(path)
end

-- FindAllOf for loops that run several times a second: the list is refreshed at most every maxAge seconds (and
-- after a world change); callers still check each actor (valid) before using it.
local allCache = {}
function Core.findAll(className, maxAge)
    local e = allCache[className]
    local t = os.clock()
    if e and e.gen == Core.worldGen and t - e.at < (maxAge or 1) then return e.list end
    local ok, list = pcall(FindAllOf, className)
    list = (ok and list) or {}
    allCache[className] = { list = list, at = t, gen = Core.worldGen }
    return list
end

function Core.forgetFirst(className) firstCache[className] = nil end
local worldChanged = Core.worldChanged
function Core.worldChanged() firstCache = {}; allCache = {}; worldChanged() end

function Core.gameManager() return Core.findFirst("GameManager_C") end
function Core.playerController() return Core.findFirst("PlayerController") end

-- EasyMultiSave's current slot name, read as a plain property of its GameInstance subsystem (UEMSObject).
-- Replaces EMSFunctionLibrary:GetSlotInfoSaveGame(pc, out) and :GetSortedSaveSlots(pc): the first loads a
-- UEMSInfoSaveGame from disk on every call and hands its FString& out param to Lua through a table, the second
-- returns a temporary TArray<FString> that Lua then reads; both were called right before the two newest
-- join/load heap-corruption crashes (UE4SS 4.0 out-param/return marshalling). nil when there is none.
local emsObj
local function readEmsName(o) return o.CurrentSaveGameName:ToString() end
function Core.saveSlot()
    if not valid(emsObj) then
        emsObj = nil
        local ok, list = pcall(FindAllOf, "EMSObject")
        for _, o in ipairs((ok and list) or {}) do
            local okN, n = pcall(nameOf, o)
            if okN and n and not n:find("^Default__") and valid(o) then emsObj = o; break end
        end
        if not emsObj then return nil end
    end
    local ok, s = pcall(readEmsName, emsObj)
    if ok and type(s) == "string" and s ~= "" then return s end
    return nil
end

function Core.ksl() return Core.find("/Script/Engine.Default__KismetSystemLibrary") end
function Core.wbl() return Core.find("/Script/UMG.Default__WidgetBlueprintLibrary") end
function Core.gameplayStatics() return Core.find("/Script/Engine.Default__GameplayStatics") end
function Core.kml() return Core.find("/Script/Engine.Default__KismetMathLibrary") end

function Core.exec(cmd)
    local pc = Core.playerController()
    if not pc then return false end
    Core.ksl():ExecuteConsoleCommand(pc, cmd, pc)
    return true
end

----------------------------------------------------------------- cross-mod notify
-- Core.notify("settings", "DLT_Multiplayer") runs every handler registered with Core.on("settings", fn)
local handlers = {}
local registered = false
function Core.on(topic, fn)
    handlers[topic] = handlers[topic] or {}
    table.insert(handlers[topic], fn)
    if registered then return end
    registered = true
    RegisterConsoleCommandGlobalHandler("dlt_notify", function(_, params)
        local t = params[1]
        for _, h in ipairs(handlers[t] or {}) do
            local ok, err = pcall(h, params[2], params[3])
            if not ok then log("notify handler error (%s): %s", tostring(t), tostring(err)) end
        end
        return false -- let other mods' Lua states handle it too
    end)
end

function Core.notify(topic, a, b)
    local cmd = "dlt_notify " .. topic
    if a then cmd = cmd .. " " .. a end
    if b then cmd = cmd .. " " .. b end
    return Core.exec(cmd)
end

return Core
