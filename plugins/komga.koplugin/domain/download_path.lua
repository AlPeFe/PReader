-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Library/Series Download Path Builder & Containment Guard
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local PathUtil = require("common/pathutil")
local ChapterName = require("domain/chapter_name")
local NameTemplate = require("domain/name_template")

local DownloadPath = {}

local function normalizeExt(ext)
    if type(ext) ~= "string" or ext == "" then return ".cbz" end
    local clean = ext:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if clean:sub(1, 1) ~= "." then clean = "." .. clean end
    if not clean:match("^%.[a-z0-9]+$") then return ".cbz" end
    return clean
end

-- Build the target directory for a series under `root`.
-- opts: { flat = bool, use_library_subfolder = bool, library_name = string|nil }
-- Guarantees canonical containment inside `root`.
function DownloadPath.dirFor(root, series_title, opts)
    opts = opts or {}
    if type(root) ~= "string" or root == "" then
        return nil, "download root not configured"
    end
    local clean_root, err = PathUtil.canonicalize(root)
    if not clean_root then
        return nil, err
    end
    if opts.flat then
        return clean_root
    end
    local segs = {}
    if opts.use_library_subfolder and type(opts.library_name) == "string" and opts.library_name ~= "" then
        segs[#segs + 1] = PathUtil.sanitizeComponent(opts.library_name)
    end
    if opts.use_series_subfolder ~= false then
        segs[#segs + 1] = PathUtil.sanitizeComponent(series_title)
    end
    if #segs == 0 then
        return clean_root
    end
    return PathUtil.safeJoin(clean_root, unpack(segs))
end

-- Build the full validated file path for a chapter book.
-- naming: { template = string|nil, flat = bool, use_library_subfolder = bool, use_series_subfolder = bool,
--           library_name = string|nil, title = string|nil, extension = string|nil }
function DownloadPath.forBook(root, series_title, sort, suffix, naming)
    naming = naming or {}
    local dir, dir_err = DownloadPath.dirFor(root, series_title, naming)
    if not dir then
        return nil, dir_err
    end

    local ext = normalizeExt(naming.extension)
    local suffix_str = ""
    if type(suffix) == "string" and suffix ~= "" then
        suffix_str = "-" .. PathUtil.sanitizeComponent(suffix, 40)
    end

    local max_stem_bytes = PathUtil.MAX_COMPONENT_BYTES - #suffix_str - #ext
    if max_stem_bytes < 16 then max_stem_bytes = 16 end

    local num = ChapterName.numberFor(sort)
    local stem
    if type(naming.template) == "string" and naming.template ~= "" then
        stem = NameTemplate.render(naming.template, {
            series = series_title or "",
            title = naming.title or "",
            number = num,
        }, max_stem_bytes)
    else
        stem = PathUtil.sanitizeComponent(num, max_stem_bytes)
    end

    local filename = stem .. suffix_str .. ext
    local dest, err = PathUtil.safeJoin(root, unpack((function()
        local rel = dir:sub(#PathUtil.canonicalize(root):gsub("/+$", "") + 1)
        local parts = {}
        for seg in rel:gmatch("[^/]+") do
            parts[#parts + 1] = seg
        end
        parts[#parts + 1] = filename
        return parts
    end)()))
    if not dest then
        return nil, err
    end
    local ok, canonical_or_err = PathUtil.isWithinBaseDir(root, dest)
    if not ok then
        return nil, canonical_or_err
    end
    return canonical_or_err, dir, filename
end

return DownloadPath
