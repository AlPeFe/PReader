-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Case & accent insensitive text filter (pure Lua, 100% offline)

local TextFilter = {}

-- UTF-8 Latin letters folded to their plain ASCII equivalent (both cases, so no locale is needed).
local FOLD_GROUPS = {
    a = "ÀÁÂÃÄÅĀĂĄàáâãäåāăą",
    ae = "Ææ",
    c = "ÇĆĈĊČçćĉċč",
    d = "ĎĐÐďđð",
    e = "ÈÉÊËĒĔĖĘĚèéêëēĕėęě",
    g = "ĜĞĠĢĝğġģ",
    h = "ĤĦĥħ",
    i = "ÌÍÎÏĨĪĬĮİìíîïĩīĭįı",
    j = "Ĵĵ",
    k = "Ķķ",
    l = "ĹĻĽĿŁĺļľŀł",
    n = "ÑŃŅŇñńņň",
    o = "ÒÓÔÕÖØŌŎŐòóôõöøōŏő",
    oe = "Œœ",
    r = "ŔŖŘŕŗř",
    s = "ŚŜŞŠśŝşš",
    ss = "ß",
    t = "ŢŤŦţťŧ",
    u = "ÙÚÛÜŨŪŬŮŰŲùúûüũūŭůűų",
    w = "Ŵŵ",
    y = "ÝŶŸýŷÿ",
    z = "ŹŻŽźżž",
}

local UTF8_CHAR = "[%z\1-\127\194-\244][\128-\191]*"

local FOLD = {}
for plain, chars in pairs(FOLD_GROUPS) do
    for ch in chars:gmatch(UTF8_CHAR) do
        FOLD[ch] = plain
    end
end

function TextFilter.fold(text)
    if text == nil then return "" end
    local s = tostring(text):lower()
    -- Drop combining diacritical marks (U+0300..U+036F) found in decomposed (NFD) titles.
    s = s:gsub("\204[\128-\191]", ""):gsub("\205[\128-\175]", "")
    s = s:gsub("[\195-\197][\128-\191]", FOLD)
    return s
end

function TextFilter.trim(text)
    return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function TextFilter.isActive(query)
    return type(query) == "string" and TextFilter.trim(query) ~= ""
end

-- Every whitespace-separated word of `query` must appear somewhere in `text`.
function TextFilter.matches(text, query)
    local haystack = TextFilter.fold(text)
    for word in TextFilter.fold(query):gmatch("%S+") do
        if not haystack:find(word, 1, true) then
            return false
        end
    end
    return true
end

-- Return the entries of `items` that match, preserving order. `get_text(item)` yields searchable text.
function TextFilter.apply(items, query, get_text)
    if not TextFilter.isActive(query) then return items end
    local out = {}
    for _, item in ipairs(items or {}) do
        local text = get_text and get_text(item) or (type(item) == "table" and (item.search_text or item.text)) or item
        if TextFilter.matches(text, query) then
            out[#out + 1] = item
        end
    end
    return out
end

return TextFilter
