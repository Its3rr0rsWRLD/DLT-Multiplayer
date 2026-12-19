-- Bug reports to the mod's Discord. Sent by the DLTHelper C++ mod (DLTH_Report): the webhook is stored scrambled
-- inside its DLL, never in these Lua files, and the DLL allows 1 report a minute and 5 per game session.
local Core = require("DLT.core")
local log = Core.logger("DLT.report")

local R = {}

function R.available() return type(DLTH_Report) == "function" and type(DLTH_ReportStatus) == "function" end

local function esc(s)
    s = tostring(s or "")
    s = s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" elseif c == "\n" then return "\\n"
        elseif c == "\t" then return "\\t" else return string.format("\\u%04x", c:byte()) end
    end)
    return s
end
-- no @everyone / @here / user or role pings, whatever is typed
local function noPings(s)
    return (tostring(s or ""):gsub("@(%a)", "@\226\128\139%1"):gsub("<@[!&]?%d+>", "[mention]"))
end

-- the last part of this session's UE4SS log (what the mods were doing when the bug happened)
local function logTail(maxChars)
    local t = Core.readFile("ue4ss/UE4SS.log") or ""
    if #t > maxChars then t = t:sub(-maxChars); t = t:gsub("^[^\n]*\n", "") end
    return t
end

local function versions()
    local v = {}
    for line in (Core.readFile(Core.DATA .. "versions.txt") or ""):gmatch("[^\r\n]+") do v[#v + 1] = line end
    return table.concat(v, ", ")
end

function R.setVersion(mod, ver)
    local lines, found = {}, false
    for line in (Core.readFile(Core.DATA .. "versions.txt") or ""):gmatch("[^\r\n]+") do
        if line:match("^" .. mod .. " ") then line = mod .. " " .. ver; found = true end
        lines[#lines + 1] = line
    end
    if not found then lines[#lines + 1] = mod .. " " .. ver end
    Core.writeFile(Core.DATA .. "versions.txt", table.concat(lines, "\n"))
end

R.pending = false
-- Starts sending. Returns true, or false and a reason to show the player.
function R.send(text, contact)
    if not R.available() then return false, "Bug reports need the DLTHelper mod (it comes with DLT Multiplayer and the Mod Menu)." end
    text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if #text < 5 then return false, "Write a few words about what happened first." end
    contact = tostring(contact or ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 64)
    local mods = versions()
    local payload = '{"username":"DLT Bug Reports","allowed_mentions":{"parse":[]},"embeds":[{"title":"Bug report","color":12597547,'
        .. '"description":"' .. esc(noPings(text:sub(1, 1500))) .. '",'
        .. '"fields":[{"name":"Mods","value":"' .. esc(mods ~= "" and mods or "unknown") .. '","inline":true},'
        .. '{"name":"Contact","value":"' .. esc(contact ~= "" and noPings(contact) or "not given") .. '","inline":true}]}]}'
    local lt = logTail(150000)
    local ok, why = DLTH_Report(payload, lt)
    if not ok then return false, "Couldn't send: " .. tostring(why) .. "." end
    R.pending = true
    log("bug report sending (%d chars, log %d chars)", #text, #lt)
    return true
end

-- nil while sending, then "ok" or a message for the player
function R.status()
    if not R.pending then return nil end
    local s = tostring(DLTH_ReportStatus())
    if s == "sending" then return nil end
    R.pending = false
    log("bug report result: %s", s)
    if s == "ok" then return "ok" end
    if s:find("429") then return "Discord is busy right now. Try again in a few minutes." end
    if s:match("^error %-") then return "Couldn't reach Discord. Check your internet connection." end
    return "Sending failed (" .. s .. ")."
end

return R
