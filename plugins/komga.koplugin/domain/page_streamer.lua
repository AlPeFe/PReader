-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — On-Demand Page Streamer & Bounded LRU Stream Cache
-- Streams manga pages directly from Komga (/api/v1/books/{id}/pages/{n}) with optional
-- ?convert=jpeg|png for AVIF/HEIF/JXL/WebP compatibility on Kobo Clara Colour,
-- prefetches next 2-3 pages, enforces bounded LRU disk eviction (default 32 MB / 40 pages),
-- validates allowlisted cache keys, and syncs two-way Komga read progress.

local PathUtil = require("common/pathutil")

local PageStreamer = {}
PageStreamer.__index = PageStreamer

local STREAM_CONVERTIBLE_TYPES = {
    ["image/avif"] = true,
    ["image/heic"] = true,
    ["image/heif"] = true,
    ["image/jxl"] = true,
    ["image/webp"] = true,
}

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

local function ensureDir(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    local ok_util, util = pcall(require, "util")
    if ok_util and util and util.makePath then
        pcall(util.makePath, dir)
    end
    local lfs = tryLfs()
    if lfs and lfs.attributes and lfs.attributes(dir, "mode") == "directory" then
        return true
    end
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

local function fileSize(path)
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

local function atomicWrite(dest, bytes)
    local part = dest .. ".part"
    local fh, err = io.open(part, "wb")
    if not fh then return false, err end
    local ok_w, w_err = fh:write(bytes)
    fh:flush()
    fh:close()
    if not ok_w then
        os.remove(part)
        return false, w_err
    end
    local ok_rn, rn_err = os.rename(part, dest)
    if not ok_rn then
        os.remove(part)
        return false, rn_err
    end
    return true
end

local function safeLoadIndex(path)
    local f = io.open(path, "rb")
    if not f then return {} end
    local magic = f:read(1)
    f:close()
    if magic == "\27" then return {} end
    local sandbox = {}
    local fn = loadfile(path, "t", sandbox)
    if not fn then return {} end
    if setfenv then setfenv(fn, sandbox) end
    local ok, data = pcall(fn)
    if ok and type(data) == "table" then return data end
    return {}
end

local function saveIndex(path, entries)
    local lines = { "return {\n" }
    local keys = {}
    for k in pairs(entries) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local e = entries[k]
        if type(e) == "table" then
            lines[#lines + 1] = string.format(
                "  [%q] = { path = %q, size = %d, atime = %d, ext = %q },\n",
                k,
                tostring(e.path or ""),
                math.floor(tonumber(e.size) or 0),
                math.floor(tonumber(e.atime) or 0),
                tostring(e.ext or "jpg")
            )
        end
    end
    lines[#lines + 1] = "}\n"
    return atomicWrite(path, table.concat(lines))
end

local function extForContentType(content_type, fallback_ext)
    if type(content_type) == "string" then
        local norm = content_type:match("^%s*([^;%s]+)")
        norm = norm and norm:lower() or ""
        if norm == "image/png" then return "png" end
        if norm == "image/jpeg" or norm == "image/jpg" then return "jpg" end
        if norm == "image/gif" then return "gif" end
        if norm == "image/webp" then return "webp" end
    end
    return fallback_ext or "jpg"
end

-- Decide whether a page needs Komga server-side conversion (?convert=jpeg|png) for Kobo compatibility.
function PageStreamer.resolveConvertFormat(page_meta, mode)
    mode = mode or "jpeg"
    if mode == "off" or mode == "" then
        return nil
    end
    if mode == "always_jpeg" then
        return "jpeg"
    end
    if mode ~= "jpeg" and mode ~= "png" then
        return nil
    end
    local mt = type(page_meta) == "table" and type(page_meta.mediaType) == "string"
        and page_meta.mediaType:match("^%s*([^;%s]+)") or ""
    mt = mt:lower()
    if STREAM_CONVERTIBLE_TYPES[mt] then
        return mode
    end
    local fname = type(page_meta) == "table" and type(page_meta.fileName) == "string"
        and page_meta.fileName:lower() or ""
    if fname:match("%.avif$") or fname:match("%.heic$") or fname:match("%.heif$")
        or fname:match("%.jxl$") or fname:match("%.webp$") then
        return mode
    end
    return nil
end

function PageStreamer.new(opts)
    opts = opts or {}
    local cache_dir = opts.cache_dir
    if not cache_dir then
        local ok_ds, DataStorage = pcall(require, "datastorage")
        if ok_ds and DataStorage then
            local base = (DataStorage.getCacheDir and DataStorage:getCacheDir())
                or (DataStorage.getDataDir and (DataStorage:getDataDir() .. "/cache"))
                or "."
            cache_dir = base .. "/komga_stream"
        else
            cache_dir = "./komga_stream"
        end
    end

    ensureDir(cache_dir)
    local index_path = cache_dir .. "/_index.lua"

    local max_bytes = math.max(1024, (tonumber(opts.max_mb) or 32) * 1024 * 1024)
    if opts.max_bytes then
        max_bytes = math.max(1, tonumber(opts.max_bytes))
    end

    return setmetatable({
        client = opts.client,
        cache = opts.cache,
        sync_engine = opts.sync_engine,
        settings = opts.settings,
        cache_dir = cache_dir,
        index_path = index_path,
        max_bytes = max_bytes,
        max_pages = math.max(1, tonumber(opts.max_pages) or 40),
        clock_fn = opts.clock_fn or os.time,
        _clock_seq = 0,
        entries = safeLoadIndex(index_path),
        pages_meta = {}, -- [book_id] = array of parsed page metadata
        dirty = false,
    }, PageStreamer)
end

function PageStreamer:setClient(client)
    self.client = client
end

function PageStreamer:_now()
    self._clock_seq = self._clock_seq + 1
    return (tonumber(self.clock_fn()) or 0) * 1000 + (self._clock_seq % 1000)
end

function PageStreamer:setLimits(max_mb, max_pages)
    if max_mb then self.max_bytes = math.max(1024, tonumber(max_mb) * 1024 * 1024) end
    if max_pages then self.max_pages = math.max(1, tonumber(max_pages)) end
    self:evictIfNeeded()
    self:flushIndex()
end

-- Fetch & cache page metadata list for `book_id` from `/api/v1/books/{id}/pages`.
function PageStreamer:loadBookPages(book_id, opts)
    opts = opts or {}
    if type(book_id) ~= "string" or book_id == "" then
        return nil, "invalid book_id"
    end
    if not opts.force and type(self.pages_meta[book_id]) == "table" and #self.pages_meta[book_id] > 0 then
        return self.pages_meta[book_id]
    end
    if not self.client then
        return nil, "Komga client not configured"
    end
    local pages, err = self.client:getBookPages(book_id)
    if not pages then
        return nil, err or "failed to fetch page list"
    end
    self.pages_meta[book_id] = pages
    return pages
end

-- Check if a streamed page already exists in bounded LRU cache (touches atime on hit).
function PageStreamer:getCachedPagePath(book_id, page_num)
    local _, key_or_err = PathUtil.streamPageFilePath(self.cache_dir, book_id, page_num, "jpg")
    if not key_or_err or not PathUtil.isSafeCoverKey(key_or_err) then
        return nil, key_or_err
    end
    local entry = self.entries[key_or_err]
    if entry and type(entry.path) == "string" then
        if PathUtil.isWithinBaseDir(self.cache_dir, entry.path) then
            local sz = fileSize(entry.path)
            if sz and sz > 0 then
                entry.atime = self:_now()
                entry.size = sz
                self.dirty = true
                return entry.path, { cached = true, bytes = sz, ext = entry.ext or "jpg" }
            end
        end
        self.entries[key_or_err] = nil
        self.dirty = true
    end
    -- Fallback disk probe for jpg/png if index missed it
    for _, ext in ipairs({ "jpg", "png" }) do
        local p = PathUtil.streamPageFilePath(self.cache_dir, book_id, page_num, ext)
        if p then
            local sz = fileSize(p)
            if sz and sz > 0 then
                self.entries[key_or_err] = {
                    path = p,
                    size = sz,
                    atime = self:_now(),
                    ext = ext,
                }
                self.dirty = true
                return p, { cached = true, bytes = sz, ext = ext }
            end
        end
    end
    return nil
end

-- Stream page `page_num` of `book_id` into bounded LRU disk cache (or return cached path immediately).
function PageStreamer:getPagePath(book_id, page_num, opts)
    opts = opts or {}
    local probe_path, key_or_err = PathUtil.streamPageFilePath(self.cache_dir, book_id, page_num, "jpg")
    if not probe_path then
        return nil, key_or_err
    end

    if not opts.force then
        local cached_path, meta = self:getCachedPagePath(book_id, page_num)
        if cached_path then
            return cached_path, meta
        end
    end

    if not self.client then
        return nil, "Komga client not configured"
    end

    local pages = opts.pages or self.pages_meta[book_id]
    local page_meta = type(pages) == "table" and pages[page_num] or nil
    local convert_mode = opts.convert
    if convert_mode == nil then
        local cfg_mode = (self.settings and self.settings:get("stream_convert_format", "jpeg")) or "jpeg"
        convert_mode = PageStreamer.resolveConvertFormat(page_meta, cfg_mode)
    end

    local bytes, err, content_type = self.client:downloadBookPage(book_id, page_num, convert_mode)
    if not bytes or #bytes == 0 then
        return nil, err or "empty page response"
    end

    local ext = extForContentType(content_type, convert_mode == "png" and "png" or "jpg")
    local dest_path, key = PathUtil.streamPageFilePath(self.cache_dir, book_id, page_num, ext)
    if not dest_path then
        return nil, key
    end

    ensureDir(self.cache_dir)
    local ok_w, w_err = atomicWrite(dest_path, bytes)
    if not ok_w then
        return nil, w_err
    end

    self.entries[key] = {
        path = dest_path,
        size = #bytes,
        atime = self:_now(),
        ext = ext,
    }
    self.dirty = true
    self:evictIfNeeded()
    self:flushIndex()

    return dest_path, {
        cached = false,
        bytes = #bytes,
        ext = ext,
        content_type = content_type,
        converted = convert_mode,
    }
end

-- Prefetch next `count` pages (default 2) after `current_page` into bounded LRU cache.
function PageStreamer:prefetchPages(book_id, current_page, total_pages, count, opts)
    opts = opts or {}
    local n = tonumber(count)
    if n == nil then
        n = (self.settings and self.settings:get("stream_prefetch_pages", 2)) or 2
    end
    local cur = tonumber(current_page) or 1
    local tot = tonumber(total_pages) or (self.pages_meta[book_id] and #self.pages_meta[book_id]) or 0
    local result = { prefetched = 0, skipped = 0, errors = 0, pages = {} }
    if n <= 0 or tot <= 0 then
        return result
    end

    local last_p = math.min(tot, cur + n)
    for p = cur + 1, last_p do
        if opts.is_cancelled and opts.is_cancelled() then
            break
        end
        if self:getCachedPagePath(book_id, p) then
            result.skipped = result.skipped + 1
        else
            local path = self:getPagePath(book_id, p, opts)
            if path then
                result.prefetched = result.prefetched + 1
                result.pages[#result.pages + 1] = p
            else
                result.errors = result.errors + 1
            end
        end
    end
    return result
end

-- Two-way Komga read-progress sync during streaming (`PATCH /api/v1/books/{id}/read-progress`).
function PageStreamer:syncProgress(book_id, page_num, total_pages, opts)
    opts = opts or {}
    if type(book_id) ~= "string" or book_id == "" then
        return false, "missing book_id"
    end
    local p = math.max(1, math.floor(tonumber(page_num) or 1))
    local tot = math.max(0, math.floor(tonumber(total_pages) or 0))
    local completed = opts.completed
    if completed == nil then
        completed = (tot > 0 and p >= tot) or false
    end

    if self.sync_engine then
        return self.sync_engine:pushProgress(book_id, p, tot, { completed = completed, quick = opts.quick })
    end
    if self.cache then
        self.cache:updateBookProgress(book_id, p, completed)
        self.cache:flush()
    end
    if not self.client then
        return false, "Komga client not configured"
    end
    return self.client:patchReadProgress(book_id, p, completed)
end

-- Enforce max_bytes and max_pages by evicting least-recently-used streamed page files from disk.
function PageStreamer:evictIfNeeded()
    local list = {}
    local total_bytes = 0
    for k, e in pairs(self.entries) do
        local sz = tonumber(e.size) or 0
        total_bytes = total_bytes + sz
        list[#list + 1] = { key = k, path = e.path, size = sz, atime = tonumber(e.atime) or 0 }
    end

    if total_bytes <= self.max_bytes and #list <= self.max_pages then
        return 0
    end

    table.sort(list, function(a, b)
        if a.atime ~= b.atime then return a.atime < b.atime end
        return a.key < b.key
    end)

    local evicted = 0
    local count = #list
    for _, item in ipairs(list) do
        if total_bytes <= self.max_bytes and count <= self.max_pages then
            break
        end
        if item.path and PathUtil.isWithinBaseDir(self.cache_dir, item.path) then
            os.remove(item.path)
        end
        self.entries[item.key] = nil
        total_bytes = total_bytes - item.size
        count = count - 1
        evicted = evicted + 1
        self.dirty = true
    end
    return evicted
end

function PageStreamer:flushIndex()
    if not self.dirty then return true end
    ensureDir(self.cache_dir)
    local ok = saveIndex(self.index_path, self.entries)
    if ok then self.dirty = false end
    return ok
end

function PageStreamer:getStats()
    local count = 0
    local total_bytes = 0
    for k, e in pairs(self.entries) do
        local sz = fileSize(e.path)
        if sz then
            count = count + 1
            total_bytes = total_bytes + sz
            e.size = sz
        else
            self.entries[k] = nil
            self.dirty = true
        end
    end
    return {
        count = count,
        total_bytes = total_bytes,
        max_bytes = self.max_bytes,
        max_pages = self.max_pages,
        cache_dir = self.cache_dir,
    }
end

-- Truly delete ALL cached streamed page files on disk and reset index.
function PageStreamer:clear()
    local deleted = 0
    local seen = {}

    for k, e in pairs(self.entries) do
        if type(e) == "table" and type(e.path) == "string" then
            if PathUtil.isWithinBaseDir(self.cache_dir, e.path) then
                if os.remove(e.path) then
                    deleted = deleted + 1
                end
                seen[e.path] = true
            end
        end
        self.entries[k] = nil
    end

    local lfs = tryLfs()
    if lfs and lfs.dir then
        local ok_iter, iter, dir_obj = pcall(lfs.dir, self.cache_dir)
        if ok_iter then
            for fname in iter, dir_obj do
                if fname ~= "." and fname ~= ".." and fname ~= "_index.lua" then
                    local full = PathUtil.safeJoin(self.cache_dir, fname)
                    if full and not seen[full] then
                        if os.remove(full) then
                            deleted = deleted + 1
                        end
                    end
                end
            end
        end
    end

    self.entries = {}
    self.pages_meta = {}
    self.dirty = true
    self:flushIndex()
    return deleted
end

return PageStreamer
