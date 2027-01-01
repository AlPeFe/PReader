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
local L10n = require("common/l10n")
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

local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function defaultClock()
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.gettime then
        return socket.gettime()
    end
    return os.time()
end

-- Format transfer rate cleanly (e.g., "4.1 MB/s", "0.5 MB/s", "420 KB/s").
function DownloadQueue.formatSpeed(bytes_per_sec)
    local bps = tonumber(bytes_per_sec) or 0
    if bps <= 0 or bps ~= bps or bps == math.huge then
        return L10n.num("0.0 MB/s")
    end
    if bps >= 1024 * 1024 * 0.1 then
        return L10n.num(string.format("%.1f MB/s", bps / (1024 * 1024)))
    elseif bps >= 1024 then
        return string.format("%.0f KB/s", bps / 1024)
    end
    return string.format("%d B/s", math.floor(bps))
end

-- Format remaining ETA cleanly (e.g., "1m 40s", "45s", "1h 05m").
function DownloadQueue.formatEta(seconds)
    local sec = tonumber(seconds)
    if not sec or sec < 0 or sec ~= sec or sec == math.huge then
        return "--"
    end
    local total = math.floor(sec + 0.5)
    if total < 60 then
        return string.format("%ds", total)
    elseif total < 3600 then
        local mins = math.floor(total / 60)
        local rem = total % 60
        return string.format("%dm %02ds", mins, rem)
    else
        local hrs = math.floor(total / 3600)
        local mins = math.floor((total % 3600) / 60)
        return string.format("%dh %02dm", hrs, mins)
    end
end

-- Compute real-time download metrics from transferred bytes, total expected bytes, and elapsed seconds.
function DownloadQueue.computeTransferMetrics(bytes_done, bytes_total, elapsed_sec)
    local done = math.max(0, tonumber(bytes_done) or 0)
    local total = math.max(0, tonumber(bytes_total) or 0)
    local elapsed = tonumber(elapsed_sec) or 0
    local speed_bps = (elapsed > 0 and done > 0) and (done / elapsed) or 0
    local speed_mbs = speed_bps / (1024 * 1024)
    local pct = nil
    local eta_sec = nil
    if total > 0 then
        pct = math.min(100, math.max(0, math.floor((done * 100) / total + 0.5)))
        if speed_bps > 0 then
            eta_sec = math.max(0, (total - done) / speed_bps)
        end
    end
    return {
        bytes_done = done,
        bytes_total = total,
        elapsed_sec = elapsed,
        speed_bps = speed_bps,
        speed_mbs = speed_mbs,
        speed_text = DownloadQueue.formatSpeed(speed_bps),
        pct = pct,
        eta_sec = eta_sec,
        eta_text = DownloadQueue.formatEta(eta_sec),
    }
end

-- Format live batch status banner:
--   "[Series] Ch 14/87 — 68% — 4.1 MB/s — ETA 1m 40s"
function DownloadQueue.formatProgressLine(info)
    info = info or {}
    local series = (type(info.series_title) == "string" and info.series_title ~= "") and info.series_title or "Komga"
    local cur = math.max(1, math.floor(tonumber(info.current_index) or 1))
    local tot = math.max(cur, math.floor(tonumber(info.total_items) or cur))

    local metrics
    if info.speed_bps ~= nil or info.eta_sec ~= nil or info.pct ~= nil then
        metrics = {
            pct = info.pct,
            speed_text = DownloadQueue.formatSpeed(info.speed_bps or 0),
            eta_text = DownloadQueue.formatEta(info.eta_sec),
        }
    else
        metrics = DownloadQueue.computeTransferMetrics(info.bytes_done, info.bytes_total, info.elapsed_sec)
    end

    local parts = { L10n.f("[%1] Ch %2/%3", series, cur, tot) }
    if metrics.pct ~= nil then
        parts[#parts + 1] = string.format("%d%%", metrics.pct)
    elseif (tonumber(info.bytes_done) or 0) > 0 then
        parts[#parts + 1] = L10n.num(string.format("%.1f MB", (tonumber(info.bytes_done) or 0) / (1024 * 1024)))
    end
    parts[#parts + 1] = metrics.speed_text
    if metrics.eta_text and metrics.eta_text ~= "--" then
        parts[#parts + 1] = L10n.f("ETA %1", metrics.eta_text)
    end
    return table.concat(parts, " — ")
end

-- Resolve deepest existing ancestor directory so disk-space queries succeed even before mkdir.
local function existingAncestor(dir)
    if type(dir) ~= "string" or dir == "" or dir:find("%z") then return nil end
    local lfs = tryLfs()
    local cur = dir:gsub("/+$", "")
    if cur == "" then cur = "/" end
    if not lfs or not lfs.attributes then return cur end
    while cur and cur ~= "" do
        if lfs.attributes(cur, "mode") == "directory" then
            return cur
        end
        if cur == "/" then break end
        local parent = cur:match("^(.*)/[^/]+$")
        cur = (parent == "" and "/") or parent
    end
    return "/"
end

-- Query free bytes on filesystem hosting `dir` using KOReader `util.diskUsage` or POSIX `df -kP`.
local function queryFreeBytes(dir, free_bytes_fn)
    if type(free_bytes_fn) == "function" then
        local ok, val = pcall(free_bytes_fn, dir)
        if ok and type(val) == "number" and val >= 0 then
            return val
        end
        return nil
    end
    local target = existingAncestor(dir)
    if not target then return nil end

    -- 1. Prefer KOReader's cross-platform `util.diskUsage(dir)`
    local ok_u, util = pcall(require, "util")
    if ok_u and util and type(util.diskUsage) == "function" then
        local ok_du, du = pcall(util.diskUsage, target)
        if ok_du and type(du) == "table" and type(du.available) == "number" then
            return du.available
        end
    end

    -- 2. POSIX fallback via `df -kP <quoted_dir>` (guard leading '-' against option injection)
    local safe_target = (target:sub(1, 1) == "-") and ("./" .. target) or target
    local ok_p, pipe = pcall(io.popen, "df -kP " .. shellQuote(safe_target) .. " 2>/dev/null")
    if ok_p and pipe then
        local _header = pipe:read("*l")
        local line = pipe:read("*l")
        pipe:close()
        if type(line) == "string" and line ~= "" then
            -- POSIX `df -kP` columns: Filesystem 1024-blocks Used Available Capacity Mounted
            local _fs, _total, _used, avail_kb = line:match("^(%S+)%s+(%d+)%s+(%d+)%s+(%d+)")
            if avail_kb then
                return tonumber(avail_kb) * 1024
            end
        end
    end
    return nil
end

-- Low-storage pre-flight guardrail before launching batch / multi-series downloads.
-- Returns: ok (bool), available_mb (number|nil), err_msg (string|nil)
function DownloadQueue.checkAvailableSpace(dir, min_mb, opts)
    opts = opts or {}
    local required_mb = tonumber(min_mb) or 0
    if required_mb <= 0 then
        local free_b = queryFreeBytes(dir, opts.free_bytes_fn)
        return true, free_b and (free_b / (1024 * 1024)) or nil, nil
    end
    if dir == nil or dir == "" then
        return false, nil, "download directory is not configured"
    end
    if type(dir) ~= "string" or dir:find("%z") then
        return false, nil, "invalid download directory for storage check"
    end

    local free_bytes = queryFreeBytes(dir, opts.free_bytes_fn)
    if free_bytes == nil then
        if opts.strict then
            return false, nil, "unable to determine available storage space"
        end
        return true, nil, nil
    end

    local avail_mb = free_bytes / (1024 * 1024)
    if avail_mb < required_mb then
        return false, avail_mb, string.format(
            "Low storage: %.1f MB available, need at least %d MB free before batch download",
            avail_mb, math.ceil(required_mb)
        )
    end
    return true, avail_mb, nil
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
        reader_bridge = opts.reader_bridge,
        settings = opts.settings,
        download_dir = opts.download_dir,
        clock_fn = opts.clock_fn,
        free_bytes_fn = opts.free_bytes_fn,
        items = {},            -- ordered array of queue items
        by_book_id = {},       -- [book_id] = item (prevents duplicate queueing & single-slot hang!)
        paused = false,
        cancelled_all = false,
        running = false,
        active_book_id = nil,
        live_metrics = nil,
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
                it._cancel_requested = nil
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

function DownloadQueue:setReaderBridge(reader_bridge)
    self.reader_bridge = reader_bridge
end

function DownloadQueue:_now()
    if type(self.clock_fn) == "function" then
        return self.clock_fn()
    end
    return defaultClock()
end

function DownloadQueue:checkStorageSpace(min_mb, opts)
    opts = opts or {}
    local req_mb = min_mb
    if req_mb == nil then
        req_mb = (self.settings and self.settings:get("min_free_space_mb", 100)) or 0
    end
    local check_opts = {
        free_bytes_fn = opts.free_bytes_fn or self.free_bytes_fn,
        strict = opts.strict,
    }
    return DownloadQueue.checkAvailableSpace(opts.dir or self:getDownloadDir(), req_mb, check_opts)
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
                        title = b.title or b.name or L10n.f("Chapter %1", tostring(b.number or "")),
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
    for idx, series in ipairs(series_list or {}) do
        if opts.on_series_plan and opts.on_series_plan(series, idx, #series_list) == false then
            aggregate.cancelled = true
            break
        end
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

-- KILLER UX v3.0: Enqueue an entire Komga Read List (All / Unread) in curated list order!
-- mode: "all" | "unread"
function DownloadQueue:enqueueReadList(readlist, mode, opts)
    opts = opts or {}
    mode = mode or "all"
    if type(readlist) ~= "table" or type(readlist.id) ~= "string" or readlist.id == "" then
        return nil, "invalid read list"
    end
    if not self.client and not opts.books then
        return nil, "Komga client not configured"
    end

    local all_books = opts.books
    if not all_books then
        local page, err = self.client:getBooksForReadList(readlist.id)
        if not page then
            return nil, err or "failed to fetch read list books"
        end
        all_books = page.items or {}
    end

    if self.cache and #all_books > 0 then
        self.cache:recordBooks(all_books, false)
        self.cache:flush()
    end

    local selected
    if mode == "unread" then
        selected = Selection.chosen(all_books, Selection.toSet(Selection.unreadIds(all_books)))
    else
        selected = all_books
    end

    -- Group by seriesId so collision disambiguation stays deterministic per series folder
    local by_series_order = {}
    local by_series_books = {}
    for _, b in ipairs(selected) do
        local sid = (b.seriesId and b.seriesId ~= "") and b.seriesId or "_misc"
        if not by_series_books[sid] then
            by_series_books[sid] = {}
            by_series_order[#by_series_order + 1] = sid
        end
        by_series_books[sid][#by_series_books[sid] + 1] = b
    end

    local summary = {
        readlist_id = readlist.id,
        readlist_name = readlist.name or readlist.id,
        total_books = #all_books,
        selected_books = #selected,
        added = 0,
        skipped = 0,
        already_queued = 0,
        failed_plan = 0,
        items = {},
    }

    for _, sid in ipairs(by_series_order) do
        local s_books = by_series_books[sid]
        local context_books = (self.cache and sid ~= "_misc" and self.cache:getBooksInSeries(sid)) or nil
        if not context_books or #context_books < #s_books then
            context_books = s_books
        end
        local sub_res, err = self:enqueueBooks(s_books, context_books, opts)
        if not sub_res then
            return nil, err
        end
        summary.added = summary.added + sub_res.added
        summary.skipped = summary.skipped + sub_res.skipped
        summary.already_queued = summary.already_queued + sub_res.already_queued
        summary.failed_plan = summary.failed_plan + sub_res.failed_plan
        for _, it in ipairs(sub_res.items) do
            summary.items[#summary.items + 1] = it
        end
    end

    return summary
end

-- KILLER UX: 1-Tap "Sync All Subscriptions" across every subscribed manga!
-- Iterates all subscribed series, pulls latest chapter list, enqueues all new unread chapters,
-- optionally cleans up older finished chapters, and drains the queue (triggering auto-Wi-Fi-off when done!).
-- opts: { mode = "unread", enqueue_only = bool, run = bool (default true), cleanup = bool (default true),
--         keep_recent = number, skip_space_check = bool, min_free_mb = number, callbacks = table }
function DownloadQueue:syncAllSubscriptions(opts)
    opts = opts or {}
    if not self.cache then
        return nil, "cache store not initialized"
    end
    if not self.client then
        return nil, "Komga client not configured"
    end

    local sub_ids = self.cache:getSubscribedSeriesIds()
    local result = {
        subscribed = #sub_ids,
        synced = 0,
        failed = 0,
        added = 0,
        skipped = 0,
        already_queued = 0,
        cleaned = 0,
        errors = {},
        per_series = {},
        run_stats = nil,
    }

    if #sub_ids == 0 then
        return result
    end

    if not opts.skip_space_check then
        local space_ok, avail_mb, space_err = self:checkStorageSpace(opts.min_free_mb, opts)
        if not space_ok then
            return nil, space_err, { low_storage = true, available_mb = avail_mb }
        end
    end

    local mode = opts.mode or "unread"
    local bridge = opts.reader_bridge or self.reader_bridge
    local keep_recent = opts.keep_recent
    if keep_recent == nil then
        keep_recent = self.settings and self.settings:get("keep_recent_chapters", 0) or 0
    end

    for idx, sid in ipairs(sub_ids) do
        local series = self.cache:getSeries(sid)
        -- Refresh latest series metadata from server if reachable
        local remote_s = self.client:getSeriesDetail(sid)
        if remote_s then
            series = remote_s
        elseif not series then
            series = { id = sid, title = sid }
        end

        if opts.on_series_sync then
            local ok_cb, go = pcall(opts.on_series_sync, series, idx, #sub_ids)
            if ok_cb and go == false then
                result.cancelled = true
                break
            end
        end

        local res, err = self:enqueueSeries(series, mode, opts)
        if res then
            result.synced = result.synced + 1
            result.added = result.added + res.added
            result.skipped = result.skipped + res.skipped
            result.already_queued = result.already_queued + res.already_queued
            result.per_series[#result.per_series + 1] = res
            self.cache:markSubscriptionSynced(sid)

            if opts.cleanup ~= false and bridge and keep_recent > 0 then
                local ok_c, clean_res = pcall(bridge.cleanupFinishedChapters, bridge, sid, opts.current_book_id, keep_recent)
                if ok_c and type(clean_res) == "table" and clean_res.deleted then
                    result.cleaned = result.cleaned + clean_res.deleted
                end
            end
        else
            result.failed = result.failed + 1
            result.errors[#result.errors + 1] = (series.title or sid) .. ": " .. tostring(err)
        end
    end

    if self.cache.dirty then
        self.cache:flush()
    end

    if not opts.enqueue_only and opts.run ~= false and result.added > 0 then
        result.run_stats = self:runAll(opts.callbacks)
    end

    return result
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
        it._cancel_requested = nil
    end
    self:_persist()
end

function DownloadQueue:cancelItem(book_id)
    local it = self.by_book_id[book_id]
    if not it then return false end
    if it.status == "running" then
        it._cancel_requested = true
    elseif it.status == "pending" or it.status == "paused" then
        it.status = "cancelled"
        self:_persist()
    end
    return true
end

-- Put a single failed/cancelled chapter back in line.
function DownloadQueue:retryItem(book_id)
    local it = self.by_book_id[book_id]
    if not it or it.status == "running" then return false end
    it.status = "pending"
    it.error = nil
    it._cancel_requested = nil
    it.bytes_downloaded = 0
    self.cancelled_all = false
    self:_persist()
    return true
end

function DownloadQueue:cancelAll()
    self.cancelled_all = true
    self.paused = false
    for _, it in ipairs(self.items) do
        if it.status == "running" then
            it._cancel_requested = true
        elseif it.status == "pending" or it.status == "paused" then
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
        it._cancel_requested = nil
        if it.status == "failed" or it.status == "cancelled" then
            it.status = "pending"
            it.error = nil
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

    local item_started_at = self:_now()
    local batch_ctx = callbacks._batch_ctx

    local function buildProgressMetrics(bytes, total)
        local now = self:_now()
        local b_done = bytes
        local b_total = (total and total > 0) and total or (item.bytes_total or 0)
        local elapsed = math.max(0.001, now - item_started_at)
        local cur_idx = 1
        local tot_items = 1

        if batch_ctx then
            b_done = batch_ctx.completed_bytes + bytes
            elapsed = math.max(0.001, now - batch_ctx.started_at)
            cur_idx = batch_ctx.current_index
            tot_items = batch_ctx.total_items
            if batch_ctx.known_total_bytes > 0 then
                b_total = math.max(b_done, batch_ctx.known_total_bytes)
            end
        end

        local m = DownloadQueue.computeTransferMetrics(b_done, b_total, elapsed)
        m.series_title = item.series_title
        m.current_index = cur_idx
        m.total_items = tot_items
        m.item_bytes = bytes
        m.item_total = (total and total > 0) and total or (item.bytes_total or 0)
        m.line = DownloadQueue.formatProgressLine({
            series_title = item.series_title,
            current_index = cur_idx,
            total_items = tot_items,
            bytes_done = b_done,
            bytes_total = b_total,
            elapsed_sec = elapsed,
        })
        item.speed_text = m.speed_text
        item.eta_text = m.eta_text
        self.live_metrics = m
        return m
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
                        local m = buildProgressMetrics(bytes, item.bytes_total)
                        m.page_idx = page_idx
                        m.total_pages = total_p
                        if callbacks.on_progress then
                            return callbacks.on_progress(item, bytes, nil, m, page_idx, total_p)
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
            -- The converted file has its own size, not the one the server announced.
            local converted_size = getFileSize(converted_path)
            if converted_size then
                item.bytes_downloaded = converted_size
                item.bytes_total = converted_size
            end
            did_convert = true
        end
    end

    if not did_convert then
        local part_path = item.dest .. ".part"
        local res, dl_err = self.client:downloadFile(item.book_id, part_path, {
            is_cancelled = isCancelled,
            on_progress = function(bytes, total)
                item.bytes_downloaded = bytes
                if total and total > 0 then
                    if batch_ctx and (item.bytes_total or 0) == 0 then
                        batch_ctx.known_total_bytes = batch_ctx.known_total_bytes + total
                    end
                    item.bytes_total = total
                end
                local m = buildProgressMetrics(bytes, total)
                if callbacks.on_progress then
                    return callbacks.on_progress(item, bytes, total, m)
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

-- Batch lifecycle. `runAll` drains everything in one go (inside a Trapper coroutine); the quiet
-- background runner calls `stepBatch` once per UI tick so the reader stays usable between chapters.
-- Callbacks run while LuaSocket is inside a C pcall, so `on_progress` must NEVER yield.
function DownloadQueue:beginBatch(callbacks)
    if self.running then return nil end
    callbacks = callbacks or {}
    self.cancelled_all = false
    if self.paused then self:resume() end

    -- Batch telemetry for live MB/s & ETA across all pending items
    local pending_count = 0
    local known_total_bytes = 0
    for _, it in ipairs(self.items) do
        if it.status == "pending" then
            it._cancel_requested = nil
            pending_count = pending_count + 1
            known_total_bytes = known_total_bytes + (tonumber(it.bytes_total) or 0)
        end
    end

    local run_cbs = {}
    for k, v in pairs(callbacks) do run_cbs[k] = v end
    run_cbs._batch_ctx = {
        started_at = self:_now(),
        completed_bytes = 0,
        known_total_bytes = known_total_bytes,
        current_index = 0,
        total_items = math.max(1, pending_count),
    }

    self.running = true
    if self.on_prevent_standby then pcall(self.on_prevent_standby) end
    return { callbacks = callbacks, run_cbs = run_cbs, ctx = run_cbs._batch_ctx, processed = 0, outcome = {} }
end

-- Process one pending item (or exactly `book_id` when given).
-- Returns false when there is nothing left to do (or paused/cancelled).
function DownloadQueue:stepBatch(batch, book_id)
    if self.paused or self.cancelled_all then return false end
    local item
    if book_id then
        item = self.by_book_id[book_id]
        if item and item.status ~= "pending" then item = nil end
        batch.ctx.total_items = 1
        batch.ctx.known_total_bytes = item and tonumber(item.bytes_total) or 0
    else
        item = self:_findNextPending()
    end
    if not item then return false end
    -- The free space shrinks with every chapter: stop before filling the device, keeping the rest queued.
    local space_ok, __, space_err = self:checkStorageSpace()
    if not space_ok then
        batch.error = space_err
        return false
    end
    batch.ctx.current_index = batch.processed + 1
    -- Items enqueued while the batch was running still count towards "N of M"
    batch.ctx.total_items = math.max(batch.ctx.total_items, batch.ctx.current_index)

    local ok, err = pcall(self.runItem, self, item, batch.run_cbs)
    if not ok then
        -- An unexpected error only loses this chapter, never the whole queue.
        if type(item.dest) == "string" then os.remove(item.dest .. ".part") end
        item.status = "failed"
        item.error = tostring(err)
        self.active_book_id = nil
        pcall(self._persist, self)
    end
    batch.ctx.completed_bytes = batch.ctx.completed_bytes + (tonumber(item.bytes_downloaded) or 0)
    batch.processed = batch.processed + 1
    batch.outcome[item.status] = (batch.outcome[item.status] or 0) + 1
    return true
end

-- Always called, whatever happened before: releases `running`, standby and live metrics.
function DownloadQueue:finishBatch(batch)
    self.running = false
    self.live_metrics = nil
    self.active_book_id = nil
    if self.on_allow_standby then pcall(self.on_allow_standby) end

    local stats = self:getStats()
    stats.processed = batch.processed
    stats.outcome = batch.outcome -- results of this run only: { done = n, failed = n, … }
    stats.bytes_downloaded = batch.ctx.completed_bytes
    stats.elapsed_sec = math.max(0, self:_now() - batch.ctx.started_at)
    stats.error = batch.error

    -- Auto-disable Wi-Fi after unattended batch finishes cleanly (if enabled)
    local auto_wifi_off = self.settings and self.settings:get("auto_disable_wifi_after_batch", false)
    if auto_wifi_off and batch.processed > 0 and stats.pending == 0
        and not batch.error and not self.paused and not self.cancelled_all then
        if type(self.on_wifi_disable) == "function" then
            pcall(self.on_wifi_disable, stats)
        end
    end

    if batch.callbacks.on_batch_done then
        pcall(batch.callbacks.on_batch_done, stats)
    end
    return stats
end

-- Drain all pending items in the queue (respecting pause/cancel), or only `book_id` when given.
function DownloadQueue:runAll(callbacks, book_id)
    local batch = self:beginBatch(callbacks)
    if not batch then
        return self:getStats()
    end
    local ok, err = pcall(function()
        while self:stepBatch(batch, book_id) and not book_id do end
    end)
    if not ok then batch.error = tostring(err) end
    return self:finishBatch(batch)
end

return DownloadQueue
