-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Incremental High-Scale Index
-- Holds one record per file, loaded on first use from IndexStore (SQLite, or line-delimited text).
-- Reads local KOReader .sdr reading progress strictly via DocSettings.

local PathUtil = require("lib_common/pathutil")
local Settings = require("lib_common/settings")
local ComicInfo = require("lib_domain/comicinfo")
local SeriesGrouper = require("lib_domain/series_grouper")
local IndexStore = require("lib_storage/index_store")

local LibraryIndex = {}
LibraryIndex.__index = LibraryIndex

local MAX_SCAN_DEPTH = 16
local LEGACY_INDEX_NAME = "preader_library_index.lua"

-- Titles that authoring tools leave in EPUB metadata: the filename says more
local PLACEHOLDER_TITLES = {
    ["unknown"] = true, ["untitled"] = true, ["desconocido"] = true, ["sin titulo"] = true, ["title"] = true,
}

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

-- Strictly sandboxed table loader: text chunks ONLY ("t"), empty environment ({}),
-- LuaJIT setfenv guard, and binary bytecode (\27) rejection. ZERO dofile!
-- Only used to import the index written by older versions.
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

-- opts: path, backend ("sqlite" | "text"), legacy_path, doc_settings (injected provider for tests)
function LibraryIndex.open(opts)
    opts = opts or {}
    local base_path, legacy_path = nil, opts.legacy_path
    if not opts.path then
        local ok_ds, DataStorage = pcall(require, "datastorage")
        if ok_ds and DataStorage and DataStorage.getSettingsDir then
            base_path = DataStorage:getSettingsDir() .. "/preader_library_index"
            legacy_path = legacy_path or (DataStorage:getSettingsDir() .. "/" .. LEGACY_INDEX_NAME)
        end
    end
    local store, err = IndexStore.open({ path = opts.path, base_path = base_path, backend = opts.backend })
    if not store then IndexStore.warn("the index will not be saved:", err) end
    return setmetatable({
        store = store,
        path = store and store.path or nil,
        legacy_path = legacy_path,
        doc_settings = opts.doc_settings,
        data = nil,            -- { last_scan_at, files = { [path] = record } }, see ensureLoaded()
        catalog_dirty = true,
        _changed = {},         -- paths to write on the next flush
        _deleted = {},
        _full = false,         -- rewrite everything on the next flush
    }, LibraryIndex)
end

function LibraryIndex:_importLegacy()
    if not self.legacy_path then return nil end
    local loaded, err = LibraryIndex.safeLoadTable(self.legacy_path)
    if not loaded then
        if err ~= "not found" then
            IndexStore.warn("cannot import", self.legacy_path, err)
            os.remove(self.legacy_path) -- unreadable for good: the next scan rebuilds everything
        end
        return nil
    end
    local files = {}
    for path, rec in pairs(type(loaded.files) == "table" and loaded.files or {}) do
        if type(path) == "string" and type(rec) == "table" and rec.path == path then
            files[path] = rec
        end
    end
    self._full = true
    return { last_scan_at = tonumber(loaded.last_scan_at) or 0, files = files }
end

-- Load the records if they are not in memory yet. Returns the data and the load error, if any.
function LibraryIndex:ensureLoaded()
    if self.data then return self.data end
    local data, err
    if self.store then data, err = self.store:load() end
    self.data = data or self:_importLegacy() or { last_scan_at = 0, files = {} }
    self.catalog_dirty = true
    return self.data, err
end

-- Forget pending changes and read the index again.
function LibraryIndex:load()
    self.data = nil
    self._changed, self._deleted, self._full = {}, {}, false
    return self:ensureLoaded()
end

-- Drop everything from memory (the reader needs it more). Loaded again on next use.
function LibraryIndex:release()
    if not self.data or not self:flush() then return false end
    self.data = nil
    self.cards, self.series_cards, self.book_cards = nil, nil, nil
    self.catalog_dirty = true
    return true
end

function LibraryIndex:isDirty()
    return self._full or next(self._changed) ~= nil or next(self._deleted) ~= nil
end

function LibraryIndex:_touch(path)
    self._changed[path] = true
    self._deleted[path] = nil
end

function LibraryIndex:putRecord(rec)
    self:ensureLoaded().files[rec.path] = rec
    self:_touch(rec.path)
    self.catalog_dirty = true
end

function LibraryIndex:removeRecord(path)
    self:ensureLoaded().files[path] = nil
    self._changed[path] = nil
    self._deleted[path] = true
    self.catalog_dirty = true
end

-- One record. Does not load the whole index when only that one is needed.
function LibraryIndex:getRecord(path)
    if self.data then return self.data.files[path] end
    if self.store and self.store.loadOne then return self.store:loadOne(path) end
    return self:ensureLoaded().files[path]
end

function LibraryIndex:flush()
    if not self.store or not self.data then return true end
    local ok, err = self.store:save(self.data, {
        full = self._full, changed = self._changed, deleted = self._deleted,
    })
    if not ok then return false, err end
    if self._full and self.legacy_path then os.remove(self.legacy_path) end
    self._changed, self._deleted, self._full = {}, {}, false
    return true
end

-- Reading state from a raw percentage and KOReader's summary status.
local function normalizeProgress(pct, raw_status)
    pct = math.max(0, math.min(1, tonumber(pct) or 0))
    raw_status = type(raw_status) == "string" and raw_status:lower() or ""
    if raw_status == "complete" or pct >= 0.98 then
        return 1.0, "complete"
    elseif raw_status == "reading" or pct > 0 then
        return pct, "reading"
    end
    return pct, "new"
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

    -- findSidecarFile probes every sidecar location, so do not look twice (hasSidecarFile does the same)
    local lfs = tryLfs()
    local sdr_mtime = 0
    if lfs and type(ds.findSidecarFile) == "function" then
        local ok_find, sc_path = pcall(ds.findSidecarFile, ds, filepath)
        if not ok_find or type(sc_path) ~= "string" or sc_path == "" then
            return 0, "new", 0, 0, 0
        end
        sdr_mtime = lfs.attributes(sc_path, "modification") or 0
        -- Fast skip if sidecar mtime is unchanged
        if prev_record and sdr_mtime > 0 and prev_record.sdr_mtime == sdr_mtime then
            return prev_record.percent_finished or 0,
                prev_record.status or "new",
                prev_record.last_open or sdr_mtime,
                prev_record.pages or 0,
                sdr_mtime
        end
    else
        local ok_has, res = pcall(ds.hasSidecarFile, ds, filepath)
        if not ok_has or res ~= true then return 0, "new", 0, 0, 0 end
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

    local pages = tonumber(readField("doc_pages")) or 0
    local summary = readField("summary")
    local modified_str = type(summary) == "table" and summary.modified or nil
    local last_open = tonumber(readField("last_open")) or sdr_mtime or 0

    if last_open == 0 and type(modified_str) == "string" then
        local y, mo, d = modified_str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
        if y then
            local ok_t, ts = pcall(os.time, { year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = 12 })
            if ok_t and type(ts) == "number" then last_open = ts end
        end
    end

    local pct, status = normalizeProgress(readField("percent_finished"), type(summary) == "table" and summary.status)
    return pct, status, last_open, pages, sdr_mtime
end

-- Bring the already built cards up to date with one record, without regrouping the library.
function LibraryIndex:_updateCard(rec)
    if self.catalog_dirty or not self.cards then return end
    for _, card in ipairs(self.cards) do
        if card.type == "series" then
            for _, it in ipairs(card.items) do
                if it.path == rec.path then
                    it.percent_finished, it.status = rec.percent_finished, rec.status
                    it.last_open, it.pages = rec.last_open, rec.pages
                    SeriesGrouper.finalizeSeriesCard(card)
                    return
                end
            end
        elseif card.path == rec.path then
            for k, v in pairs(SeriesGrouper.buildBookCard(rec)) do card[k] = v end
            return
        end
    end
end

-- Refresh the reading progress of one indexed file.
-- live: { percent, status, pages } straight from the reader. While a book is closing its .sdr has not
-- been written yet, so reading it back would give the state of the previous session.
function LibraryIndex:refreshFileProgress(filepath, live)
    -- After closing a book opened elsewhere the index is not in memory: do not load it for one file
    local detached = not self.data and self.store and self.store.loadOne ~= nil
    local rec = self:getRecord(filepath)
    if not rec then return false end
    local pct, st, last_open, pages, sdr_mtime
    if live then
        pct, st = normalizeProgress(live.percent, live.status)
        -- sdr_mtime 0: the next scan reads the .sdr written after this
        last_open, pages, sdr_mtime = os.time(), tonumber(live.pages) or rec.pages, 0
    else
        pct, st, last_open, pages, sdr_mtime = self:readDocProgress(filepath, rec)
    end
    if pct == rec.percent_finished and st == rec.status and last_open == rec.last_open
        and sdr_mtime == rec.sdr_mtime then
        return true
    end
    rec.percent_finished = pct
    rec.status = st
    rec.last_open = last_open
    rec.pages = pages
    rec.sdr_mtime = sdr_mtime
    if detached then
        return self.store:save({ files = { [filepath] = rec } }, { changed = { [filepath] = true }, deleted = {} })
    end
    self:_touch(filepath)
    self:_updateCard(rec)
    return true
end

-- Title, author and ComicInfo of a file, straight from its archive.
local function readMetadata(rec, parse_comicinfo)
    rec.comicinfo, rec.title, rec.author = nil, nil, nil
    if rec.ext == "cbz" and rec.kind == "manga" and parse_comicinfo then
        rec.comicinfo = ComicInfo.readFromCbz(rec.path)
    elseif rec.ext == "epub" then
        local ok, opf = pcall(ComicInfo.readEpubPackage, rec.path)
        if ok and opf then
            rec.author = opf.author
            if opf.title and not PLACEHOLDER_TITLES[SeriesGrouper.normalizeSearch(opf.title)] then
                rec.title = opf.title
            end
        end
    end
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
-- opts.on_progress(total) runs every 250 files, and cancels the scan by returning false.
-- opts.yield(total) runs for every directory entry. It may suspend the calling coroutine, and cancels
-- the scan by returning false.
function LibraryIndex:scanFolders(folders, opts)
    opts = opts or {}
    local lfs = opts.lfs or tryLfs()
    if not lfs then
        return { error = "lfs unavailable", total = 0, added = 0, updated = 0, skipped = 0, pruned = 0 }
    end

    local parse_comicinfo = opts.parse_comicinfo ~= false
    local scan_hidden = opts.scan_hidden == true
    local yield = opts.yield

    local start_clock = os.clock()
    local existing_files = self:ensureLoaded().files
    local seen_paths = {}
    local visited_dirs = {}

    local stats = {
        total = 0,
        added = 0,
        updated = 0,
        skipped = 0,
        pruned = 0,
        progress_changed = 0,
        elapsed = 0,
    }

    local function visitFile(full, name, attr, folder)
        local ext = PathUtil.extension(name)
        local kind = Settings.classifyExtension(ext, folder.kind)
        if not kind or (folder.skip_loose_text and Settings.LOOSE_TEXT_EXTENSIONS[ext]) then return end
        seen_paths[full] = true
        stats.total = stats.total + 1

        local mtime = tonumber(attr.modification) or 0
        local size = tonumber(attr.size) or 0
        local prev = existing_files[full]
        local wants_meta = ext == "epub" or (ext == "cbz" and kind == "manga" and parse_comicinfo)

        if prev
            and prev.mtime == mtime
            and prev.size == size
            and prev.folder_kind == folder.kind
            and prev.root_dir == folder.path
            and (prev.meta_checked == 1) == wants_meta
        then
            -- Unchanged file: O(1) skip! Still check lightweight .sdr progress.
            local pct, st, last_open, pages, sdr_mtime = self:readDocProgress(full, prev)
            if pct ~= prev.percent_finished or st ~= prev.status
                or last_open ~= prev.last_open or sdr_mtime ~= prev.sdr_mtime then
                prev.percent_finished = pct
                prev.status = st
                prev.last_open = last_open
                prev.pages = pages
                prev.sdr_mtime = sdr_mtime
                self:_touch(full)
                stats.progress_changed = stats.progress_changed + 1
            end
            stats.skipped = stats.skipped + 1
        else
            local pct, st, last_open, pages, sdr_mtime = self:readDocProgress(full, nil)
            local rec = {
                path = full,
                filename = name,
                ext = ext,
                size = size,
                mtime = mtime,
                root_dir = folder.path,
                folder_kind = folder.kind,
                kind = kind,
                meta_checked = wants_meta and 1 or 0,
                percent_finished = pct,
                status = st,
                last_open = last_open,
                pages = pages,
                sdr_mtime = sdr_mtime,
            }
            readMetadata(rec, parse_comicinfo)
            existing_files[full] = rec
            self:_touch(full)
            if prev then
                stats.updated = stats.updated + 1
            else
                stats.added = stats.added + 1
            end
        end

        if opts.on_progress and stats.total % 250 == 0 then
            local ok, go_on = pcall(opts.on_progress, stats.total)
            if ok and go_on == false then stats.cancelled = true end
        end
    end

    local function walk(dir_path, folder, depth)
        if depth > MAX_SCAN_DEPTH or stats.cancelled then return end
        local canon = PathUtil.canonicalize(dir_path) or dir_path
        if visited_dirs[canon] then return end
        visited_dirs[canon] = true

        local ok_iter, iter, dir_obj = pcall(lfs.dir, dir_path)
        if not ok_iter then return end

        local subdirs = {}
        for name in iter, dir_obj do
            if stats.cancelled then break end
            if not shouldSkipEntry(name, scan_hidden) then
                local full = (dir_path == "/") and ("/" .. name) or (dir_path .. "/" .. name)
                local attr = lfs.attributes(full)
                if attr and attr.mode == "directory" then
                    subdirs[#subdirs + 1] = full
                elseif attr and attr.mode == "file" then
                    visitFile(full, name, attr, folder)
                end
            end
            if yield and yield(stats.total) == false then stats.cancelled = true end
        end

        for i = 1, #subdirs do
            walk(subdirs[i], folder, depth + 1)
        end
    end

    local roots = {}
    for i, folder in ipairs(folders or {}) do
        local norm_root = type(folder) == "table" and PathUtil.normalizePath(folder.path)
        if norm_root then
            if norm_root ~= "/" then norm_root = norm_root:gsub("/+$", "") end
            roots[#roots + 1] = {
                path = norm_root, kind = folder.kind or "auto", skip_loose_text = folder.skip_loose_text, pos = i,
            }
        end
    end
    -- Nested folders first, so /Books/Manga keeps its own type when /Books is also configured
    table.sort(roots, function(a, b)
        if #a.path ~= #b.path then return #a.path > #b.path end
        return a.pos < b.pos
    end)
    for _, folder in ipairs(roots) do
        if lfs.attributes(folder.path, "mode") == "directory" then
            walk(folder.path, folder, 0)
        end
    end

    if not stats.cancelled then
        -- Prune deleted / removed-folder entries
        local to_delete = {}
        for p in pairs(existing_files) do
            if not seen_paths[p] then to_delete[#to_delete + 1] = p end
        end
        for i = 1, #to_delete do self:removeRecord(to_delete[i]) end
        stats.pruned = #to_delete
        self.data.last_scan_at = os.time()
    end

    stats.changed = stats.added + stats.updated + stats.pruned + stats.progress_changed > 0
    if stats.changed then self.catalog_dirty = true end
    if self:isDirty() then self:flush() end

    stats.elapsed = os.clock() - start_clock
    return stats
end

-- Build (or return cached) unified Cards list (Series Cards + Book Cards).
function LibraryIndex:getCatalog(opts)
    opts = opts or {}
    local fuzzy = opts.fuzzy_grouping ~= false
    if not self.catalog_dirty and self.cards and self._cards_fuzzy == fuzzy and not opts.force then
        return self.cards, self.series_cards, self.book_cards
    end
    local files_list = {}
    for _, rec in pairs(self:ensureLoaded().files) do
        files_list[#files_list + 1] = rec
    end
    -- Same order every time, so card ids and titles do not depend on the hash table's
    table.sort(files_list, function(a, b) return a.path < b.path end)
    local all_cards, series_cards, book_cards = SeriesGrouper.group(files_list, {
        fuzzy_grouping = fuzzy,
    })
    self._cards_fuzzy = fuzzy
    self.cards = all_cards
    self.series_cards = series_cards
    self.book_cards = book_cards
    self.catalog_dirty = false
    return all_cards, series_cards, book_cards
end

-- Series card holding a given file, in the current catalog.
function LibraryIndex:findSeriesCard(path)
    local _, series_cards = self:getCatalog({ fuzzy_grouping = self._cards_fuzzy })
    for _, card in ipairs(series_cards) do
        for _, it in ipairs(card.items) do
            if it.path == path then return card end
        end
    end
    return nil
end

local function sortTitle(card)
    if card._sort_title_src ~= card.title then
        card._sort_title_src = card.title
        card._sort_title = SeriesGrouper.normalizeSearch(card.title)
    end
    return card._sort_title or ""
end

-- Filter and sort cards for the Visual Cover Library UI.
-- tab: "all" | "books" | "manga" | "reading" | "unread" | "completed"
-- sort_by: "recent" | "title" | "progress" | "added"
-- search: every word must appear in the title, series, author, folder or filenames
function LibraryIndex:queryCards(opts)
    opts = opts or {}
    local all_cards = self:getCatalog({ fuzzy_grouping = opts.fuzzy_grouping })
    local tab = opts.tab or "all"
    local sort_by = opts.sort_by or "recent"
    local words = SeriesGrouper.searchWords(opts.search)

    local out = {}
    for i = 1, #all_cards do
        local c = all_cards[i]
        local match_tab = (tab == "all")
            or (tab == "books" and c.kind == "books")
            or (tab == "manga" and c.kind == "manga")
            or (tab == "reading" and c.status == "reading")
            or (tab == "unread" and (c.status == "new" or (c.unread_count or 0) > 0))
            or (tab == "completed" and c.status == "complete")
        if match_tab and (#words == 0 or SeriesGrouper.cardMatches(c, words)) then
            out[#out + 1] = c
        end
    end

    table.sort(out, function(a, b)
        if sort_by == "progress" then
            local pa, pb = a.progress_ratio or 0, b.progress_ratio or 0
            if pa ~= pb then return pa > pb end
        elseif sort_by ~= "title" then
            if sort_by == "recent" then
                local la, lb = a.last_open or 0, b.last_open or 0
                if la ~= lb then return la > lb end
            end
            local aa, ab = a.added_at or 0, b.added_at or 0
            if aa ~= ab then return aa > ab end
        end
        local ta, tb = sortTitle(a), sortTitle(b)
        if ta ~= tb then return ta < tb end
        return (a.id or "") < (b.id or "")
    end)

    return out
end

function LibraryIndex:getFileCount()
    local n = 0
    for _ in pairs(self:ensureLoaded().files) do n = n + 1 end
    return n
end

return LibraryIndex
