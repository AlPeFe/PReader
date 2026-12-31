-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Validated Filename Template Engine
-- Supports {series}, {title}, {number}.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local PathUtil = require("common/pathutil")

local NameTemplate = {}

local SEP = "[%-_%. ]"
local KNOWN = {
    series = true,
    title = true,
    number = true,
}

-- Returns true, or false + kind ("empty" | "unknown" | "missing_number" | "missing_series") + detail.
function NameTemplate.validate(template, opts)
    if type(template) ~= "string" or template:gsub("%s+", "") == "" then
        return false, "empty"
    end
    for key in template:gmatch("{(%w*)}") do
        if not KNOWN[key] then
            return false, "unknown", key
        end
    end
    if not template:find("{number}", 1, true) then
        return false, "missing_number"
    end
    if opts and opts.flat and not template:find("{series}", 1, true) then
        return false, "missing_series"
    end
    return true
end

function NameTemplate.render(template, ctx, max_bytes)
    ctx = ctx or {}
    local tpl = (type(template) == "string" and template ~= "") and template or "{number}"
    local name = tpl:gsub("{(%w+)}", function(key)
        local v = ctx[key]
        if v == nil or v == "" then
            return "\1"
        end
        return tostring(v)
    end)
    -- Collapse empty placeholders together with adjacent separator runs (e.g. " - ")
    name = name:gsub(SEP .. "+\1", ""):gsub("\1" .. SEP .. "*", "")
    name = name:gsub("\1", "")
    name = name:gsub("^" .. SEP .. "+", ""):gsub(SEP .. "+$", "")
    if name:gsub(SEP, "") == "" then
        name = tostring(ctx.number or "_")
    end
    return PathUtil.sanitizeComponent(name, max_bytes)
end

return NameTemplate
