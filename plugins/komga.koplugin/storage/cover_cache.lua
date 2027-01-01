-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Bounded LRU Cover Cache & Series .cover.jpg Saver
-- Strictly isolated from settings; validates cover keys; evicts LRU files; truly deletes files on clear().
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local PathUtil = require("common/pathutil")

local CoverCache = {}
CoverCache.__index = CoverCache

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
        pcall(lfs.mkdir, dir)
        if lfs.attributes(dir, "mode") == "directory" then return true end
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
                "  [%q] = { path = %q, size = %d, atime = %d, last_modified = %q },\n",
                k,
                tostring(e.path or ""),
                math.floor(tonumber(e.size) or 0),
                math.floor(tonumber(e.atime) or 0),
                tostring(e.last_modified or "")
            )
        end
    end
    lines[#lines + 1] = "}\n"
    return atomicWrite(path, table.concat(lines))
end

function CoverCache.new(opts)
    opts = opts or {}
    local covers_dir = opts.covers_dir
    if not covers_dir then
        local ok_ds, DataStorage = pcall(require, "datastorage")
        if ok_ds and DataStorage then
            local base = (DataStorage.getCacheDir and DataStorage:getCacheDir())
                or (DataStorage.getDataDir and (DataStorage:getDataDir() .. "/cache"))
                or "."
            covers_dir = base .. "/komga_covers"
        else
            covers_dir = "./komga_covers"
        end
    end

    ensureDir(covers_dir)
    local index_path = covers_dir .. "/_index.lua"

    local self = setmetatable({
        covers_dir = covers_dir,
        index_path = index_path,
        max_bytes = math.max(1024, (tonumber(opts.max_mb) or 64) * 1024 * 1024),
        max_files = math.max(1, tonumber(opts.max_files) or 500),
        clock_fn = opts.clock_fn or os.time,
        _clock_seq = 0,
        entries = safeLoadIndex(index_path),
        dirty = false,
    }, CoverCache)

    if opts.max_bytes then
        self.max_bytes = math.max(1, tonumber(opts.max_bytes))
    end

    return self
end

function CoverCache:_now()
    self._clock_seq = self._clock_seq + 1
    return (tonumber(self.clock_fn()) or 0) * 1000 + (self._clock_seq % 1000)
end

function CoverCache:setLimits(max_mb, max_files)
    if max_mb then self.max_bytes = math.max(1024, tonumber(max_mb) * 1024 * 1024) end
    if max_files then self.max_files = math.max(1, tonumber(max_files)) end
    self:evictIfNeeded()
end

-- Offline-safe lookup: validates key, checks disk, updates LRU atime, never touches network.
function CoverCache:getCoverPath(kind, id)
    local full_path, key_or_err = PathUtil.coverFilePath(self.covers_dir, kind, id, "jpg")
    if not full_path then
        return nil, key_or_err
    end
    local sz = fileSize(full_path)
    if sz and sz > 0 then
        local entry = self.entries[key_or_err]
        if entry then
            entry.atime = self:_now()
            entry.size = sz
        else
            self.entries[key_or_err] = {
                path = full_path,
                size = sz,
                atime = self:_now(),
                last_modified = "",
            }
        end
        self.dirty = true
        return full_path
    end
    -- Clean stale index entry if file vanished
    if self.entries[key_or_err] then
        self.entries[key_or_err] = nil
        self.dirty = true
    end
    return nil
end

-- Store raw cover bytes into cache (with key validation, atomic write, and LRU eviction).
function CoverCache:putCover(kind, id, bytes, last_modified)
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, "empty cover bytes"
    end
    local full_path, key_or_err = PathUtil.coverFilePath(self.covers_dir, kind, id, "jpg")
    if not full_path then
        return nil, key_or_err
    end
    ensureDir(self.covers_dir)
    local ok, err = atomicWrite(full_path, bytes)
    if not ok then
        return nil, err
    end
    self.entries[key_or_err] = {
        path = full_path,
        size = #bytes,
        atime = self:_now(),
        last_modified = tostring(last_modified or ""),
    }
    self.dirty = true
    self:evictIfNeeded()
    self:flushIndex()
    return full_path
end

-- Fetch from Komga if missing or lastModified changed; returns cached path or nil.
function CoverCache:fetchCover(client, kind, id, last_modified, opts)
    opts = opts or {}
    local full_path, key_or_err = PathUtil.coverFilePath(self.covers_dir, kind, id, "jpg")
    if not full_path then
        return nil, key_or_err
    end

    local sz = fileSize(full_path)
    local entry = self.entries[key_or_err]
    if sz and sz > 0 and not opts.force then
        if opts.never_update or self:isFresh(kind, id, last_modified) then
            if entry then
                entry.atime = self:_now()
                self.dirty = true
            end
            return full_path
        end
    end

    if not client then
        return (sz and sz > 0) and full_path or nil
    end

    local bytes, err, code
    if kind == "series" then
        bytes, err, code = client:downloadSeriesThumbnail(id)
    elseif kind == "collection" then
        bytes, err, code = client:downloadCollectionThumbnail(id)
    elseif kind == "readlist" then
        bytes, err, code = client:downloadReadListThumbnail(id)
    elseif kind == "book" then
        bytes, err, code = client:downloadBookThumbnail(id)
    else
        return nil, "invalid cover kind"
    end

    if not bytes then
        return (sz and sz > 0) and full_path or nil, err or "cover unavailable", code
    end

    return self:putCover(kind, id, bytes, last_modified)
end

-- True when a cover is on disk and matches the server's `last_modified` (or no date is known).
function CoverCache:isFresh(kind, id, last_modified)
    local full_path, key_or_err = PathUtil.coverFilePath(self.covers_dir, kind, id, "jpg")
    if not full_path then return false end
    local sz = fileSize(full_path)
    if not sz or sz <= 0 then return false end
    local wanted = tostring(last_modified or "")
    local entry = self.entries[key_or_err]
    return wanted == "" or (entry ~= nil and entry.last_modified == wanted)
end

-- Fetch ONE cover for a menu entry: the menus call this once per UI tick so taps are never blocked
-- by a whole page of downloads. `attempted[key]` remembers failures: "gone" (404, never retried in
-- this session) or "failed" (retried the next time the page is visited).
function CoverCache:fetchOneForEntry(client, entry, attempted, opts)
    if type(entry) ~= "table" or not entry.cover_type or not entry.cover_id or not client then
        return nil, "skipped"
    end
    opts = opts or {}
    local key = CoverCache.entryKey(entry)
    local ok_call, path, err, code = pcall(self.fetchCover, self, client,
        entry.cover_type, entry.cover_id, entry.last_modified or "",
        { never_update = opts.never_update == true })
    if ok_call and path and not err then
        if attempted then attempted[key] = "ok" end
        entry.cover_path = path
        if self.dirty then self:flushIndex() end
        return path
    end
    local gone = ok_call and (code == 404 or tostring(err):find("404", 1, true) ~= nil)
    if attempted then attempted[key] = gone and "gone" or "failed" end
    if ok_call and path then entry.cover_path = path end
    return nil, gone and "gone" or "failed"
end

-- lastModified is part of the key, so a cover replaced on the server is requested again.
function CoverCache.entryKey(entry)
    return tostring(entry.cover_type) .. "_" .. tostring(entry.cover_id) .. "@" .. tostring(entry.last_modified or "")
end

-- Fetch missing covers for a visible page slice of menu entries (e.g. Page 2, 3, ... in Grid/List).
-- Populates `entry.cover_path` in-place, skips already-cached covers with ZERO network calls,
-- tracks attempted keys to prevent infinite retry loops on 404s, and flushes the index once.
function CoverCache:fetchMissingForEntries(client, entries, opts)
    opts = opts or {}
    local attempted = opts.attempted
    local never_update = opts.never_update == true
    local result = { fetched = 0, hits = 0, failed = 0, skipped = 0 }
    if type(entries) ~= "table" or #entries == 0 then
        return result
    end

    for _, entry in ipairs(entries) do
        if type(entry) == "table" and entry.cover_type and entry.cover_id then
            local key = CoverCache.entryKey(entry)
            local cached = self:getCoverPath(entry.cover_type, entry.cover_id)
            local fresh = cached and (never_update or not client
                or self:isFresh(entry.cover_type, entry.cover_id, entry.last_modified))
            if cached then entry.cover_path = cached end
            if fresh then
                result.hits = result.hits + 1
            elseif attempted and attempted[key] == "gone" then
                result.skipped = result.skipped + 1
            elseif client then
                if self:fetchOneForEntry(client, entry, attempted, { never_update = never_update }) then
                    result.fetched = result.fetched + 1
                else
                    result.failed = result.failed + 1
                end
            else
                result.skipped = result.skipped + 1
            end
        end
    end

    if self.dirty then
        self:flushIndex()
    end
    return result
end

-- Save `.cover.jpg` inside a series download folder so KOReader CoverBrowser renders the series cover!
function CoverCache:saveSeriesFolderCover(client, series_id, series_dir, last_modified)
    if type(series_dir) ~= "string" or series_dir == "" then
        return nil, "invalid series dir"
    end
    local dest, err = PathUtil.safeJoin(series_dir, ".cover.jpg")
    if not dest then
        return nil, err
    end
    -- Reuse cached cover bytes if available, otherwise fetch
    local cached = self:getCoverPath("series", series_id)
    if not cached and client then
        cached = self:fetchCover(client, "series", series_id, last_modified)
    end
    if not cached then
        return nil, "series cover unavailable"
    end
    local fh = io.open(cached, "rb")
    if not fh then return nil, "cannot read cached cover" end
    local bytes = fh:read("*a")
    fh:close()
    if not bytes or #bytes == 0 then
        return nil, "empty cached cover"
    end
    ensureDir(series_dir)
    local ok, w_err = atomicWrite(dest, bytes)
    if not ok then return nil, w_err end
    return dest
end

-- Enforce max_bytes and max_files by evicting least-recently-used cover files from disk.
function CoverCache:evictIfNeeded()
    local list = {}
    local total_bytes = 0
    for k, e in pairs(self.entries) do
        local sz = tonumber(e.size) or 0
        total_bytes = total_bytes + sz
        list[#list + 1] = { key = k, path = e.path, size = sz, atime = tonumber(e.atime) or 0 }
    end

    if total_bytes <= self.max_bytes and #list <= self.max_files then
        return 0
    end

    -- Oldest atime first (deterministic tie-break by key)
    table.sort(list, function(a, b)
        if a.atime ~= b.atime then return a.atime < b.atime end
        return a.key < b.key
    end)

    local evicted = 0
    local count = #list
    for _, item in ipairs(list) do
        if total_bytes <= self.max_bytes and count <= self.max_files then
            break
        end
        if item.path and PathUtil.isWithinBaseDir(self.covers_dir, item.path) then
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

function CoverCache:flushIndex()
    if not self.dirty then return true end
    ensureDir(self.covers_dir)
    local ok = saveIndex(self.index_path, self.entries)
    if ok then self.dirty = false end
    return ok
end

function CoverCache:getStats()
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
        max_files = self.max_files,
        covers_dir = self.covers_dir,
    }
end

-- Truly delete ALL cached cover files on disk and reset index.
function CoverCache:clear()
    local deleted = 0
    local seen = {}

    -- Delete every tracked cover file
    for k, e in pairs(self.entries) do
        if type(e) == "table" and type(e.path) == "string" then
            if PathUtil.isWithinBaseDir(self.covers_dir, e.path) then
                if os.remove(e.path) then
                    deleted = deleted + 1
                end
                seen[e.path] = true
            end
        end
        self.entries[k] = nil
    end

    -- Also sweep any untracked .jpg / .part files directly in covers_dir when lfs is present
    local lfs = tryLfs()
    if lfs and lfs.dir then
        local ok_iter, iter, dir_obj = pcall(lfs.dir, self.covers_dir)
        if ok_iter then
            for fname in iter, dir_obj do
                if fname ~= "." and fname ~= ".." and (fname:match("%.jpg$") or fname:match("%.part$")) then
                    local full = PathUtil.safeJoin(self.covers_dir, fname)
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
    self.dirty = true
    self:flushIndex()
    return deleted
end

return CoverCache
