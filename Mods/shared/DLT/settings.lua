-- DLT.Settings — register mod options that show up in the in-game "Mods" menu.
--
--   local S = require("DLT.settings").define("DLT_Multiplayer", {
--       title = "Multiplayer",
--       options = {
--           { key = "enabled",  type = "toggle",   label = "Enabled",         default = true },
--           { key = "maxPlayers", type = "slider", label = "Max players",     default = 4, min = 2, max = 8, step = 1 },
--           { key = "lobby",    type = "dropdown", label = "Lobby type",      default = "Friends only",
--             options = { "Friends only", "Public", "Private" } },
--           { key = "name",     type = "text",     label = "Display name",    default = "" },
--           { key = "menuKey",  type = "keybind",  label = "Open menu key",   default = "F7" },
--       },
--   })
--   S.get("maxPlayers"); S.onChange(function(key, value) ... end)
--
-- Schemas go to DLT_Data/schemas/<id>.json, values to DLT_Data/settings/<id>.json.
-- The Mods menu writes values then broadcasts "dlt_notify settings <id>".
local Core = require("DLT.core")
local log = Core.logger("DLT.Settings")

local M = {}

local function schemaPath(id) return Core.DATA .. "schemas/" .. id .. ".json" end
local function valuesPath(id) return Core.DATA .. "settings/" .. id .. ".json" end
M.schemaPath, M.valuesPath = schemaPath, valuesPath

local function coerce(opt, v)
    if v == nil then return opt.default end
    local t = opt.type
    if t == "toggle" then return v == true
    elseif t == "slider" then
        v = tonumber(v) or opt.default
        if opt.min then v = math.max(opt.min, v) end
        if opt.max then v = math.min(opt.max, v) end
        return v
    elseif t == "dropdown" then
        for _, o in ipairs(opt.options or {}) do if o == v then return v end end
        return opt.default
    end
    return tostring(v)
end

-- Loads saved values merged over defaults (works for any registered mod id).
function M.load(id, schema)
    schema = schema or Core.readJson(schemaPath(id))
    if not schema then return {} end
    local saved = Core.readJson(valuesPath(id)) or {}
    local out = {}
    for _, opt in ipairs(schema.options or {}) do out[opt.key] = coerce(opt, saved[opt.key]) end
    if saved.__enabled == nil then out.__enabled = true else out.__enabled = saved.__enabled == true end
    return out
end

function M.save(id, values)
    return Core.writeJson(valuesPath(id), values)
end

function M.define(id, schema)
    schema.id = id
    schema.version = schema.version or 1
    Core.writeJson(schemaPath(id), schema)
    M.addToIndex(id)
    local values = M.load(id, schema)
    if not Core.readFile(valuesPath(id)) then M.save(id, values) end

    local listeners = {}
    local S = {}
    function S.get(key) return values[key] end
    function S.enabled() return values.__enabled ~= false end
    function S.all() return values end
    function S.onChange(fn) table.insert(listeners, fn) end
    function S.reload()
        local newValues = M.load(id, schema)
        for k, v in pairs(newValues) do
            if values[k] ~= v then
                values[k] = v
                for _, fn in ipairs(listeners) do
                    local ok, err = pcall(fn, k, v)
                    if not ok then log("%s onChange error: %s", id, tostring(err)) end
                end
            end
        end
    end

    Core.on("settings", function(target)
        if target == id or target == "*" then S.reload() end
    end)
    log("registered settings for %s (%d options)", id, #(schema.options or {}))
    return S
end

local INDEX = Core.DATA .. "schemas/index.json"
function M.addToIndex(id)
    local idx = Core.readJson(INDEX) or {}
    for _, v in ipairs(idx) do if v == id then return end end
    table.insert(idx, id)
    Core.writeJson(INDEX, idx)
end

-- Lists every mod that registered settings, for the Mods menu.
function M.listSchemas()
    local out = {}
    for _, id in ipairs(Core.readJson(INDEX) or {}) do
        local s = Core.readJson(schemaPath(id))
        -- skip dev/test mods, and mods that were removed (their folder is gone but the entry stayed)
        local dev = tostring(id):match("^DLT_.*Test") or tostring(id):match("^DLT_Dumper")
        local f = io.open("ue4ss/Mods/" .. tostring(id) .. "/Scripts/main.lua", "rb")
        if f then f:close() end
        if s and f and not dev then table.insert(out, s) end
    end
    return out
end

return M
