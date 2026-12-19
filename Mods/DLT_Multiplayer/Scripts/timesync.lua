-- timesync.lua - host-authoritative time of day and weather for DLT_Multiplayer (module "timesync", loaded by main.lua).
--
-- How the game clock works (GameManager_C, evidence: name table of GameManager.uasset + measured call counts):
--   ReceiveTick/BeginPlay -> ProgressTime: TimeOfDay += 1 game minute, TimeCheck (hourly/daily events, CheckWeather),
--   then Delay(TimeSpeed) and loop. TimeSpeed is therefore SECONDS PER GAME MINUTE (0.83 by default), not a multiplier.
--   TimeSpeed = 0 means Delay(0) = next frame, so the clock advances one minute EVERY FRAME (measured on a joiner:
--   ProgressTime/TimeCheck 1226 calls in 10 s vs ~12 on the host). That was the "joiner clock runs super fast" bug:
--   world.lua held the joiner at TimeSpeed 0 to "freeze" it, and main.lua snapped it back to the host's time twice
--   a second, so the sky raced and jumped (and TimeCheck - bills, haste orders - ran ~100x as often on the joiner).
--
-- Model:
--   * Host broadcasts {ticks, speed, rain state} once a second ("ts") and at once when its clock jumps (sleep/skip).
--   * Joiner runs its clock at the host's TimeSpeed (so the sun/sky move at the normal rate), and corrects drift:
--     <= 2 game minutes: left alone; up to 30 minutes: stepped 1 minute per second towards the host; more: snapped.
--   * Weather: the joiner gets the host's NextRainTime/RainStopTime each second (so its own CheckWeather makes the
--     host's decision, never a random roll of its own) and StartRain/StopRain is called if the rain state differs.
--   * Day rollover: the joiner's TimeCheck still runs (at the normal rate now); its money-moving/spawning systems are
--     handled by hostonly.lua (host-only), money comes from the host.
--   * Kill switch: ue4ss/Mods/DLT_Data/timesync_off.txt
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.time")

local TS = {}
local MP, S
local MIN_TICKS = 600000000          -- one game minute in FDateTime ticks (100 ns)
local DAY_TICKS = 864000000000
local SEND_MS = 1000
local SMALL_MIN, SNAP_MIN = 2, 30    -- drift thresholds (game minutes)

local function valid(o) return o ~= nil and type(o) == "userdata" and o.IsValid ~= nil and o:IsValid() end
local function now() return os.clock() end
local function gmNow()
    if MP and MP.loading then return nil end
    local gm = Core.gameManager()
    if valid(gm) then return gm end
    return nil
end
local function isHost() return MP and MP.role == "host" end
local function isJoiner() return MP and MP.role == "client" and MP.inWorld and not MP.loading end

-- FDateTime <-> ticks. The custom "Ticks" property (main.lua) is tried first; if it doesn't read, the engine's
-- KismetMathLibrary does the conversion (Unix seconds; the game clock moves in whole minutes, so that's exact enough).
local UNIX_EPOCH_TICKS = 621355968000000000
local probed = false
local function kml() return Core.kml() end
local function toInt(v)
    if type(v) == "number" then return math.tointeger(v) or math.floor(v) end
    if v ~= nil then local n = tonumber(tostring(v)); if n then return math.tointeger(n) or math.floor(n) end end
    return nil
end
local function ticksOf(dt)
    if dt == nil then return nil end
    local raw, t
    pcall(function() raw = dt.Ticks end)
    t = toInt(raw)
    if t and t > 0 then return t end
    local secs, err
    local ok = pcall(function() secs = kml():ToUnixTimestamp(dt) end)
    local s = toInt(secs)
    if not probed then
        probed = true
        log("DateTime read probe: Ticks=%s (%s) unix=%s ok=%s", tostring(raw), type(raw), tostring(secs), tostring(ok))
    end
    if s then return s * 10000000 + UNIX_EPOCH_TICKS end
    return nil
end
-- write an FDateTime property (gm.TimeOfDay etc.)
local function setDateTime(obj, prop, ticks)
    local ok = pcall(function() obj[prop] = { Ticks = ticks } end)
    if ok and ticksOf(obj[prop]) == ticks then return true end
    local secs = (ticks - UNIX_EPOCH_TICKS) // 10000000
    ok = pcall(function() obj[prop] = kml():FromUnixTimestamp(secs) end)
    if ok and ticksOf(obj[prop]) then return true end
    log("could not write %s", prop)
    return false
end
TS.ticksOf, TS.setDateTime = ticksOf, setDateTime   -- for other modules (FDateTime.Ticks does not read in this build)
local function fmt(t) return t and string.format("%d", t) or nil end
local function num(s) local n = tonumber(s); return n and (math.tointeger(n) or math.floor(n)) or nil end
local function clockStr(t)
    if not t then return "?" end
    local d = t // DAY_TICKS
    local m = (t % DAY_TICKS) // MIN_TICKS
    return string.format("d%d %02d:%02d", d, m // 60, m % 60)
end

local function raining(gm)
    local on = false
    pcall(function() if valid(gm.Rain) then on = gm.Rain:IsActive() and true or false end end)
    return on
end

-- weather timeline (cloud cover / rain fade, drives MPC_Weather): playback position and alpha
local function weatherTl(gm)
    local pos, alpha, playing, len
    pcall(function()
        local tl = gm.WeatherTimeLine
        if valid(tl) then
            pos = tl:GetPlaybackPosition()
            playing = tl:IsPlaying()
            len = tl:GetTimelineLength()
        end
    end)
    pcall(function() alpha = gm.WeatherTimeLine_Alpha_420B8FD044FECAEF51F27D8F566C58E7 end)
    return pos, alpha, playing, len
end

----------------------------------------------------------------- host
local function hostState(gm)
    local pos, alpha = weatherTl(gm)
    return {
        wp = pos, wa = alpha,
        t = "ts",
        k = fmt(ticksOf(gm.TimeOfDay)),
        sp = gm.TimeSpeed,
        nr = fmt(ticksOf(gm.NextRainTime)),
        rs = fmt(ticksOf(gm.RainStopTime)),
        r = raining(gm),
    }
end

local lastSend, lastTicks, lastAt = 0, nil, 0
local function hostTick()
    local gm = gmNow()
    if not gm then return end
    local t = ticksOf(gm.TimeOfDay)
    if not t then return end
    local jumped = false
    if lastTicks then
        local sp = gm.TimeSpeed
        local dtReal = now() - lastAt
        local expected = (sp and sp > 0) and (dtReal / sp) or 0
        local moved = (t - lastTicks) / MIN_TICKS
        -- a jump: much more (or less) game time than the clock could have produced
        if moved < -1 or moved > expected + 5 then jumped = true end
    end
    lastTicks, lastAt = t, now()
    local r = raining(gm)
    if r ~= TS.lastRain then TS.lastRain = r; jumped = true end
    if jumped or now() - lastSend >= SEND_MS / 1000 then
        lastSend = now()
        local m = hostState(gm)
        if jumped then m.j = true; log("host clock jump -> %s, sent at once", clockStr(t)) end
        MP.broadcast(m, jumped)
    end
end

----------------------------------------------------------------- joiner
local last = nil       -- last host state { k, sp, at = receive time, nr, rs, r }
local rainMismatchSince = nil

local function onTs(_, m)
    if not (MP and MP.role == "client") then return end
    local k = num(m.k)
    if not k then return end
    last = { k = k, sp = tonumber(m.sp), at = now(), nr = num(m.nr), rs = num(m.rs), r = m.r and true or false, j = m.j,
             wp = tonumber(m.wp), wa = tonumber(m.wa) }
    if m.j then TS.apply(true) end
end

-- host time now, extrapolated from the last message at the host's speed (whole game minutes, like the game's own clock)
local function hostNow()
    if not last then return nil end
    local sp = last.sp
    local mins = (sp and sp > 0) and math.floor((now() - last.at) / sp) or 0
    return last.k + mins * MIN_TICKS
end

TS.stats = { snaps = 0, steps = 0, maxDrift = 0 }
function TS.apply(force)
    if not isJoiner() or not last then return end
    local gm = gmNow()
    if not gm then return end
    -- run at the host's speed (never 0: that ticks the clock every frame)
    if last.sp and last.sp > 0 then
        pcall(function() if gm.TimeSpeed ~= last.sp then gm.TimeSpeed = last.sp end end)
    end
    local mine, host = ticksOf(gm.TimeOfDay), hostNow()
    if not (mine and host) then return end
    local drift = (mine - host) / MIN_TICKS
    if math.abs(drift) > TS.stats.maxDrift and not force then TS.stats.maxDrift = math.abs(drift) end
    if force or math.abs(drift) > SNAP_MIN then
        setDateTime(gm, "TimeOfDay", host)
        pcall(function() gm:UpdateSunRotation() end)
        TS.stats.snaps = TS.stats.snaps + 1
        if math.abs(drift) >= 1 then log("joiner clock snapped %s -> %s (drift %.0f min)", clockStr(mine), clockStr(host), drift) end
    elseif math.abs(drift) > SMALL_MIN then
        local step = drift > 0 and -MIN_TICKS or MIN_TICKS
        setDateTime(gm, "TimeOfDay", mine + step)
        TS.stats.steps = TS.stats.steps + 1
    end
end

local function applyWeather()
    if not isJoiner() or not last then return end
    local gm = gmNow()
    if not gm then return end
    -- the host's rain schedule, so the joiner's own CheckWeather never rolls its own
    if last.nr and ticksOf(gm.NextRainTime) ~= last.nr then setDateTime(gm, "NextRainTime", last.nr) end
    if last.rs and ticksOf(gm.RainStopTime) ~= last.rs then setDateTime(gm, "RainStopTime", last.rs) end
    -- cloud cover: the weather timeline (MPC_Weather) follows the host's position when neither side is fading
    pcall(function()
        local pos, _, playing = weatherTl(gm)
        if last.wp and pos and not playing and math.abs(pos - last.wp) > 0.05 then
            gm.WeatherTimeLine:SetPlaybackPosition(last.wp, false, true)
            log("joiner cloud cover %.2f -> %.2f (host)", pos, last.wp)
        end
    end)
    local mine = raining(gm)
    if mine == last.r then rainMismatchSince = nil; return end
    rainMismatchSince = rainMismatchSince or now()
    if now() - rainMismatchSince < 2 then return end
    rainMismatchSince = nil
    log("joiner weather -> %s (host)", last.r and "rain" or "dry")
    pcall(function() if last.r then gm:StartRain() else gm:StopRain() end end)
    if last.nr and ticksOf(gm.NextRainTime) ~= last.nr then setDateTime(gm, "NextRainTime", last.nr) end
    if last.rs and ticksOf(gm.RainStopTime) ~= last.rs then setDateTime(gm, "RainStopTime", last.rs) end
end

----------------------------------------------------------------- diagnostics (every 5 s in a session)
local calls = {}
local hooked = {}
local function hookCounts()
    for _, fn in ipairs({ "ProgressTime", "TimeCheck", "CheckWeather", "StartRain", "StopRain", "UpdateDailyBills" }) do
        if not hooked[fn] then
            hooked[fn] = pcall(RegisterHook, "/Game/BP/Player/GameManager/GameManager.GameManager_C:" .. fn, function()
                calls[fn] = (calls[fn] or 0) + 1
            end)
        end
    end
end

local function report(tag)
    local gm = gmNow()
    if not gm then return end
    local t = ticksOf(gm.TimeOfDay)
    local parts = {}
    for k, v in pairs(calls) do parts[#parts + 1] = k .. "=" .. v end
    table.sort(parts)
    calls = {}
    local drift = "-"
    if isJoiner() and t and hostNow() then drift = string.format("%.1f", (t - hostNow()) / MIN_TICKS) end
    local pos, alpha, playing, len = weatherTl(gm)
    local cv, sun = "?", "?"
    pcall(function() cv = tostring(gm.Clouds:IsVisible()) end)
    pcall(function() local r = gm.Sun:K2_GetActorRotation(); sun = string.format("%.1f/%.1f", r.Pitch, r.Yaw) end)
    log("CLOUDS %s tl=%s/%s alpha=%s playing=%s cloudsVisible=%s sun=%s", tag or "", tostring(pos), tostring(len),
        tostring(alpha), tostring(playing), cv, sun)
    log("CLOCK %s role=%s time=%s ticks=%s speed=%s rain=%s nextRain=%s rainStop=%s drift=%s money=%s calls{%s}",
        tag or "", tostring(MP.role), clockStr(t), fmt(t) or "?", tostring(gm.TimeSpeed), tostring(raining(gm)),
        clockStr(ticksOf(gm.NextRainTime)), clockStr(ticksOf(gm.RainStopTime)), drift, tostring(gm.Money), table.concat(parts, " "))
end
TS.report = report

----------------------------------------------------------------- module interface (main.lua)
local function unfreezeWorld()
    -- world.lua holds the joiner at TimeSpeed 0 ("frozen"), which actually runs the clock every frame
    local W = package.loaded["world"]
    if type(W) == "table" and W.freezeJoinerClock then
        W.freezeJoinerClock = false
        log("world.lua joiner clock freeze turned off (TimeSpeed 0 = one game minute per frame)")
    end
end

function TS.onSessionStart(role)
    last, lastTicks, rainMismatchSince = nil, nil, nil
    TS.stats = { snaps = 0, steps = 0, maxDrift = 0 }
    unfreezeWorld()
    log("session start as %s", tostring(role))
end
function TS.onJoinerReady(peer)
    local gm = gmNow()
    if gm and isHost() then local m = hostState(gm); m.j = true; MP.send(peer, m, true) end
end
function TS.onLevelLoaded() lastTicks = nil end
function TS.onSessionEnd() last = nil; log("session end") end

function TS.init(mp, settings)
    MP, S = mp, settings
    if Core.readFile(Core.DATA .. "timesync_off.txt") then log("disabled by DLT_Data/timesync_off.txt"); return end
    MP.on("ts", onTs)
    MP.on("ts_shot", function(from)
        if MP.role ~= "client" or from ~= MP.hostId then return end
        report("shot")
        -- both test copies share one Screenshots folder: a short offset keeps the file names apart
        ExecuteWithDelay(400, function() ExecuteInGameThread(function() Core.exec("shot showui") end) end)
    end)
    MP.timesync = TS
    unfreezeWorld()
    LoopInGameThreadWithDelay(250, function()
        if MP and MP.loading then return end
        if not MP.role then return end
        local ok, err = pcall(function()
            if isHost() then hostTick() elseif isJoiner() then TS.apply(false) end
        end)
        if not ok then log("tick error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(1000, function()
        if MP and MP.loading then return end
        if not isJoiner() then return end
        local ok, err = pcall(applyWeather)
        if not ok then log("weather error: %s", tostring(err)) end
    end)
    -- diagnostics (CLOCK/CLOUDS logs + call counters on hot functions): off unless DLT_Data/timesync_debug.txt
    -- exists or "dlt_time debug" turns them on; "dlt_time stat" still prints one report any time
    TS.debug = Core.readFile(Core.DATA .. "timesync_debug.txt") ~= nil
    LoopInGameThreadWithDelay(5000, function()
        if not TS.debug then return end
        if MP and MP.loading then return end
        if not MP.role or not gmNow() then return end
        pcall(hookCounts)
        pcall(report)
    end)
    RegisterConsoleCommandGlobalHandler("dlt_time", function(_, p)
        ExecuteInGameThread(function()
            local ok, err = pcall(function()
                local gm = gmNow()
                if not gm then log("dlt_time: not in game"); return end
                local c = p[1] or "stat"
                if c == "stat" then report(p[2])
                elseif c == "debug" then TS.debug = not TS.debug; log("diagnostics %s", TS.debug and "on" or "off")
                elseif c == "set" and p[2] then
                    -- dlt_time set HH:MM : same day (host: everyone follows)
                    local h, mi = p[2]:match("^(%d+):(%d+)$")
                    local t = ticksOf(gm.TimeOfDay)
                    local nt = (t // DAY_TICKS) * DAY_TICKS + (tonumber(h) * 60 + tonumber(mi)) * MIN_TICKS
                    setDateTime(gm, "TimeOfDay", nt)
                    log("dev: time %s -> %s", clockStr(t), clockStr(nt))
                elseif c == "shotboth" and isHost() then
                    -- dev: screenshot on the host and every joiner at the same moment (tests)
                    MP.broadcast({ t = "ts_shot" }, true)
                    Core.exec("shot showui")
                    report("shot")
                elseif c == "rain" then
                    if p[2] == "off" then gm:StopRain() else gm:StartRain() end
                    log("dev: rain %s", p[2] or "on")
                end
            end)
            if not ok then log("dlt_time error: %s", tostring(err)) end
        end)
        return true
    end)
    log("time sync ready")
end

return TS
