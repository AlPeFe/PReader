-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Persistent Crash-Safe Batch Download Queue
-- Features:
--   - Atomic `.part` download -> non-zero + Content-Length + ZIP/PDF magic validation -> checked os.rename
--   - Orphan `.part` cleanup on init
--   - Per-book_id tracking (no single-slot hang!)
--   - Pause / Resume / Cancel item / Cancel all / Retry Failed / Clear Completed
--   - High-level `enqueueSeries(series, mode, opts)` & `enqueueMultipleSeries(series_list, mode, opts)`
--   - Optional auto-Wi-Fi-off callback after full batch completion
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local KomgaParse = require("api/komga_parse")
local PathUtil = require("common/pathutil")
local DownloadPath = require("domain/download_path")
local DownloadPlan = require("domain/download_plan")
local Selection = require("domain/selection")
local Converter = require("domain/converter")

local DownloadQueue = {}
DownloadQueue.__index = DownloadQueue

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

local function ensureDir(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    local lfs = tryLfs()
    if lfs and lfs.attributes and lfs.attributes(dir, "mode") == "directory" then
        return true
    end
    local ok_util, util = pcall(require, "util")
    if ok_util and util and util.makePath then
        pcall(util.makePath, dir)
        if lfs and lfs.attributes and lfs.attributes(dir, "mode") == "directory" then
            return true
        end
    end
    -- Pure POSIX mkdir -p fallback via lfs.mkdir walking segments
    if lfs and lfs.mkdir then
        local acc = dir:sub(1, 1) == "/" and "" or "."
        for seg in dir:gmatch("[^/]+") do
            acc = (acc == "" and "/" or (acc .. "/")) .. seg
            if lfs.attributes(acc, "mode") ~= "directory" then
                pcall(lfs.mkdir, acc)
            end
        end
        return lfs.attributes(dir, "mode") == "directory"
    end
    return true
end

local function getFileSize(path)
    local lfs = tryLfs()
    if lfs and lfs.attributes then
        local a = lfs.attributes(path)
        if a and a.mode == "file" then return a.size or 0 end
        return nil
    end
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local sz = fh:seek("end") or 0
    fh:close()
    return sz
end

-- Validate downloaded `.part` file before committing via os.rename:
--   1. Non-zero size
--   2. Exact Content-Length match (if server provided Content-Length)
--   3. Format magic bytes (PK\x03\x04 for .cbz/.epub; %PDF for .pdf)
function DownloadQueue.validatePartFile(part_path, ext, expected_length)
    local fh, open_err = io.open(part_path, "rb")
    if not fh then
        return false, "part file missing: " .. tostring(open_err)
    end
    local head = fh:read(4)
    local actual_size = fh:seek("end") or 0
    fh:close()

    if actual_size <= 0 or not head then
        return false, "downloaded file is empty"
    end
    if expected_length and expected_length > 0 and actual_size ~= expected_length then
        return false, string.format("truncated download (got %d of %d bytes)", actual_size, expected_length)
    end

    local lower_ext = type(ext) == "string" and ext:lower() or (part_path:gsub("%.part$", ""):match("(%.[^/%.]+)$") or ""):lower()
    if lower_ext == ".cbz" or lower_ext == ".epub" then
        if head ~= "PK\003\004" then
            return false, "invalid ZIP/CBZ magic header"
        end
    elseif lower_ext == ".pdf" then
        if head ~= "%PDF" then
            return false, "invalid PDF magic header"
        end
    end
    return true, actual_size
end

-- Recursively remove orphaned `*.part` files left by crashes or power loss inside `root_dir`.
function DownloadQueue.cleanupOrphanParts(root_dir)
    if type(root_dir) ~= "string" or root_dir == "" then return 0 end
    local lfs = tryLfs()
    if not lfs or not lfs.dir or not lfs.attributes then return 0 end
    local removed = 0
    local function sweep(dir)
        local ok_iter, iter, obj = pcall(lfs.dir, dir)
        if not ok_iter then return end
        for name in iter, obj do
            if name ~= "." and name ~= ".." then
                local full = dir .. "/" .. name
                local mode = lfs.attributes(full, "mode")
                if mode == "directory" then
                    sweep(full)
                elseif mode == "file" and name:sub(-5) == ".part" then
                    if PathUtil.isWithinBaseDir(root_dir, full) and os.remove(full) then
                        removed = removed + 1
                    end
                end
            end
        end
    end
    sweep(root_dir)
    return removed
end

function DownloadQueue.new(opts)
    opts = opts or {}
    local self = setmetatable({
        client = opts.client,
        cache = opts.cache,
        cover_cache = opts.cover_cache,
        sync_engine = opts.sync_engine,
        settings = opts.settings,
        download_dir = opts.download_dir,
        items = {},            -- ordered array of queue items
        by_book_id = {},       -- [book_id] = item (prevents duplicate queueing & single-slot hang!)
        paused = false,
        cancelled_all = false,
        running = false,
        active_book_id = nil,
        on_wifi_disable = opts.on_wifi_disable,
        on_prevent_standby = opts.on_prevent_standby,
        on_allow_standby = opts.on_allow_standby,
    }, DownloadQueue)

    -- Restore persisted queue from cache_store and recover any interrupted "running" items -> "pending"
    if self.cache and self.cache.loadQueue then
        local saved = self.cache:loadQueue()
        for _, it in ipairs(saved) do
            if type(it) == "table" and type(it.book_id) == "string" and it.book_id ~= "" then
                if it.status == "running" then
                    it.status = "pending"
                end
                self.items[#self.items + 1] = it
                self.by_book_id[it.book_id] = it
            end
        end
    end

    -- Clean up orphaned `.part` files left by previous crash/reboot
    local root = self:getDownloadDir()
    if root and opts.cleanup_orphans ~= false then
        self.orphans_cleaned = DownloadQueue.cleanupOrphanParts(root)
    else
        self.orphans_cleaned = 0
    end

    return self
end

function DownloadQueue:setClient(client)
    self.client = client
end

function DownloadQueue:getDownloadDir()
    if type(self.download_dir) == "string" and self.download_dir ~= "" then
        return self.download_dir
    end
    if self.settings and self.settings.getEffectiveDownloadDir then
        return self.settings:getEffectiveDownloadDir()
    end
    return nil
end

function DownloadQueue:_namingOpts()
    if not self.settings then
        return { template = "{number}", use_series_subfolder = true, use_library_subfolder = false }
    end
    local use_series = self.settings:get("download_to_series_subfolder", true)
    local use_lib = self.settings:get("download_to_library_subfolder", false)
    return {
        template = self.settings:get("filename_template", "{number}"),
        flat = (not use_series) and (not use_lib),
        use_series_subfolder = use_series,
        use_library_subfolder = use_lib,
    }
end

function DownloadQueue:_persist()
    if self.cache and self.cache.saveQueue then
        self.cache:saveQueue(self.items)
    end
end

function DownloadQueue:getItems()
    return self.items
end

function DownloadQueue:getItem(book_id)
    return self.by_book_id[book_id]
end

function DownloadQueue:getStats()
    local s = {
        total = #self.items,
        pending = 0,
        running = 0,
        paused = 0,
        done = 0,
        skipped = 0,
        failed = 0,
        cancelled = 0,
    }
    for _, it in ipairs(self.items) do
        local st = it.status or "pending"
        if s[st] ~= nil then
            s[st] = s[st] + 1
        end
    end
    s.active = s.pending + s.running + s.paused
    return s
end

-- Enqueue a list of books (planned against `all_books` for deterministic collision disambiguation).
-- Returns { added = n, skipped = n, already_queued = n, failed_plan = n, items = {...} }.
function DownloadQueue:enqueueBooks(selected_books, all_books, opts)
    opts = opts or {}
    local root = opts.download_dir or self:getDownloadDir()
    if not root or root == "" then
        return nil, "download directory is not configured"
    end

    local naming = opts.naming or self:_namingOpts()
    local lib_names = opts.library_names or (self.cache and self.cache:getLibraryNameMap()) or {}
    local plan_input = (type(all_books) == "table" and #all_books > 0) and all_books or selected_books
    local full_plan = DownloadPlan.resolve(plan_input, root, naming, {
        check_existing = true,
        library_names = lib_names,
    })

    local wanted = {}
    for _, b in ipairs(selected_books or {}) do
        if type(b) == "table" and b.id then wanted[b.id] = true end
    end

    local summary = { added = 0, skipped = 0, already_queued = 0, failed_plan = 0, items = {} }

    for _, p in ipairs(full_plan) do
        local b = p.book
        if wanted[b.id] then
            if not p.dest or not p.dir then
                summary.failed_plan = summary.failed_plan + 1
            elseif p.exists and not opts.force then
                summary.skipped = summary.skipped + 1
                if self.cache then
                    self.cache:setLocalPath(b.id, p.dest, b)
                end
            else
                local existing = self.by_book_id[b.id]
                if existing and (existing.status == "pending" or existing.status == "running" or existing.status == "paused") then
                    summary.already_queued = summary.already_queued + 1
                else
                    local item = {
                        book_id = b.id,
                        series_id = b.seriesId or "",
                        series_title = b.seriesTitle or "",
                        library_id = b.libraryId or "",
                        title = b.title or b.name or ("Chapter " .. tostring(b.number or "")),
                        number = tostring(b.number or ""),
                        sort = tonumber(b.sort) or 0,
                        extension = b.extension or ".cbz",
                        media_type = b.mediaType or "",
                        media_profile = b.mediaProfile or "",
                        pages_count = tonumber(b.pagesCount) or 0,
                        dest = p.dest,
                        dir = p.dir,
                        filename = p.filename,
                        status = "pending",
                        bytes_downloaded = 0,
                        bytes_total = tonumber(b.sizeBytes) or 0,
                        error = nil,
                        created_at = os.time(),
                    }
                    if existing then
                        -- Replace completed/failed/cancelled item in-place
                        for i, it in ipairs(self.items) do
                            if it.book_id == b.id then
                                self.items[i] = item
                                break
                            end
                        end
                    else
                        self.items[#self.items + 1] = item
                    end
                    self.by_book_id[b.id] = item
                    summary.added = summary.added + 1
                    summary.items[#summary.items + 1] = item
                end
            end
        end
    end

    if self.cache and self.cache.dirty then
        self.cache:flush()
    end
    self:_persist()
    return summary
end

-- KILLER UX: Enqueue an entire manga series directly from the main Library / Series / Collection view!
-- mode: "all" | "unread" | "next_n" | "range"
-- opts: { n = number, from = number, to = number, books = optional_preloaded_books, save_cover = bool (default true) }
function DownloadQueue:enqueueSeries(series, mode, opts)
    opts = opts or {}
    mode = mode or "all"
    if type(series) ~= "table" or type(series.id) ~= "string" or series.id == "" then
        return nil, "invalid series"
    end
    if not self.client and not opts.books then
        return nil, "Komga client not configured"
    end

    local all_books = opts.books
    if not all_books then
        local page, err = self.client:getBooksForSeries(series.id)
        if not page then
            return nil, err or "failed to fetch series chapters"
        end
        all_books = KomgaParse.applySeriesContext(page.items, series)
    else
        all_books = KomgaParse.applySeriesContext(all_books, series)
    end

    -- Record series & full sequential book index so offline reader & next-chapter work immediately!
    if self.cache then
        self.cache:recordSeries(series)
        self.cache:recordBooks(all_books, true)
        self.cache:flush()
    end

    local selected_ids
    if mode == "unread" then
        selected_ids = Selection.unreadIds(all_books)
    elseif mode == "next_n" then
        selected_ids = Selection.nextNUnread(all_books, tonumber(opts.n) or 10)
    elseif mode == "range" then
        selected_ids = Selection.rangeIds(all_books, opts.from, opts.to)
    else
        selected_ids = Selection.allIds(all_books)
    end

    local chosen = Selection.chosen(all_books, Selection.toSet(selected_ids))
    local summary, err = self:enqueueBooks(chosen, all_books, opts)
    if not summary then
        return nil, err
    end

    -- Save `.cover.jpg` inside the series folder so CoverBrowser renders crisp series art!
    if opts.save_cover ~= false and self.cover_cache and #all_books > 0 then
        local root = opts.download_dir or self:getDownloadDir()
        if root then
            local naming = opts.naming or self:_namingOpts()
            local lib_name = self.cache and self.cache:getLibraryName(series.libraryId)
            local dir_opts = {
                flat = naming.flat,
                use_library_subfolder = naming.use_library_subfolder,
                use_series_subfolder = naming.use_series_subfolder,
                library_name = lib_name,
            }
            local series_dir = DownloadPath.dirFor(root, series.title, dir_opts)
            if series_dir and not naming.flat then
                ensureDir(series_dir)
                pcall(self.cover_cache.saveSeriesFolderCover, self.cover_cache,
                    self.client, series.id, series_dir, series.lastModified)
            end
        end
    end

    summary.series_id = series.id
    summary.series_title = series.title
    summary.total_chapters = #all_books
    summary.selected_chapters = #chosen
    return summary
end

-- KILLER UX: Multi-Series Batch Mode! Enqueues multiple entire manga series in one shot.
function DownloadQueue:enqueueMultipleSeries(series_list, mode, opts)
    opts = opts or {}
    mode = mode or "all"
    local aggregate = {
        series_count = 0,
        series_failed = 0,
        added = 0,
        skipped = 0,
        already_queued = 0,
        errors = {},
        per_series = {},
    }
    for _, series in ipairs(series_list or {}) do
        local res, err = self:enqueueSeries(series, mode, opts)
        if res then
            aggregate.series_count = aggregate.series_count + 1
            aggregate.added = aggregate.added + res.added
            aggregate.skipped = aggregate.skipped + res.skipped
            aggregate.already_queued = aggregate.already_queued + res.already_queued
            aggregate.per_series[#aggregate.per_series + 1] = res
        else
            aggregate.series_failed = aggregate.series_failed + 1
            aggregate.errors[#aggregate.errors + 1] = (series.title or series.id or "?") .. ": " .. tostring(err)
        end
    end
    return aggregate
end

function DownloadQueue:pause()
    self.paused = true
    for _, it in ipairs(self.items) do
        if it.status == "pending" then
            it.status = "paused"
        end
    end
    self:_persist()
end

function DownloadQueue:resume()
    self.paused = false
    self.cancelled_all = false
    for _, it in ipairs(self.items) do
        if it.status == "paused" then
            it.status = "pending"
        end
    end
    self:_persist()
end

function DownloadQueue:cancelItem(book_id)
    local it = self.by_book_id[book_id]
    if not it then return false end
    it._cancel_requested = true
    if it.status == "pending" or it.status == "paused" then
        it.status = "cancelled"
        self:_persist()
    end
    return true
end

function DownloadQueue:cancelAll()
    self.cancelled_all = true
    self.paused = false
    for _, it in ipairs(self.items) do
        it._cancel_requested = true
        if it.status == "pending" or it.status == "paused" then
            it.status = "cancelled"
        end
    end
    self:_persist()
end

function DownloadQueue:retryFailed()
    local count = 0
    self.cancelled_all = false
    self.paused = false
    for _, it in ipairs(self.items) do
        if it.status == "failed" or it.status == "cancelled" then
            it.status = "pending"
            it.error = nil
            it._cancel_requested = nil
            it.bytes_downloaded = 0
            count = count + 1
        end
    end
    self:_persist()
    return count
end

function DownloadQueue:clearCompleted()
    local kept = {}
    local kept_map = {}
    local removed = 0
    for _, it in ipairs(self.items) do
        if it.status == "done" or it.status == "skipped" or it.status == "cancelled" then
            removed = removed + 1
        else
            kept[#kept + 1] = it
            kept_map[it.book_id] = it
        end
    end
    self.items = kept
    self.by_book_id = kept_map
    self:_persist()
    return removed
end

function DownloadQueue:_findNextPending()
    for _, it in ipairs(self.items) do
        if it.status == "pending" then
            return it
        end
    end
    return nil
end

-- Execute a single queue item with atomic `.part` write, validation, optional AVIF conversion, and rename.
function DownloadQueue:runItem(item, callbacks)
    callbacks = callbacks or {}
    if not item then return nil end
    if not self.client then
        item.status = "failed"
        item.error = "Komga client not configured"
        self:_persist()
        return false, item.error
    end

    local root = self:getDownloadDir()
    if root then
        local ok_inside, inside_err = PathUtil.isWithinBaseDir(root, item.dest)
        if not ok_inside then
            item.status = "failed"
            item.error = "unsafe destination path: " .. tostring(inside_err)
            self:_persist()
            return false, item.error
        end
    end

    -- Skip if valid file already exists
    if DownloadPlan.isValidExistingFile(item.dest, item.extension) then
        item.status = "skipped"
        if self.cache then
            self.cache:setLocalPath(item.book_id, item.dest)
            self.cache:flush()
        end
        self:_persist()
        if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
        return true
    end

    if not ensureDir(item.dir) then
        item.status = "failed"
        item.error = "cannot create directory: " .. tostring(item.dir)
        self:_persist()
        if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
        return false, item.error
    end

    item.status = "running"
    item.error = nil
    item.bytes_downloaded = 0
    self.active_book_id = item.book_id
    self:_persist()
    if callbacks.on_item_start then pcall(callbacks.on_item_start, item) end

    local function isCancelled()
        return self.cancelled_all or item._cancel_requested == true
    end

    local final_dest = item.dest
    local convert_fmt = self.settings and self.settings:get("convert_unsupported_images", "jpeg") or "off"
    local did_convert = false

    -- Optional AVIF/HEIF/JXL conversion check
    if convert_fmt == "jpeg" or convert_fmt == "png" then
        local book_stub = {
            id = item.book_id,
            mediaType = item.media_type,
            mediaProfile = item.media_profile,
            extension = item.extension,
        }
        local needs_conv, pages = Converter.needsConversion(self.client, book_stub, convert_fmt)
        if needs_conv and pages then
            local converted_path, conv_err = Converter.downloadAsStoreCbz(
                self.client, item.book_id, pages, convert_fmt, item.dest, {
                    is_cancelled = isCancelled,
                    on_progress = function(page_idx, total_p, bytes)
                        item.bytes_downloaded = bytes
                        if callbacks.on_progress then
                            return callbacks.on_progress(item, bytes, nil, page_idx, total_p)
                        end
                    end,
                }
            )
            if not converted_path then
                self.active_book_id = nil
                item.status = (conv_err == "cancelled") and "cancelled" or "failed"
                item.error = conv_err
                self:_persist()
                if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
                return false, conv_err
            end
            final_dest = converted_path
            item.dest = final_dest
            item.extension = ".cbz"
            did_convert = true
        end
    end

    if not did_convert then
        local part_path = item.dest .. ".part"
        local res, dl_err = self.client:downloadFile(item.book_id, part_path, {
            is_cancelled = isCancelled,
            on_progress = function(bytes, total)
                item.bytes_downloaded = bytes
                if total and total > 0 then item.bytes_total = total end
                if callbacks.on_progress then
                    return callbacks.on_progress(item, bytes, total)
                end
            end,
            on_retry = function(attempt, max_attempts, delay)
                if callbacks.on_retry then
                    return callbacks.on_retry(item, attempt, max_attempts, delay)
                end
            end,
        })

        if not res then
            os.remove(part_path)
            self.active_book_id = nil
            if dl_err == "cancelled" or isCancelled() then
                item.status = "cancelled"
                item.error = "cancelled"
            else
                item.status = "failed"
                item.error = tostring(dl_err)
            end
            self:_persist()
            if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
            return false, item.error
        end

        -- Validate non-zero, Content-Length, and format magic bytes BEFORE atomic rename!
        local valid, val_err_or_size = DownloadQueue.validatePartFile(part_path, item.extension, res.content_length)
        if not valid then
            os.remove(part_path)
            self.active_book_id = nil
            item.status = "failed"
            item.error = val_err_or_size
            self:_persist()
            if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
            return false, val_err_or_size
        end

        local ok_rn, rn_err = os.rename(part_path, item.dest)
        if not ok_rn then
            os.remove(part_path)
            self.active_book_id = nil
            item.status = "failed"
            item.error = "atomic rename failed: " .. tostring(rn_err)
            self:_persist()
            if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
            return false, item.error
        end
        item.bytes_downloaded = val_err_or_size
        if item.bytes_total == 0 then item.bytes_total = val_err_or_size end
    end

    self.active_book_id = nil
    item.status = "done"
    item.error = nil

    -- Bind downloaded file in cache_store + safe DocSettings sidecar!
    local book_record = (self.cache and self.cache:getBook(item.book_id)) or {
        id = item.book_id,
        seriesId = item.series_id,
        libraryId = item.library_id,
        seriesTitle = item.series_title,
        title = item.title,
        number = item.number,
        sort = item.sort,
        extension = item.extension,
        mediaType = item.media_type,
        pagesCount = item.pages_count,
    }
    if self.sync_engine then
        pcall(self.sync_engine.bindBookToFile, self.sync_engine, final_dest, book_record, item.series_title)
    elseif self.cache then
        self.cache:setLocalPath(item.book_id, final_dest, book_record)
        self.cache:flush()
    end

    self:_persist()
    if callbacks.on_item_done then pcall(callbacks.on_item_done, item) end
    return true
end

function DownloadQueue:runNext(callbacks)
    if self.paused or self.cancelled_all then
        return nil, self.paused and "paused" or "cancelled"
    end
    local item = self:_findNextPending()
    if not item then return nil, "empty" end
    return self:runItem(item, callbacks)
end

-- Drain all pending items in the queue (respecting pause/cancel).
-- Prevents standby during batch and optionally turns off Wi-Fi when the entire batch finishes cleanly!
function DownloadQueue:runAll(callbacks)
    callbacks = callbacks or {}
    if self.running then
        return self:getStats()
    end
    self.running = true
    self.cancelled_all = false
    if self.paused then self:resume() end

    if self.on_prevent_standby then pcall(self.on_prevent_standby) end

    local processed = 0
    while not self.paused and not self.cancelled_all do
        local item = self:_findNextPending()
        if not item then break end
        self:runItem(item, callbacks)
        processed = processed + 1
    end

    self.running = false
    if self.on_allow_standby then pcall(self.on_allow_standby) end

    local stats = self:getStats()
    stats.processed = processed

    -- Auto-disable Wi-Fi after unattended batch finishes cleanly (if enabled)
    local auto_wifi_off = self.settings and self.settings:get("auto_disable_wifi_after_batch", false)
    if auto_wifi_off and processed > 0 and stats.pending == 0 and not self.paused and not self.cancelled_all then
        if type(self.on_wifi_disable) == "function" then
            pcall(self.on_wifi_disable, stats)
        end
    end

    if callbacks.on_batch_done then
        pcall(callbacks.on_batch_done, stats)
    end
    return stats
end

return DownloadQueue
