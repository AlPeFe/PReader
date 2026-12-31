-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Incremental High-Scale Index & Sandboxed Persistence
-- Persists in <settingsDir>/preader_library_index.lua via strictly sandboxed
-- loadfile(path, "t", {}) + setfenv + bytecode ESC (\27) guard (ZERO dofile!).
-- Reads local KOReader .sdr reading progress strictly via DocSettings.

local PathUtil = require("lib_common/pathutil")
local Settings = require("lib_common/settings")
local ComicInfo = require("lib_domain/comicinfo")
local SeriesGrouper = require("lib_domain/series_grouper")

local LibraryIndex = {}
LibraryIndex.__index = LibraryIndex

local CURRENT_VERSION = 1
local MAX_SCAN_DEPTH = 16

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

local function tryDocSettings()
    local ok, ds = pcall(require, "docsettings")
    if ok and ds then return ds end
    return nil
end

local function emptyState()
    return {
        version = CURRENT_VERSION,
        last_scan_at = 0,
        files = {}, -- [path] = { path, filename, ext, size, mtime, root_dir, folder_kind, kind, comicinfo, percent_finished, status, last_open, pages, sdr_mtime }
    }
end

-- Safe deterministic Lua table serializer (primitives & plain tables only).
local function serialize(val, indent)
    indent = indent or ""
    local t = type(val)
    if t == "string" then
        return string.format("%q", val)
    elseif t == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            return "0"
        end
        return tostring(val)
    elseif t == "boolean" then
        return val and "true" or "false"
    elseif t == "table" then
        local parts = { "{\n" }
        local next_indent = indent .. "  "
        local keys = {}
        for k in pairs(val) do
            if type(k) == "string" or type(k) == "number" then
                keys[#keys + 1] = k
            end
        end
        table.sort(keys, function(a, b)
            local ta, tb = type(a), type(b)
            if ta ~= tb then return ta < tb end
            return a < b
        end)
        for _, k in ipairs(keys) do
            local v_str = serialize(val[k], next_indent)
            if v_str then
                local k_str = (type(k) == "string") and string.format("[%q]", k) or ("[" .. tostring(k) .. "]")
                parts[#parts + 1] = next_indent .. k_str .. " = " .. v_str .. ",\n"
            end
        end
        parts[#parts + 1] = indent .. "}"
        return table.concat(parts)
    end
    return nil
end

-- Strictly sandboxed table loader: text chunks ONLY ("t"), empty environment ({}),
-- LuaJIT setfenv guard, and binary bytecode (\27) rejection. ZERO dofile!
function LibraryIndex.safeLoadTable(path)
    if type(path) ~= "string" or path == "" then
        return nil, "invalid path"
    end
    local f = io.open(path, "rb")
    if not f then
        return nil, "not found"
    end
    local magic = f:read(1)
    f:close()
    if magic == "\27" then
        return nil, "binary bytecode chunks rejected"
    end
    local sandbox = {}
    local fn, err = loadfile(path, "t", sandbox)
    if not fn then
        return nil, err
    end
    if setfenv then
        setfenv(fn, sandbox)
    end
    local ok, data = pcall(fn)
    if not ok or type(data) ~= "table" then
        return nil, ok and "not a table" or tostring(data)
    end
    return data
end

function LibraryIndex.open(opts)
    opts = opts or {}
    local path = opts.path
    if not path then
        local ok_ds, DataStorage = pcall(require, "datastorage")
        if ok_ds and DataStorage and DataStorage.getSettingsDir then
            path = DataStorage:getSettingsDir() .. "/preader_library_index.lua"
        end
    end

    local self = setmetatable({
        path = path,
        data = emptyState(),
        doc_settings = opts.doc_settings, -- optional injected DocSettings provider for tests
        cards = nil,
        series_cards = nil,
        book_cards = nil,
        dirty = false,
        catalog_dirty = true,
    }, LibraryIndex)

    self:load()
    return self
end

function LibraryIndex:load()
    local loaded, err = self.path and LibraryIndex.safeLoadTable(self.path) or nil
    local base = emptyState()
    if type(loaded) == "table" then
        base.last_scan_at = tonumber(loaded.last_scan_at) or 0
        if type(loaded.files) == "table" then
            base.files = loaded.files
        end
    end
    self.data = base
    self.dirty = false
    self.catalog_dirty = true
    return self.data, err
end

function LibraryIndex:flush()
    if not self.path then return true end
    local dir = PathUtil.splitPath(self.path)
    if dir ~= "" then
        PathUtil.ensureDir(dir)
    end
    local tmp = self.path .. ".tmp"
    local fh, err = io.open(tmp, "wb")
    if not fh then
        return false, err
    end
    local serialized = "return " .. serialize(self.data) .. "\n"
    local ok_w, w_err = fh:write(serialized)
    fh:flush()
    fh:close()
    if not ok_w then
        os.remove(tmp)
        return false, w_err
    end
    local ok_rn, rn_err = os.rename(tmp, self.path)
    if not ok_rn then
        os.remove(tmp)
        return false, rn_err
    end
    self.dirty = false
    return true
end

-- Safely read local KOReader .sdr reading progress strictly via DocSettings (NEVER raw loadfile!).
function LibraryIndex:readDocProgress(filepath, prev_record)
    local ds = self.doc_settings or tryDocSettings()
    if not ds then
        return prev_record and prev_record.percent_finished or 0,
            prev_record and prev_record.status or "new",
            prev_record and prev_record.last_open or 0,
            prev_record and prev_record.pages or 0,
            prev_record and prev_record.sdr_mtime or 0
    end

    local has_sidecar = false
    if type(ds.hasSidecarFile) == "function" then
        local ok_has, res = pcall(ds.hasSidecarFile, ds, filepath)
        has_sidecar = ok_has and res == true
    end
    if not has_sidecar then
        return 0, "new", 0, 0, 0
    end

    -- Fast skip if sidecar mtime is unchanged
    local lfs = tryLfs()
    local sdr_mtime = 0
    if lfs and type(ds.findSidecarFile) == "function" then
        local ok_find, sc_path = pcall(ds.findSidecarFile, ds, filepath)
        if ok_find and type(sc_path) == "string" and sc_path ~= "" then
            sdr_mtime = lfs.attributes(sc_path, "modification") or 0
            if prev_record and sdr_mtime > 0 and prev_record.sdr_mtime == sdr_mtime then
                return prev_record.percent_finished or 0,
                    prev_record.status or "new",
                    prev_record.last_open or sdr_mtime,
                    prev_record.pages or 0,
                    sdr_mtime
            end
        end
    end

    local ok_open, settings = pcall(ds.open, ds, filepath)
    if not ok_open or type(settings) ~= "table" then
        return 0, "new", 0, 0, 0
    end

    local function readField(key)
        if type(settings.readSetting) == "function" then
            local ok_r, v = pcall(settings.readSetting, settings, key)
            if ok_r then return v end
        elseif type(settings.data) == "table" then
            return settings.data[key]
        end
        return nil
    end

    local pct = tonumber(readField("percent_finished")) or 0
    if pct < 0 then pct = 0 elseif pct > 1 then pct = 1 end
    local pages = tonumber(readField("doc_pages")) or 0
    local summary = readField("summary")
    local raw_status = (type(summary) == "table" and type(summary.status) == "string") and summary.status:lower() or ""
    local modified_str = type(summary) == "table" and summary.modified or nil
    local last_open = tonumber(readField("last_open")) or sdr_mtime or 0

    if last_open == 0 and type(modified_str) == "string" then
        local y, mo, d = modified_str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
        if y then
            local ok_t, ts = pcall(os.time, { year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = 12 })
            if ok_t and type(ts) == "number" then last_open = ts end
        end
    end

    local status
    if raw_status == "complete" or pct >= 0.98 then
        status = "complete"
        pct = 1.0
    elseif raw_status == "reading" or pct > 0 then
        status = "reading"
    else
        status = "new"
    end

    return pct, status, last_open, pages, sdr_mtime
end

-- Refresh reading progress for a single already-indexed file (e.g. right after closing a book).
function LibraryIndex:refreshFileProgress(filepath)
    local rec = self.data.files[filepath]
    if not rec then return false end
    local pct, st, last_open, pages, sdr_mtime = self:readDocProgress(filepath, nil)
    rec.percent_finished = pct
    rec.status = st
    rec.last_open = last_open
    rec.pages = pages
    rec.sdr_mtime = sdr_mtime
    self.dirty = true
    self.catalog_dirty = true
    return true
end

local function shouldSkipEntry(name, scan_hidden)
    if name == "." or name == ".." then return true end
    -- Always skip KOReader sidecars, Syncthing internals, Kobo system dirs, and Mihon incomplete _tmp dirs
    if name:sub(-4) == ".sdr" or name:sub(-4) == "_tmp" then return true end
    if not scan_hidden and name:sub(1, 1) == "." then return true end
    if name == "__MACOSX" or name == "$RECYCLE.BIN" or name == "System Volume Information" then
        return true
    end
    return false
end

-- Incrementally scan all configured folders keyed by (path, mtime, size).
-- Unchanged files are skipped in O(1); deleted files are pruned; returns detailed scan stats.
function LibraryIndex:scanFolders(folders, opts)
    opts = opts or {}
    local lfs = opts.lfs or tryLfs()
    if not lfs then
        return { error = "lfs unavailable", total = 0, added = 0, updated = 0, skipped = 0, pruned = 0 }
    end

    local parse_comicinfo = opts.parse_comicinfo ~= false
    local scan_hidden = opts.scan_hidden == true
    local on_progress = opts.on_progress

    local start_clock = os.clock()
    local existing_files = self.data.files
    local seen_paths = {}
    local visited_dirs = {}

    local stats = {
        total = 0,
        added = 0,
        updated = 0,
        skipped = 0,
        pruned = 0,
        elapsed = 0,
    }

    local function walk(dir_path, root_dir, folder_kind, depth)
        if depth > MAX_SCAN_DEPTH then return end
        local canon = PathUtil.canonicalize(dir_path) or dir_path
        if visited_dirs[canon] then return end
        visited_dirs[canon] = true

        local ok_iter, iter, dir_obj = pcall(lfs.dir, dir_path)
        if not ok_iter then return end

        local subdirs = {}
        for name in iter, dir_obj do
            if not shouldSkipEntry(name, scan_hidden) then
                local full = (dir_path == "/") and ("/" .. name) or (dir_path .. "/" .. name)
                local attr = lfs.attributes(full)
                if attr then
                    if attr.mode == "directory" then
                        subdirs[#subdirs + 1] = full
                    elseif attr.mode == "file" then
                        local ext = PathUtil.extension(name)
                        local kind = Settings.classifyExtension(ext, folder_kind)
                        if kind then
                            seen_paths[full] = true
                            stats.total = stats.total + 1

                            local mtime = tonumber(attr.modification) or 0
                            local size = tonumber(attr.size) or 0
                            local prev = existing_files[full]

                            if prev
                                and prev.mtime == mtime
                                and prev.size == size
                                and prev.folder_kind == folder_kind
                                and prev.root_dir == root_dir
                            then
                                -- Unchanged file: O(1) skip! Still check lightweight .sdr progress.
                                local pct, st, last_open, pages, sdr_mtime = self:readDocProgress(full, prev)
                                if pct ~= prev.percent_finished or st ~= prev.status or last_open ~= prev.last_open or sdr_mtime ~= prev.sdr_mtime then
                                    prev.percent_finished = pct
                                    prev.status = st
                                    prev.last_open = last_open
                                    prev.pages = pages
                                    prev.sdr_mtime = sdr_mtime
                                    self.dirty = true
                                end
                                stats.skipped = stats.skipped + 1
                            else
                                local ci = nil
                                if parse_comicinfo and kind == "manga" and ext == "cbz" then
                                    ci = ComicInfo.readFromCbz(full)
                                end
                                local pct, st, last_open, pages, sdr_mtime = self:readDocProgress(full, nil)
                                existing_files[full] = {
                                    path = full,
                                    filename = name,
                                    ext = ext,
                                    size = size,
                                    mtime = mtime,
                                    root_dir = root_dir,
                                    folder_kind = folder_kind,
                                    kind = kind,
                                    comicinfo = ci,
                                    percent_finished = pct,
                                    status = st,
                                    last_open = last_open,
                                    pages = pages,
                                    sdr_mtime = sdr_mtime,
                                }
                                if prev then
                                    stats.updated = stats.updated + 1
                                else
                                    stats.added = stats.added + 1
                                end
                                self.dirty = true
                            end

                            if on_progress and (stats.total % 250 == 0) then
                                pcall(on_progress, stats.total)
                            end
                        end
                    end
                end
            end
        end

        for i = 1, #subdirs do
            walk(subdirs[i], root_dir, folder_kind, depth + 1)
        end
    end

    for _, folder in ipairs(folders or {}) do
        if type(folder) == "table" and type(folder.path) == "string" and folder.path ~= "" then
            local norm_root = PathUtil.normalizePath(folder.path)
            if norm_root then
                if norm_root ~= "/" then norm_root = norm_root:gsub("/+$", "") end
                local attr = lfs.attributes(norm_root)
                if attr and attr.mode == "directory" then
                    walk(norm_root, norm_root, folder.kind or "auto", 0)
                end
            end
        end
    end

    -- Prune deleted / removed-folder entries
    local to_delete = {}
    for p in pairs(existing_files) do
        if not seen_paths[p] then
            to_delete[#to_delete + 1] = p
        end
    end
    for i = 1, #to_delete do
        existing_files[to_delete[i]] = nil
        stats.pruned = stats.pruned + 1
        self.dirty = true
    end

    self.data.last_scan_at = os.time()
    self.catalog_dirty = true
    if self.dirty or stats.pruned > 0 then
        self:flush()
    end

    stats.elapsed = os.clock() - start_clock
    return stats
end

-- Build (or return cached) unified Cards list (Series Cards + Book Cards).
function LibraryIndex:getCatalog(opts)
    opts = opts or {}
    if not self.catalog_dirty and self.cards and not opts.force then
        return self.cards, self.series_cards, self.book_cards
    end
    local files_list = {}
    for _, rec in pairs(self.data.files) do
        files_list[#files_list + 1] = rec
    end
    local all_cards, series_cards, book_cards = SeriesGrouper.group(files_list, {
        fuzzy_grouping = opts.fuzzy_grouping ~= false,
    })
    self.cards = all_cards
    self.series_cards = series_cards
    self.book_cards = book_cards
    self.catalog_dirty = false
    return all_cards, series_cards, book_cards
end

-- Filter and sort cards for the Visual Cover Library UI.
-- tab: "all" | "books" | "manga" | "reading" | "unread" | "completed"
-- sort_by: "recent" | "title" | "progress" | "added"
function LibraryIndex:queryCards(opts)
    opts = opts or {}
    local all_cards = self:getCatalog({ fuzzy_grouping = opts.fuzzy_grouping })
    local tab = opts.tab or "all"
    local sort_by = opts.sort_by or "recent"
    local query = type(opts.search) == "string" and SeriesGrouper.foldDiacritics(opts.search):lower():gsub("^%s+", ""):gsub("%s+$", "") or ""

    local out = {}
    for i = 1, #all_cards do
        local c = all_cards[i]
        local match_tab = (tab == "all")
            or (tab == "books" and c.kind == "books")
            or (tab == "manga" and c.kind == "manga")
            or (tab == "reading" and c.status == "reading")
            or (tab == "unread" and (c.status == "new" or (c.unread_count or 0) > 0))
            or (tab == "completed" and c.status == "complete")

        if match_tab then
            local match_search = true
            if query ~= "" then
                local hay = SeriesGrouper.foldDiacritics((c.title or "") .. " " .. (c.primary_dir or "")):lower()
                match_search = hay:find(query, 1, true) ~= nil
            end
            if match_search then
                out[#out + 1] = c
            end
        end
    end

    table.sort(out, function(a, b)
        if sort_by == "title" then
            local ta = SeriesGrouper.foldDiacritics(a.title or ""):lower()
            local tb = SeriesGrouper.foldDiacritics(b.title or ""):lower()
            if ta ~= tb then return ta < tb end
        elseif sort_by == "progress" then
            local pa, pb = a.progress_ratio or 0, b.progress_ratio or 0
            if pa ~= pb then return pa > pb end
        elseif sort_by == "added" then
            local aa, ab = a.added_at or 0, b.added_at or 0
            if aa ~= ab then return aa > ab end
        else -- "recent"
            local la, lb = a.last_open or 0, b.last_open or 0
            if la ~= lb then return la > lb end
            local aa, ab = a.added_at or 0, b.added_at or 0
            if aa ~= ab then return aa > ab end
        end
        return (a.title or ""):lower() < (b.title or ""):lower()
    end)

    return out
end

function LibraryIndex:getFileCount()
    local n = 0
    for _ in pairs(self.data.files) do n = n + 1 end
    return n
end

return LibraryIndex
