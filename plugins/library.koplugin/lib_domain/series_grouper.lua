-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Smart Fuzzy Manga Series Grouper & Natural Chapter Sorter
-- Collapses 40,000+ inconsistently named manga files (Mihon/Tachiyomi, Komga, scanlations,
-- Spanish/English/Romaji naming chaos, ComicInfo.xml) into clean Series Cards while keeping
-- standalone Books strictly unmerged and distinct sequels separated.

local PathUtil = require("lib_common/pathutil")
local L10n = require("lib_common/l10n")

local SeriesGrouper = {}

-- UTF-8 diacritic / accent / macron / typographic punctuation folding map.
local DIACRITIC_MAP = {
    ["á"] = "a", ["à"] = "a", ["â"] = "a", ["ä"] = "a", ["ã"] = "a", ["å"] = "a", ["ā"] = "a",
    ["Á"] = "a", ["À"] = "a", ["Â"] = "a", ["Ä"] = "a", ["Ã"] = "a", ["Å"] = "a", ["Ā"] = "a",
    ["é"] = "e", ["è"] = "e", ["ê"] = "e", ["ë"] = "e", ["ē"] = "e",
    ["É"] = "e", ["È"] = "e", ["Ê"] = "e", ["Ë"] = "e", ["Ē"] = "e",
    ["í"] = "i", ["ì"] = "i", ["î"] = "i", ["ï"] = "i", ["ī"] = "i",
    ["Í"] = "i", ["Ì"] = "i", ["Î"] = "i", ["Ï"] = "i", ["Ī"] = "i",
    ["ó"] = "o", ["ò"] = "o", ["ô"] = "o", ["ö"] = "o", ["õ"] = "o", ["ø"] = "o", ["ō"] = "o",
    ["Ó"] = "o", ["Ò"] = "o", ["Ô"] = "o", ["Ö"] = "o", ["Õ"] = "o", ["Ø"] = "o", ["Ō"] = "o",
    ["ú"] = "u", ["ù"] = "u", ["û"] = "u", ["ü"] = "u", ["ū"] = "u",
    ["Ú"] = "u", ["Ù"] = "u", ["Û"] = "u", ["Ü"] = "u", ["Ū"] = "u",
    ["ñ"] = "n", ["Ñ"] = "n",
    ["ç"] = "c", ["Ç"] = "c",
    ["ý"] = "y", ["ÿ"] = "y", ["Ý"] = "y", ["Ÿ"] = "y",
    ["ß"] = "ss", ["œ"] = "oe", ["Œ"] = "oe", ["æ"] = "ae", ["Æ"] = "ae",
    ["×"] = "x",
    ["’"] = "'", ["‘"] = "'", ["“"] = '"', ["”"] = '"',
    ["–"] = "-", ["—"] = "-", ["−"] = "-",
    ["【"] = "[", ["】"] = "]", ["《"] = "[", ["》"] = "]",
    ["¡"] = "!", ["¿"] = "?", ["«"] = '"', ["»"] = '"', ["…"] = "...", ["·"] = " ", ["・"] = " ",
}

-- Container folders that say nothing about a book. Matching them would make a search for
-- "manga" or "libros" return the whole library.
local SEARCH_IGNORED_FOLDERS = {
    manga = true, mangas = true, comic = true, comics = true,
    book = true, books = true, ebook = true, ebooks = true, libro = true, libros = true,
    library = true, biblioteca = true, onboard = true,
    download = true, downloads = true, descargas = true,
}

-- Generic container folder names that are NOT manga series titles.
local GENERIC_FOLDERS = {
    manga = true, mangas = true, comic = true, comics = true,
    book = true, books = true, libro = true, libros = true,
    ebook = true, ebooks = true, komga = true, mihon = true, tachiyomi = true,
    download = true, downloads = true, descargas = true,
    manual = true, ["local"] = true, onboard = true, root = true,
    new = true, nuevos = true, unsorted = true, reading = true, leyendo = true,
    complete = true, completed = true, terminado = true, terminados = true,
    read = true, unread = true, favorites = true, favoritos = true,
    library = true, biblioteca = true, media = true, files = true, archivos = true,
    shonen = true, shounen = true, seinen = true, shojo = true, shoujo = true, josei = true,
    webtoon = true, webtoons = true, manhwa = true, manhua = true, doujin = true, doujinshi = true,
}

-- Known release/quality/language noise tokens stripped from normalized series keys.
local NOISE_TOKENS = {
    hq = true, lq = true, raw = true, raws = true, kcc = true,
    digital = true, webrip = true, scan = true, scans = true, fansub = true,
    esp = true, spa = true, eng = true, jpn = true, lat = true,
    es = true, en = true, jp = true,
    colored = true, color = true, uncensored = true, fixed = true,
    repack = true, complete = true, completo = true, completa = true,
    tankobon = true, kanzenban = true, omnibus = true, bunkoban = true,
    dl = true, cbz = true, cbr = true, cb7 = true, pdf = true, epub = true,
}

-- Leading articles ignored when checking fuzzy similarity.
local LEADING_ARTICLES = {
    the = true, a = true, an = true,
    el = true, la = true, los = true, las = true, un = true, una = true,
}

-- Sequel / spin-off / edition markers that MUST NOT be blurred across distinct series.
local SEQUEL_GUARD_TOKENS = {
    ii = true, iii = true, iv = true, v = true,
    ["2"] = true, ["3"] = true, ["4"] = true,
    z = true, gt = true, re = true, super = true,
    black = true, label = true, darkness = true, nidaime = true,
    shippuden = true, next = true, gaiden = true, zero = true,
    after = true, plus = true, ex = true, dx = true, kai = true,
    brotherhood = true, final = true, origins = true, chronicles = true,
    remake = true, reboot = true, spinoff = true, side = true,
}

local KNOWN_EXTENSIONS = {
    cbz = true, cbr = true, cb7 = true, cbt = true,
    epub = true, pdf = true, mobi = true, azw = true, azw3 = true,
    fb2 = true, djvu = true, txt = true, rtf = true,
    doc = true, docx = true, html = true, htm = true,
    chm = true, pdb = true, prc = true, zip = true, rar = true,
}

-- Fold UTF-8 diacritics & typographic punctuation into clean ASCII.
function SeriesGrouper.foldDiacritics(str)
    if type(str) ~= "string" or str == "" then return "" end
    -- Fast ASCII check: skip multi-byte gsub when string is pure 7-bit ASCII
    if not str:find("[\128-\255]") then
        return str
    end
    return (str:gsub("[\192-\255][\128-\191]*", function(ch)
        return DIACRITIC_MAP[ch] or ch
    end))
end

-- Strip known book/manga file extension (case-insensitive).
function SeriesGrouper.stripExtension(filename)
    if type(filename) ~= "string" then return "" end
    local stem, ext = filename:match("^(.*)%.([^%.]+)$")
    if stem and ext and KNOWN_EXTENSIONS[ext:lower()] then
        return stem
    end
    return filename
end

-- Strip Mihon / Syncthing trailing hashes & device conflict suffixes.
-- Examples:
--   "Capítulo 100_8e2067" -> "Capítulo 100"
--   "118_854cab_Mi Note 10 Lite_Jun-16-0418-2026_1" -> "118"
function SeriesGrouper.stripHashAndConflictSuffixes(stem)
    if type(stem) ~= "string" or stem == "" then return "" end
    local out = stem
    -- Syncthing / Android sync conflict suffix: _<Device>_<Mon>-<DD>-<HHMM>-<YYYY>_<N>
    out = out:gsub("_[^_]+_[A-Z][a-z][a-z]%-%d%d%-%d%d%d%d%-%d%d%d%d_%d+$", "")
    -- Mihon 6-char hex hash suffix: _[0-9a-f]{6}
    out = out:gsub("_[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$", "")
    -- Sometimes double hash or trailing _tmp
    out = out:gsub("_tmp$", "")
    return out
end

-- Strip all bracketed/parenthesized/braced tags: [...], (...), {...} (including nested [[...]]).
function SeriesGrouper.stripTags(str)
    if type(str) ~= "string" or str == "" then return "" end
    local out = SeriesGrouper.foldDiacritics(str)
    local prev
    local guard = 0
    repeat
        prev = out
        out = out:gsub("%b[]", " "):gsub("%b()", " "):gsub("%b{}", " ")
        guard = guard + 1
    until out == prev or guard >= 6
    -- Strip any stray unmatched brackets
    out = out:gsub("[%[%]()%{%}]", " ")
    return out
end

-- Check if a folder name looks like a volume/chapter/season subfolder (e.g. "Vol. 01", "Tomo 2", "Season 1").
local function isVolumeSubfolder(name)
    if type(name) ~= "string" or name == "" then return false end
    local low = SeriesGrouper.foldDiacritics(name):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if low:match("^vol%.?%s*%d")
        or low:match("^volume%s*%d")
        or low:match("^volumen%s*%d")
        or low:match("^tomo%s*%d")
        or low:match("^tome%s*%d")
        or low:match("^t%.?%d+$")
        or low:match("^v%.?%d+$")
        or low:match("^season%s*%d")
        or low:match("^temporada%s*%d")
        or low:match("^part%s*%d")
        or low:match("^parte%s*%d")
        or low:match("^arc%s*%d")
        or low:match("^ch%.?%s*%d")
        or low:match("^cap%.?%s*%d")
        or low:match("^capitulo%s*%d")
        or low:match("^chapters?$")
        or low:match("^volumes?$")
        or low:match("^tomos?$")
    then
        return true
    end
    return false
end

-- Check if a folder name is a Mihon/Tachiyomi source bucket like "NovelCool (ES)", "MangaDex (ES-419)", "Comick (Unoriginal) (EN)".
local function isSourceBucketFolder(name)
    if type(name) ~= "string" or name == "" then return false end
    local low = SeriesGrouper.foldDiacritics(name):lower()
    if low:match("%(%s*es%s*%)$")
        or low:match("%(%s*en%s*%)$")
        or low:match("%(%s*es%-419%s*%)$")
        or low:match("%(%s*all%s*%)$")
        or low:match("%(%s*jp%s*%)$")
        or low:match("%(%s*fr%s*%)$")
        or low:match("%(%s*pt%-br%s*%)$")
    then
        return true
    end
    return false
end

local function isGenericFolder(name)
    if type(name) ~= "string" or name == "" then return true end
    local low = SeriesGrouper.foldDiacritics(name):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if GENERIC_FOLDERS[low] then return true end
    if isVolumeSubfolder(low) then return true end
    if isSourceBucketFolder(name) then return true end
    return false
end

-- Extract natural volume/chapter/extra ordering metadata from filename + optional ComicInfo table.
function SeriesGrouper.extractOrderInfo(filename, comicinfo)
    local raw_stem = SeriesGrouper.stripHashAndConflictSuffixes(SeriesGrouper.stripExtension(filename or ""))
    local folded = SeriesGrouper.foldDiacritics(raw_stem)
    local low = folded:lower()

    local volume = nil
    local chapter = nil
    local chapter_end = nil
    local is_extra = false

    -- Detect extra/omake/special/bonus markers
    if low:find("%f[%a]extra%f[%A]")
        or low:find("%f[%a]omake%f[%A]")
        or low:find("%f[%a]special%f[%A]")
        or low:find("%f[%a]especial%f[%A]")
        or low:find("%f[%a]bonus%f[%A]")
        or low:find("%f[%a]oneshot%f[%A]")
        or low:find("one%-shot")
        or low:find("%f[%a]pilot%f[%A]")
        or low:find("%f[%a]gaiden%f[%A]")
        or low:find("%f[%a]epilogo%f[%A]")
        or low:find("%f[%a]epilogue%f[%A]")
    then
        is_extra = true
    end

    -- 1. ComicInfo.xml overrides (when present)
    if type(comicinfo) == "table" then
        if tonumber(comicinfo.volume) then
            volume = tonumber(comicinfo.volume)
        end
        if tonumber(comicinfo.number) then
            chapter = tonumber(comicinfo.number)
        end
    end

    -- Strip bracketed tags before parsing numbers so "(2021)" or "[r2]" never confuses vol/ch!
    local clean = SeriesGrouper.stripTags(folded)
    local clow = clean:lower()

    -- 2. Explicit Volume / Tomo markers (if not already provided by ComicInfo)
    if not volume then
        local v_str = clow:match("%f[%a]vol%.?[%s_%-%.]*0*(%d+%.?%d*)")
            or clow:match("%f[%a]volume[%s_%-%.]*0*(%d+%.?%d*)")
            or clow:match("%f[%a]volumen[%s_%-%.]*0*(%d+%.?%d*)")
            or clow:match("%f[%a]tomo[%s_%-%.]*0*(%d+%.?%d*)")
            or clow:match("%f[%a]tome[%s_%-%.]*0*(%d+%.?%d*)")
            or clow:match("[%s_%-%.]t%.?0*(%d+)%f[^%w]")
            or clow:match("^t%.?0*(%d+)%f[^%w]")
        if v_str then
            volume = tonumber(v_str)
        end
    end

    -- 3. Explicit Chapter / Capítulo / Episode / # markers
    if not chapter then
        -- Range: c001-010, ch. 1-5, cap 1-10
        local c1, c2 = clow:match("%f[%a]ch%.?[%s_%-%.]*0*(%d+%.?%d*)%s*%-%s*0*(%d+%.?%d*)")
        if not c1 then
            c1, c2 = clow:match("%f[%a]cap%.?[%s_%-%.]*0*(%d+%.?%d*)%s*%-%s*0*(%d+%.?%d*)")
        end
        if not c1 then
            c1, c2 = clow:match("%f[%a]capitulo[%s_%-%.]*0*(%d+%.?%d*)%s*%-%s*0*(%d+%.?%d*)")
        end
        if not c1 then
            c1, c2 = clow:match("[%s_%-%.]c0*(%d+%.?%d*)%s*%-%s*c?0*(%d+%.?%d*)")
        end
        if not c1 then
            c1, c2 = clow:match("^c0*(%d+%.?%d*)%s*%-%s*c?0*(%d+%.?%d*)")
        end
        if c1 then
            chapter = tonumber(c1)
            chapter_end = tonumber(c2)
        else
            local c_str = clow:match("%f[%a]capitulo[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]chapter[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]chap%.?[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]ch%.?[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]cap%.?[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]episodio[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]episode[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("%f[%a]ep%.?[%s_%-:%.,]*0*(%d+%.?%d*)")
                or clow:match("#0*(%d+%.?%d*)")
                or clow:match("[%s_%-%.]c0*(%d+%.?%d*)%f[^%w]")
                or clow:match("^c0*(%d+%.?%d*)%f[^%w]")
            if c_str then
                chapter = tonumber(c_str)
            end
        end
    end

    -- 4. Short `v01` / `v1` volume marker — ONLY if it's NOT a trailing revision tag after `#003` or `ch`!
    -- Example: "Berserk v01" -> volume=1; "Berserk - #003 (RAW) v2" -> already has chapter=3, so ignore "v2" revision!
    if not volume and not chapter then
        local v_short = clow:match("[%s_%-%.]v0*(%d+%.?%d*)%f[^%w]")
            or clow:match("^v0*(%d+%.?%d*)%f[^%w]")
        if v_short then
            volume = tonumber(v_short)
        end
    elseif not volume and chapter then
        -- Allow v01 BEFORE ch/c (e.g. "v02 c015"), reject v2 AFTER ch/# (e.g. "#003 v2")
        local v_pos, _, v_short = clow:find("[%s_%-%.]v0*(%d+)%f[^%w]")
        if not v_pos then
            v_pos, _, v_short = clow:find("^v0*(%d+)%f[^%w]")
        end
        local c_pos = clow:find("%f[%a]ch") or clow:find("%f[%a]cap") or clow:find("#") or clow:find("[%s_%-%.]c%d")
        if v_pos and c_pos and v_pos < c_pos then
            volume = tonumber(v_short)
        end
    end

    -- 5. "01 de 12" / "01 of 12"
    if not volume and not chapter then
        local d_str = clow:match("0*(%d+%.?%d*)%s+de%s+%d+")
            or clow:match("0*(%d+%.?%d*)%s+of%s+%d+")
        if d_str then
            volume = tonumber(d_str)
        end
    end

    -- 6. Pure numeric stem (e.g. "37" from "37_4e8c9d.cbz", "118" from "118_854cab_Mi Note...")
    if not volume and not chapter then
        local trimmed = clow:gsub("^%s+", ""):gsub("%s+$", "")
        local pure_num = trimmed:match("^0*(%d+%.?%d*)$")
        if pure_num then
            chapter = tonumber(pure_num)
        end
    end

    -- 7. Trailing numeric range ("TayuTayu 1-10") or trailing standalone number ("One Piece 04", "KXS-05", "Manga - 01")
    if not volume and not chapter then
        local trimmed = clow:gsub("[%s_%-%.]+$", "")
        local r1, r2 = trimmed:match("[%s_%-%.]0*(%d+%.?%d*)%s*%-%s*0*(%d+%.?%d*)$")
        if r1 then
            chapter = tonumber(r1)
            chapter_end = tonumber(r2)
        else
            local trailing = trimmed:match("[%s_%-%.]0*(%d+%.?%d*)$")
            if trailing then
                local n = tonumber(trailing)
                -- Avoid misclassifying standalone 4-digit years like "1984" or "2021" unless small
                if n and (n < 1900 or n > 2099) then
                    chapter = n
                end
            end
        end
    end

    -- Build deterministic natural fallback key for tie-breaking
    local nat_key = (clow:gsub("%d+", function(d)
        return string.format("%08d", tonumber(d) or 0)
    end))

    -- Precompute strict-weak-ordering sort tuple:
    --   bucket 1 = volume-only (Vol. 1, Vol. 2)
    --   bucket 2 = chapter-bearing (Cap. 10, Vol. 1 Ch. 5, Cap. 10.5, Cap. 92.5 Extra)
    --   bucket 3 = unnumbered extras / specials
    local bucket, primary, secondary
    if volume ~= nil and chapter == nil then
        bucket = 1
        primary = volume
        secondary = 0
    elseif chapter ~= nil then
        bucket = 2
        primary = chapter
        secondary = volume or 0
    else
        bucket = 3
        primary = 0
        secondary = 0
    end

    return {
        volume = volume,
        chapter = chapter,
        chapter_end = chapter_end,
        is_extra = is_extra,
        stem = raw_stem,
        sort_bucket = bucket,
        sort_primary = primary,
        sort_secondary = secondary,
        sort_extra = is_extra and 1 or 0,
        nat_key = nat_key,
    }
end

local function formatNumber(n)
    return n == math.floor(n) and string.format("%d", n) or tostring(n)
end

-- Short label of a chapter item: "Vol. 1", "Cap. 45.5", "Vol. 8 · Cap. 78", "Cap. 92.5 · Extra".
function SeriesGrouper.shortLabel(item)
    local order = item and item.order
    if not order then return item and item.filename or "" end
    local label
    if order.volume and order.chapter then
        label = L10n.template("Vol. %1 · Ch. %2", formatNumber(order.volume), formatNumber(order.chapter))
    elseif order.volume then
        label = L10n.template("Vol. %1", formatNumber(order.volume))
    elseif order.chapter then
        local num = formatNumber(order.chapter)
        if order.chapter_end then num = num .. "-" .. formatNumber(order.chapter_end) end
        label = L10n.template("Ch. %1", num)
    end
    if order.is_extra then
        return label and L10n.template("%1 · Extra", label) or L10n.t("Extra")
    end
    if label then return label end
    return order.stem ~= "" and order.stem or item.filename or ""
end

-- Strict weak ordering comparator for chapters/volumes inside a series.
function SeriesGrouper.compareChapters(a, b)
    local oa = a.order or a
    local ob = b.order or b
    local ba, bb = oa.sort_bucket or 3, ob.sort_bucket or 3
    if ba ~= bb then return ba < bb end
    local pa, pb = oa.sort_primary or 0, ob.sort_primary or 0
    if pa ~= pb then return pa < pb end
    local sa, sb = oa.sort_secondary or 0, ob.sort_secondary or 0
    if sa ~= sb then return sa < sb end
    local ea, eb = oa.sort_extra or 0, ob.sort_extra or 0
    if ea ~= eb then return ea < eb end
    local na, nb = oa.nat_key or "", ob.nat_key or ""
    if na ~= nb then return na < nb end
    return (a.path or "") < (b.path or "")
end

-- Extract raw series title candidate from a filename (stripping tags, extensions, hashes, vol/ch suffixes).
-- Returns `raw_title, is_chapter_only, has_scanlator_prefix`.
function SeriesGrouper.extractFilenameSeriesStem(filename)
    local stem = SeriesGrouper.stripHashAndConflictSuffixes(SeriesGrouper.stripExtension(filename or ""))
    local folded = SeriesGrouper.foldDiacritics(stem)
    local untagged = SeriesGrouper.stripTags(folded)
    local low = untagged:lower()

    -- Detect Mihon scanlator prefix pattern: "<Scanlator>_Vol.8 Ch.78" or "<Scanlator>_Ch. 80"
    local has_scanlator_prefix = false
    if untagged:find("_[Vv]ol%.?%s*%d")
        or untagged:find("_[Cc]h%.?%s*%d")
        or untagged:find("_[Cc]ap%.?%s*%d")
        or untagged:find("_[Cc]apitulo%s*%d")
        or untagged:find("_[Cc]hapter%s*%d")
    then
        has_scanlator_prefix = true
    end

    -- Check if filename starts directly with a volume/chapter/number (chapter-only filename!)
    local trimmed_low = low:gsub("^%s+", "")
    if trimmed_low == ""
        or trimmed_low:match("^%d+%.?%d*$")
        or trimmed_low:match("^capitulo[%s_%-:%d]")
        or trimmed_low:match("^chapter[%s_%-:%d]")
        or trimmed_low:match("^chap%.?[%s_%-:%d]")
        or trimmed_low:match("^ch%.?[%s_%-:%d]")
        or trimmed_low:match("^cap%.?[%s_%-:%d]")
        or trimmed_low:match("^vol%.?[%s_%-:%d]")
        or trimmed_low:match("^volume[%s_%-:%d]")
        or trimmed_low:match("^volumen[%s_%-:%d]")
        or trimmed_low:match("^tomo[%s_%-:%d]")
        or trimmed_low:match("^tome[%s_%-:%d]")
        or trimmed_low:match("^ep%.?[%s_%-:%d]")
        or trimmed_low:match("^episodio[%s_%-:%d]")
        or trimmed_low:match("^episode[%s_%-:%d]")
        or trimmed_low:match("^v0*%d+")
        or trimmed_low:match("^t0*%d+")
        or trimmed_low:match("^c0*%d+")
        or trimmed_low:match("^#%d+")
    then
        return "", true, has_scanlator_prefix
    end

    -- Find earliest cut point where volume/chapter/tomo/cap/ep/part/range marker begins
    local cut = #untagged + 1
    local marker_patterns = {
        "[%s_%-%.]vol%.?[%s_%-%.]*%d",
        "[%s_%-%.]volume[%s_%-%.]*%d",
        "[%s_%-%.]volumen[%s_%-%.]*%d",
        "[%s_%-%.]tomo[%s_%-%.]*%d",
        "[%s_%-%.]tome[%s_%-%.]*%d",
        "[%s_%-%.]capitulo[%s_%-:%.,]*%d",
        "[%s_%-%.]chapter[%s_%-:%.,]*%d",
        "[%s_%-%.]chap%.?[%s_%-:%.,]*%d",
        "[%s_%-%.]ch%.?[%s_%-:%.,]*%d",
        "[%s_%-%.]cap%.?[%s_%-:%.,]*%d",
        "[%s_%-%.]episodio[%s_%-:%.,]*%d",
        "[%s_%-%.]episode[%s_%-:%.,]*%d",
        "[%s_%-%.]ep%.?[%s_%-:%.,]*%d",
        "[%s_%-%.]part%.?[%s_%-%.]*%d",
        "[%s_%-%.]parte[%s_%-%.]*%d",
        "[%s_%-%.]pt%.?[%s_%-%.]*%d",
        "[%s_%-%.]t%.?0*%d+%f[^%w]",
        "[%s_%-%.]v%.?0*%d+%f[^%w]",
        "[%s_%-%.]c0*%d+%f[^%w]",
        "[%s_%-%.]#%d+",
        "[%s_%-%.]%d+%s+de%s+%d+",
        "[%s_%-%.]%d+%s+of%s+%d+",
        "[%s_%-%.]%d+%s*%-%s*%d+$",
        "[%s_%-%.]extra%f[%A]",
        "[%s_%-%.]omake%f[%A]",
        "[%s_%-%.]special%f[%A]",
        "[%s_%-%.]especial%f[%A]",
        "[%s_%-%.]bonus%f[%A]",
        "[%s_%-%.]oneshot%f[%A]",
    }

    for _, pat in ipairs(marker_patterns) do
        local pos = low:find(pat)
        if pos and pos < cut then
            cut = pos
        end
    end

    local stripped_marker = (cut <= #untagged)
    local title = stripped_marker and untagged:sub(1, cut - 1) or untagged

    -- Only strip a trailing standalone issue number (e.g. "One Piece 04", "KXS-05", "One Piece - 01")
    -- when NO explicit vol/ch marker was already stripped (preserves "Mob Psycho 100" in "Mob Psycho 100 Vol. 01"!)
    if not stripped_marker then
        local t_trim = title:gsub("[%s_%-%.]+$", "")
        local prefix_before_num, trailing_num = t_trim:match("^(.-)[%s_%-%.]+0*(%d+%.?%d*)$")
        if prefix_before_num and #prefix_before_num >= 2 then
            local n = tonumber(trailing_num)
            if n and (n < 1900 or n > 2099) then
                title = prefix_before_num
            end
        end
    end

    -- Clean up dots/underscores/trailing dashes into readable spacing
    title = title:gsub("[_%./]+", " "):gsub("%s*%-%s*$", ""):gsub("^%s*%-+%s*", ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return title, (title == ""), has_scanlator_prefix
end

-- Normalize any title string into a canonical lowercase comparison key (`norm_key`) + spaceless key (`compact_key`).
function SeriesGrouper.normalizeTitle(raw)
    if type(raw) ~= "string" or raw == "" then
        return "", ""
    end
    local s = SeriesGrouper.stripTags(raw):lower()
    -- Remove apostrophes cleanly ("Ocean's" -> "oceans", "I'm" -> "im")
    s = s:gsub("'", "")
    -- Replace punctuation/separators with spaces
    s = s:gsub("[^a-z0-9]+", " ")
    local tokens = {}
    for tok in s:gmatch("%S+") do
        if not NOISE_TOKENS[tok] then
            tokens[#tokens + 1] = tok
        end
    end
    -- Fallback if every token was classified as noise (e.g. a manga literally named "Color")
    if #tokens == 0 then
        for tok in s:gmatch("%S+") do
            tokens[#tokens + 1] = tok
        end
    end
    local norm = table.concat(tokens, " ")
    local compact = table.concat(tokens, "")
    return norm, compact
end

-- Find the best non-generic series folder ancestor for a file path given its library root_dir.
-- Returns `folder_name, folder_path` or `nil, nil`.
function SeriesGrouper.findSeriesFolder(filepath, root_dir)
    local parent_dir, _ = PathUtil.splitPath(filepath)
    if parent_dir == "" or parent_dir == "/" then return nil, nil end

    local norm_root = root_dir and PathUtil.normalizePath(root_dir) or nil
    if norm_root and norm_root ~= "/" then norm_root = norm_root:gsub("/+$", "") end

    local cur = parent_dir
    for _ = 1, 3 do
        if cur == "" or cur == "/" then return nil, nil end
        if norm_root and cur == norm_root then return nil, nil end
        local gp, name = PathUtil.splitPath(cur)
        if name == "" then return nil, nil end
        if isVolumeSubfolder(name) then
            -- Walk up past "Vol. 01" / "Season 1" subfolder to the actual series folder
            cur = gp
        elseif isGenericFolder(name) then
            return nil, nil
        else
            return name, cur
        end
    end
    return nil, nil
end

-- Clean a raw folder/file title into a human-friendly display title (preserving original nice casing).
local function cleanDisplayTitle(raw)
    if type(raw) ~= "string" or raw == "" then return L10n.t("Untitled") end
    local s = raw:gsub("^%s+", ""):gsub("%s+$", "")
    -- Strip leading [Author/ScanGroup] tags only if something remains
    local without_tags = s:gsub("^%b[]%s*", ""):gsub("%s*%b[]$", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if without_tags ~= "" then s = without_tags end
    -- Replace Mihon colon-replacement "_" (e.g. "NANA TO KAORU_ BLACK LABEL" -> "NANA TO KAORU: BLACK LABEL",
    -- "ONIMAI_ I'm Now Your Sister!" -> "ONIMAI: I'm Now Your Sister!")
    s = s:gsub("_%s+", ": ")
    s = s:gsub("_", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return s ~= "" and s or raw
end

-- Score display title visual polish (prefers mixed-case like "Oshi no Ko" over "OSHI NO KO" or "genshiken").
local function scoreDisplayTitle(title, is_comicinfo)
    local score = is_comicinfo and 100 or 0
    local has_upper = title:find("[A-Z]") ~= nil
    local has_lower = title:find("[a-z]") ~= nil
    if has_upper and has_lower then
        score = score + 30
    elseif has_upper then
        score = score + 5
    else
        score = score + 10
    end
    -- Slight preference for spaces over smashed camel/concat ("Tayu Tayu" > "TayuTayu")
    if title:find(" ") then score = score + 4 end
    -- Penalize leftover brackets or underscores
    if title:find("[%[%]]") then score = score - 10 end
    if title:find("_") then score = score - 5 end
    return score
end

-- Bounded Levenshtein edit distance with early exit when distance > max_dist.
function SeriesGrouper.levenshtein(a, b, max_dist)
    if a == b then return 0 end
    local la, lb = #a, #b
    max_dist = max_dist or math.max(la, lb)
    if math.abs(la - lb) > max_dist then
        return max_dist + 1
    end
    if la == 0 then return lb end
    if lb == 0 then return la end

    local prev = {}
    local curr = {}
    for j = 0, lb do prev[j] = j end

    for i = 1, la do
        curr[0] = i
        local ai = a:byte(i)
        local row_min = i
        for j = 1, lb do
            local cost = (ai == b:byte(j)) and 0 or 1
            local del = prev[j] + 1
            local ins = curr[j - 1] + 1
            local sub = prev[j - 1] + cost
            local v = del < ins and del or ins
            if sub < v then v = sub end
            curr[j] = v
            if v < row_min then row_min = v end
        end
        if row_min > max_dist then
            return max_dist + 1
        end
        prev, curr = curr, prev
    end
    return prev[lb]
end

local function tokenizeForSimilarity(norm_key)
    local set = {}
    local list = {}
    local count = 0
    for tok in norm_key:gmatch("%S+") do
        if not set[tok] then
            set[tok] = true
            count = count + 1
            list[count] = tok
        end
    end
    return set, list, count
end

local function stripLeadingArticle(norm_key)
    local first, rest = norm_key:match("^(%S+)%s+(.+)$")
    if first and LEADING_ARTICLES[first] and #rest >= 4 then
        return rest
    end
    return norm_key
end

-- Check whether two normalized series keys should be clustered together.
-- Strictly blocks false sequel/spin-off merges (e.g. "nana to kaoru" vs "nana to kaoru black label").
function SeriesGrouper.shouldClusterKeys(key_a, key_b, same_parent_folder)
    if key_a == key_b then return true end
    if key_a == "" or key_b == "" then return false end

    local comp_a = key_a:gsub(" ", "")
    local comp_b = key_b:gsub(" ", "")
    if comp_a == comp_b then
        return true
    end

    -- Compare after stripping optional leading article ("the ", "el ", "la ")
    local core_a = stripLeadingArticle(key_a)
    local core_b = stripLeadingArticle(key_b)
    if core_a == core_b then
        return true
    end
    local ccore_a = core_a:gsub(" ", "")
    local ccore_b = core_b:gsub(" ", "")
    if ccore_a == ccore_b then
        return true
    end

    -- Too short for safe fuzzy edit matching
    local min_len = math.min(#ccore_a, #ccore_b)
    local max_len = math.max(#ccore_a, #ccore_b)
    if min_len < 5 then
        return false
    end

    -- Sequel / spin-off guard: if one key contains a sequel/numeral/subtitle guard token absent in the other, REJECT!
    local set_a, list_a, cnt_a = tokenizeForSimilarity(core_a)
    local set_b, list_b, cnt_b = tokenizeForSimilarity(core_b)
    for tok in pairs(set_a) do
        if not set_b[tok] and (SEQUEL_GUARD_TOKENS[tok] or tok:match("^%d+$")) then
            return false
        end
    end
    for tok in pairs(set_b) do
        if not set_a[tok] and (SEQUEL_GUARD_TOKENS[tok] or tok:match("^%d+$")) then
            return false
        end
    end

    -- Token Jaccard similarity
    local inter = 0
    for tok in pairs(set_a) do
        if set_b[tok] then inter = inter + 1 end
    end
    local union = cnt_a + cnt_b - inter
    local jaccard = union > 0 and (inter / union) or 0

    -- Reject if one title has extra subtitle words (e.g. "genshiken" vs "genshiken nidaime ...")
    local len_ratio = min_len / max_len
    if jaccard >= 0.85 and len_ratio >= 0.80 then
        return true
    end

    -- Same dedicated parent folder affinity (e.g. slightly differing filenames in the same series folder)
    if same_parent_folder and min_len >= 5 and len_ratio >= 0.70 then
        if ccore_a:sub(1, 5) == ccore_b:sub(1, 5) then
            return true
        end
    end

    -- Normalized Levenshtein for minor spelling/romanization typos (e.g. "sekitou elergy" vs "sekitou elegy")
    if len_ratio >= 0.82 then
        local max_d = max_len >= 12 and 2 or 1
        local dist = SeriesGrouper.levenshtein(ccore_a, ccore_b, max_d)
        if dist <= max_d then
            local sim = 1 - (dist / max_len)
            if sim >= 0.88 then
                return true
            end
        end
    end

    return false
end

-- Union-Find helpers for fast cluster merging over K unique keys
local function ufFind(parent, i)
    while parent[i] ~= i do
        parent[i] = parent[parent[i]]
        i = parent[i]
    end
    return i
end

local function ufUnion(parent, a, b)
    local ra, rb = ufFind(parent, a), ufFind(parent, b)
    if ra ~= rb then
        if ra < rb then parent[rb] = ra else parent[ra] = rb end
    end
end

local function isComplete(item)
    return item.status == "complete" or (tonumber(item.percent_finished) or 0) >= 0.98
end

-- Pick the chapter behind the "Continue reading" button:
--   1. the most recently opened chapter, when it is not finished
--   2. otherwise the next unfinished chapter after it
--   3. otherwise the first unfinished chapter anywhere, or chapter one when everything is read
function SeriesGrouper.pickContinueItem(items)
    local last_idx, last_open = nil, 0
    for idx, it in ipairs(items) do
        local opened = tonumber(it.last_open) or 0
        -- Same timestamp (synced devices): the furthest one wins
        if opened > 0 and opened >= last_open then
            last_idx, last_open = idx, opened
        end
    end
    if not last_idx then
        -- No dates at all: assume the furthest chapter touched is the last one opened
        for idx, it in ipairs(items) do
            if isComplete(it) or (tonumber(it.percent_finished) or 0) > 0 then last_idx = idx end
        end
    end

    if last_idx then
        local last = items[last_idx]
        if not isComplete(last) then return last end
        for idx = last_idx + 1, #items do
            local it = items[idx]
            local a, b = it.order or {}, last.order or {}
            -- The same chapter from another source or language is not the next one
            local same = a.chapter == b.chapter and a.volume == b.volume and (a.chapter or a.volume) ~= nil
                and a.is_extra == b.is_extra
            if not same and not isComplete(it) then return it end
        end
    end
    for _, it in ipairs(items) do
        if not isComplete(it) then return it end
    end
    return items[1]
end

-- Compute counters, status, dates and the Continue Reading target from `card.items` (already sorted).
-- Cheap enough to run on one card after closing a book, instead of regrouping the library.
function SeriesGrouper.finalizeSeriesCard(card)
    local total = #card.items
    local completed, reading, progress_sum = 0, 0, 0
    local max_last_open, max_mtime, volumes = 0, 0, 0
    for _, it in ipairs(card.items) do
        local pct = tonumber(it.percent_finished) or 0
        max_last_open = math.max(max_last_open, tonumber(it.last_open) or 0)
        max_mtime = math.max(max_mtime, tonumber(it.mtime) or 0)
        if it.order and it.order.volume and not it.order.chapter then volumes = volumes + 1 end
        if isComplete(it) then
            completed = completed + 1
            progress_sum = progress_sum + 1
        elseif it.status == "reading" or pct > 0 then
            reading = reading + 1
            progress_sum = progress_sum + pct
        end
    end

    local first = card.items[1]
    card.total_count = total
    card.completed_count = completed
    card.reading_count = reading
    card.unread_count = total - completed - reading
    card.all_volumes = total > 0 and volumes == total
    card.progress_ratio = total > 0 and (progress_sum / total) or 0
    if total > 0 and completed == total then
        card.status = "complete"
    elseif completed > 0 or reading > 0 then
        card.status = "reading"
    else
        card.status = "new"
    end
    card.last_open = max_last_open
    card.added_at = max_mtime
    card.continue_item = SeriesGrouper.pickContinueItem(card.items)
    card.primary_dir = first and first.path and (PathUtil.splitPath(first.path)) or nil
    card.root_dir = first and first.root_dir or nil
    card.representative_path = first and first.path or nil
    return card
end

-- Cluster an array of normalized manga file items into Series Cards.
-- Scales effortlessly to 40,000+ items: O(N) exact bucketing + indexed fuzzy merge over K unique buckets.
function SeriesGrouper.clusterSeries(manga_items, opts)
    opts = opts or {}
    local enable_fuzzy = opts.fuzzy_grouping ~= false

    -- Pass 1: Detect heterogeneous category/genre folders vs true single-series folders!
    -- If a folder has >= 3 distinct non-empty, non-scanlator filename stems that don't match the folder name,
    -- treat that folder as a category container (e.g. "/Manga/Seinen/") so files group by filename instead.
    local folder_stats = {}
    local pre = {}
    for idx, item in ipairs(manga_items) do
        local filename = item.filename
        if not filename or filename == "" then
            filename = select(2, PathUtil.splitPath(item.path or ""))
        end
        local fname_title, is_ch_only, has_scan_prefix = SeriesGrouper.extractFilenameSeriesStem(filename)
        local fname_norm, fname_comp = SeriesGrouper.normalizeTitle(fname_title)
        local sf_name, sf_path = SeriesGrouper.findSeriesFolder(item.path or "", item.root_dir)
        local sf_norm, sf_comp = "", ""
        if sf_name then
            sf_norm, sf_comp = SeriesGrouper.normalizeTitle(sf_name)
        end

        pre[idx] = {
            item = item,
            filename = filename,
            fname_title = fname_title,
            fname_norm = fname_norm,
            fname_comp = fname_comp,
            is_ch_only = is_ch_only,
            has_scan_prefix = has_scan_prefix,
            sf_name = sf_name,
            sf_path = sf_path,
            sf_norm = sf_norm,
            sf_comp = sf_comp,
        }

        if sf_path then
            local st = folder_stats[sf_path]
            if not st then
                st = {
                    total = 0,
                    ch_only_or_scan = 0,
                    matches_folder = 0,
                    distinct_stems = {},
                    distinct_count = 0,
                }
                folder_stats[sf_path] = st
            end
            st.total = st.total + 1
            if is_ch_only or has_scan_prefix then
                st.ch_only_or_scan = st.ch_only_or_scan + 1
            elseif fname_comp ~= "" then
                if fname_comp == sf_comp then
                    st.matches_folder = st.matches_folder + 1
                end
                if not st.distinct_stems[fname_comp] then
                    st.distinct_stems[fname_comp] = true
                    st.distinct_count = st.distinct_count + 1
                end
            end
        end
    end

    local is_category_folder = {}
    for sf_path, st in pairs(folder_stats) do
        -- Multi-series container folder if >= 2 distinct filename series, none match folder name,
        -- and majority of files aren't chapter-only/scanlator-prefixed.
        if st.distinct_count >= 2
            and st.matches_folder == 0
            and st.ch_only_or_scan < (st.total * 0.5)
        then
            is_category_folder[sf_path] = true
        end
    end

    -- Pass 2: Assign initial exact bucket key (by compact normalized key) — O(N)!
    local buckets = {}        -- array of bucket objects
    local comp_to_bucket = {} -- [compact_key] = bucket_index

    for idx = 1, #pre do
        local p = pre[idx]
        local item = p.item
        local ci = item.comicinfo

        local chosen_raw, chosen_norm, chosen_comp
        local from_comicinfo = false

        if type(ci) == "table" and type(ci.series) == "string" and ci.series ~= "" then
            chosen_raw = ci.series
            chosen_norm, chosen_comp = SeriesGrouper.normalizeTitle(ci.series)
            from_comicinfo = true
        elseif p.sf_path and not is_category_folder[p.sf_path] and p.sf_comp ~= "" then
            -- Dedicated series folder (e.g. Mihon/Komga/Manual/<Series>/...)
            chosen_raw = p.sf_name
            chosen_norm, chosen_comp = p.sf_norm, p.sf_comp
        elseif p.fname_comp ~= "" then
            chosen_raw = p.fname_title
            chosen_norm, chosen_comp = p.fname_norm, p.fname_comp
        elseif p.sf_comp ~= "" then
            chosen_raw = p.sf_name
            chosen_norm, chosen_comp = p.sf_norm, p.sf_comp
        else
            if p.sf_name and not is_category_folder[p.sf_path] then
                chosen_raw = p.sf_name
            else
                chosen_raw = p.fname_title ~= "" and p.fname_title or SeriesGrouper.stripExtension(p.filename)
            end
            chosen_norm, chosen_comp = SeriesGrouper.normalizeTitle(chosen_raw)
            if chosen_comp == "" then
                -- Titles without any Latin letter or digit (Japanese, Cyrillic...) are their own key
                chosen_norm = chosen_raw ~= "" and chosen_raw or "untitled"
                chosen_comp = chosen_norm
            end
        end

        local order = item.order or SeriesGrouper.extractOrderInfo(p.filename, ci)
        local disp = cleanDisplayTitle(chosen_raw)
        local disp_score = scoreDisplayTitle(disp, from_comicinfo)

        local b_idx = comp_to_bucket[chosen_comp]
        if not b_idx then
            b_idx = #buckets + 1
            comp_to_bucket[chosen_comp] = b_idx
            buckets[b_idx] = {
                norm_key = chosen_norm,
                compact_key = chosen_comp,
                display_title = disp,
                display_score = disp_score,
                parent_dirs = {},
                items = {},
            }
        else
            local b = buckets[b_idx]
            if disp_score > b.display_score then
                b.display_title = disp
                b.display_score = disp_score
            end
        end

        local b = buckets[b_idx]
        if p.sf_path and not is_category_folder[p.sf_path] then
            b.parent_dirs[p.sf_path] = true
        end
        local enriched = {
            path = item.path,
            filename = p.filename,
            ext = item.ext or PathUtil.extension(item.path or ""),
            size = item.size or 0,
            mtime = item.mtime or 0,
            root_dir = item.root_dir,
            kind = "manga",
            comicinfo = ci,
            author = ci and ci.writer or item.author,
            order = order,
            percent_finished = item.percent_finished or 0,
            status = item.status or "new",
            last_open = item.last_open or 0,
            pages = item.pages or 0,
        }
        b.items[#b.items + 1] = enriched
    end

    -- Pass 3: Indexed Fuzzy Clustering across the K unique buckets (fast even for 40,000+ files!)
    local num_buckets = #buckets
    local parent = {}
    for i = 1, num_buckets do parent[i] = i end

    if enable_fuzzy and num_buckets > 1 then
        -- Build lightweight blocking index (article-stripped 4-char prefix + significant tokens + shared folder)
        local blocks = {}
        local function addToBlock(block_key, b_idx)
            local list = blocks[block_key]
            if not list then
                blocks[block_key] = { b_idx }
            elseif #list < 64 then -- cap pathological mega-blocks to stay O(K)
                list[#list + 1] = b_idx
            end
        end

        for i = 1, num_buckets do
            local core = stripLeadingArticle(buckets[i].norm_key)
            local ccore = core:gsub(" ", "")
            if #ccore >= 4 then
                addToBlock("p:" .. ccore:sub(1, 4), i)
                -- Also add tail 4-char block so 1st-char typos still find each other!
                if #ccore >= 7 then
                    addToBlock("s:" .. ccore:sub(-4), i)
                end
            end
            for tok in core:gmatch("%S+") do
                if #tok >= 4 then
                    addToBlock("t:" .. tok, i)
                end
            end
            for dir_path in pairs(buckets[i].parent_dirs) do
                addToBlock("d:" .. dir_path, i)
            end
        end

        local checked_pairs = {}
        for _, list in pairs(blocks) do
            local n = #list
            if n > 1 then
                for a_pos = 1, n - 1 do
                    local ia = list[a_pos]
                    for b_pos = a_pos + 1, n do
                        local ib = list[b_pos]
                        local lo, hi = ia < ib and ia or ib, ia < ib and ib or ia
                        local pair_id = lo * 1000003 + hi
                        if not checked_pairs[pair_id] then
                            checked_pairs[pair_id] = true
                            if ufFind(parent, lo) ~= ufFind(parent, hi) then
                                local ba, bb = buckets[lo], buckets[hi]
                                local same_dir = false
                                for d in pairs(ba.parent_dirs) do
                                    if bb.parent_dirs[d] then
                                        same_dir = true
                                        break
                                    end
                                end
                                if SeriesGrouper.shouldClusterKeys(ba.norm_key, bb.norm_key, same_dir) then
                                    ufUnion(parent, lo, hi)
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- Pass 4: Merge Union-Find components into final sorted Series Cards
    local merged_map = {}
    local series_list = {}

    for i = 1, num_buckets do
        local root = ufFind(parent, i)
        local b = buckets[i]
        local card = merged_map[root]
        if not card then
            card = {
                type = "series",
                kind = "manga",
                id = "series_" .. PathUtil.hashKey(b.compact_key),
                series_key = b.norm_key,
                compact_key = b.compact_key,
                title = b.display_title,
                _title_score = b.display_score,
                format_badge = "MANGA",
                folders = {},
                items = {},
            }
            merged_map[root] = card
            series_list[#series_list + 1] = card
        else
            if b.display_score > card._title_score then
                card.title = b.display_title
                card._title_score = b.display_score
            end
        end

        for d in pairs(b.parent_dirs) do
            card.folders[d] = true
        end
        local dst = card.items
        for _, it in ipairs(b.items) do
            dst[#dst + 1] = it
            if not card.author and it.author then card.author = it.author end
        end
    end

    for _, card in ipairs(series_list) do
        table.sort(card.items, SeriesGrouper.compareChapters)
        SeriesGrouper.finalizeSeriesCard(card)
        card._title_score = nil
    end

    return series_list
end

-- Build a standalone Book Card (never falsely merged with other novels/books!).
function SeriesGrouper.buildBookCard(item)
    local filename = item.filename
    if not filename or filename == "" then
        filename = select(2, PathUtil.splitPath(item.path or ""))
    end
    local raw_title = item.title
    if type(raw_title) ~= "string" or raw_title == "" then
        raw_title = cleanDisplayTitle(SeriesGrouper.stripExtension(filename))
    end
    local ext = (item.ext or PathUtil.extension(item.path or "")):upper()
    if ext == "" then ext = "BOOK" end
    local pct = tonumber(item.percent_finished) or 0
    local st = item.status or "new"
    if st == "complete" or pct >= 0.98 then
        st = "complete"
        pct = 1.0
    elseif st == "reading" or pct > 0 then
        st = "reading"
    else
        st = "new"
        pct = 0
    end
    local dir = PathUtil.splitPath(item.path or "")
    return {
        type = "book",
        kind = "books",
        id = "book_" .. PathUtil.hashKey(item.path or filename),
        title = raw_title,
        path = item.path,
        filename = filename,
        author = item.author,
        root_dir = item.root_dir,
        primary_dir = dir,
        representative_path = item.path,
        format_badge = ext,
        total_count = 1,
        completed_count = (st == "complete") and 1 or 0,
        reading_count = (st == "reading") and 1 or 0,
        unread_count = (st == "new") and 1 or 0,
        progress_ratio = pct,
        status = st,
        last_open = tonumber(item.last_open) or 0,
        added_at = tonumber(item.mtime) or 0,
        size = tonumber(item.size) or 0,
    }
end

-- Normalize text for searching: no accents, case, punctuation or hyphens. Non-Latin scripts are kept.
function SeriesGrouper.normalizeSearch(str)
    if type(str) ~= "string" or str == "" then return "" end
    local s = SeriesGrouper.foldDiacritics(str):lower()
    s = s:gsub("'", ""):gsub("[^a-z0-9\128-\255]+", " "):gsub("^ ", ""):gsub(" $", "")
    return s
end

-- Immediate folder name worth searching, or nil for library roots and generic containers.
local function searchableFolder(dir, root_dir)
    if not dir or dir == "" or dir == root_dir then return nil end
    local name = SeriesGrouper.normalizeSearch(select(2, PathUtil.splitPath(dir)))
    if name == "" or SEARCH_IGNORED_FOLDERS[name] then return nil end
    return name
end

local function addTo(set, list, text)
    if text and text ~= "" and not set[text] then
        set[text] = true
        list[#list + 1] = text
    end
end

-- Title, series, author and folder names of a card. Cached on the card.
local function mainHaystack(card)
    if not card._search_main then
        local set, list = {}, {}
        addTo(set, list, SeriesGrouper.normalizeSearch(card.title))
        addTo(set, list, SeriesGrouper.normalizeSearch(card.author))
        for _, it in ipairs(card.items or { card }) do
            addTo(set, list, searchableFolder((PathUtil.splitPath(it.path or "")), it.root_dir))
        end
        card._search_main = "\n" .. table.concat(list, "\n")
        card._search_main_compact = card._search_main:gsub(" ", "")
    end
    return card._search_main, card._search_main_compact
end

-- Filenames and chapter titles. Only built when the main haystack is not enough.
local function fileHaystack(card)
    if not card._search_files then
        local set, list = {}, {}
        for _, it in ipairs(card.items or { card }) do
            addTo(set, list, SeriesGrouper.normalizeSearch(SeriesGrouper.stripExtension(it.filename or "")))
            addTo(set, list, it.comicinfo and SeriesGrouper.normalizeSearch(it.comicinfo.title))
        end
        card._search_files = table.concat(list, "\n")
    end
    return card._search_files
end

-- Split a query into normalized words.
function SeriesGrouper.searchWords(query)
    local words = {}
    for word in SeriesGrouper.normalizeSearch(query):gmatch("%S+") do words[#words + 1] = word end
    return words
end

-- True when ALL words appear somewhere in the card (title, series, author, folder or filenames).
function SeriesGrouper.cardMatches(card, words)
    local main, compact = mainHaystack(card)
    for _, word in ipairs(words) do
        if not main:find(word, 1, true)
            -- "spiderman" also finds "Spider-Man"
            and not (#word >= 5 and compact:find(word, 1, true))
            and not fileHaystack(card):find(word, 1, true)
        then
            return false
        end
    end
    return true
end

-- Group a mixed list of indexed file records (both manga and books) into unified Library Cards.
function SeriesGrouper.group(files_list, opts)
    local manga_items = {}
    local book_cards = {}
    for _, f in ipairs(files_list or {}) do
        if f.kind == "manga" then
            manga_items[#manga_items + 1] = f
        else
            book_cards[#book_cards + 1] = SeriesGrouper.buildBookCard(f)
        end
    end
    local series_cards = SeriesGrouper.clusterSeries(manga_items, opts)
    local all_cards = {}
    for i = 1, #series_cards do
        all_cards[#all_cards + 1] = series_cards[i]
    end
    for i = 1, #book_cards do
        all_cards[#all_cards + 1] = book_cards[i]
    end
    return all_cards, series_cards, book_cards
end

return SeriesGrouper
