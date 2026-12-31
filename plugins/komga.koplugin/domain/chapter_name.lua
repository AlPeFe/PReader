-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Multi-Format Zero-Padded Chapter Naming
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ChapterName = {}

-- Zero-padded chapter number string from numeric `sort`:
-- integers -> "0001", decimals -> "0016.5", negatives -> "-0002".
function ChapterName.numberFor(sort)
    sort = tonumber(sort) or 0
    local sign = sort < 0 and "-" or ""
    local abs = math.abs(sort)
    local int = math.floor(abs)
    if abs == int then
        return sign .. string.format("%04d", int)
    end
    local frac = tostring(abs):match("%.(%d+)$") or ""
    if frac == "" then
        return sign .. string.format("%04d", int)
    end
    return sign .. string.format("%04d", int) .. "." .. frac
end

local function normalizeExtension(ext)
    if type(ext) ~= "string" or ext == "" then
        return ".cbz"
    end
    local clean = ext:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if clean:sub(1, 1) ~= "." then
        clean = "." .. clean
    end
    if not clean:match("^%.[a-z0-9]+$") then
        return ".cbz"
    end
    return clean
end

function ChapterName.forBook(sort, extension)
    return ChapterName.numberFor(sort) .. normalizeExtension(extension)
end

function ChapterName.forSort(sort, extension)
    return ChapterName.forBook(sort, extension)
end

return ChapterName
