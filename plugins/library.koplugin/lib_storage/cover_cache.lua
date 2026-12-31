-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Bounded LRU Cover Extractor & Cache
-- Cover resolution priority:
--   1. Series/book folder cover (.cover.jpg/.cover.png/cover.jpg/cover.png/folder.jpg/folder.png)
--   2. Cached thumbnail in <cacheDir>/preader_library_covers/<safe_hash>.<ext>
--   3. KOReader DocumentRegistry thumbnail (when running inside KOReader)
--   4. Safe pure-Lua/zlib first-image extraction from CBZ / EPUB
-- Strict canonical path containment + bounded LRU disk eviction (max_mb & max_files).

local PathUtil = require("lib_common/pathutil")
local ComicInfo = require("lib_domain/comicinfo")

local CoverCache = {}
CoverCache.__index = CoverCache

local FOLDER_COVER_NAMES = {
    ".cover.jpg",
    ".cover.png",
    "cover.jpg",
    "cover.png",
    "folder.jpg",
    "folder.png",
    "Cover.jpg",
    "Cover.png",
    "Folder.jpg",
}

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

local function fileSize(path)
    if type(path) ~= "string" or path == "" then return nil end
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

-- Sandboxed index loader: text-only ("t") + empty env ({}) + setfenv + ESC bytecode guard.
local function safeLoadIndex(path)
    if type(path) ~= "string" or path == "" then return {} end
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
                "  [%q] = { path = %q, ext = %q, size = %d, atime = %d },\n",
                k,
                tostring(e.path or ""),
                tostring(e.ext or "jpg"),
                math.floor(tonumber(e.size) or 0),
                math.floor(tonumber(e.atime) or 0)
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
            covers_dir = base .. "/preader_library_covers"
        else
            covers_dir = "./preader_library_covers"
        end
    end

    PathUtil.ensureDir(covers_dir)
    local index_path = covers_dir .. "/_index.lua"

    local max_bytes = math.max(1024, (tonumber(opts.max_mb) or 64) * 1024 * 1024)
    if opts.max_bytes then
        max_bytes = math.max(1, tonumber(opts.max_bytes))
    end

    local self = setmetatable({
        covers_dir = covers_dir,
        index_path = index_path,
        max_bytes = max_bytes,
        max_files = math.max(1, tonumber(opts.max_files) or 1000),
        clock_fn = opts.clock_fn or os.time,
        _clock_seq = 0,
        entries = safeLoadIndex(index_path),
        dirty = false,
    }, CoverCache)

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
    self:flushIndex()
end

-- Check for a folder-level cover (.cover.jpg, cover.jpg, folder.jpg, etc.) inside `dir`.
function CoverCache:findFolderCover(dir)
    if type(dir) ~= "string" or dir == "" then return nil end
    for i = 1, #FOLDER_COVER_NAMES do
        local candidate = PathUtil.safeJoin(dir, FOLDER_COVER_NAMES[i])
        if candidate then
            local sz = fileSize(candidate)
            if sz and sz > 0 then
                return candidate
            end
        end
    end
    return nil
end

-- Lookup an already-cached cover by safe cache key (validates containment, updates LRU atime).
function CoverCache:getCoverPath(key)
    if not PathUtil.isSafeCoverKey(key) then
        return nil, "unsafe cover key rejected"
    end
    local entry = self.entries[key]
    local ext = (type(entry) == "table" and entry.ext) or "jpg"
    local full_path, key_or_err = PathUtil.coverFilePath(self.covers_dir, key, ext)
    if not full_path then
        return nil, key_or_err
    end
    local sz = fileSize(full_path)
    if sz and sz > 0 then
        if entry then
            entry.atime = self:_now()
            entry.size = sz
        else
            self.entries[key] = {
                path = full_path,
                ext = ext,
                size = sz,
                atime = self:_now(),
            }
        end
        self.dirty = true
        return full_path
    end
    if entry then
        self.entries[key] = nil
        self.dirty = true
    end
    return nil
end

-- Store raw cover image bytes into cache with containment validation, atomic write, and LRU eviction.
function CoverCache:putCover(key, bytes, ext)
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, "empty cover bytes"
    end
    ext = ext or ComicInfo.detectImageFormat(bytes) or "jpg"
    local full_path, key_or_err = PathUtil.coverFilePath(self.covers_dir, key, ext)
    if not full_path then
        return nil, key_or_err
    end
    PathUtil.ensureDir(self.covers_dir)
    local ok, err = atomicWrite(full_path, bytes)
    if not ok then
        return nil, err
    end
    self.entries[key_or_err] = {
        path = full_path,
        ext = ext:lower(),
        size = #bytes,
        atime = self:_now(),
    }
    self.dirty = true
    self:evictIfNeeded()
    self:flushIndex()
    return full_path
end

-- Try KOReader's DocumentRegistry thumbnail extractor safely (when running inside KOReader).
function CoverCache:extractViaDocumentRegistry(key, filepath)
    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    if not ok_dr or not DocumentRegistry or not DocumentRegistry.openDocument then
        return nil
    end
    local full_path = PathUtil.coverFilePath(self.covers_dir, key, "jpg")
    if not full_path then return nil end

    local doc = nil
    local ok_open, opened = pcall(DocumentRegistry.openDocument, DocumentRegistry, filepath)
    if ok_open and opened then
        doc = opened
    else
        return nil
    end

    local saved_path = nil
    local ok_cov, bb = pcall(function()
        if doc.getCoverPageImage then
            return doc:getCoverPageImage()
        end
        return nil
    end)

    if ok_cov and bb then
        pcall(function()
            PathUtil.ensureDir(self.covers_dir)
            local part = full_path .. ".part"
            if bb.writeToFile then
                bb:writeToFile(part, "jpg", 82)
            end
            local sz = fileSize(part)
            if sz and sz > 0 and os.rename(part, full_path) then
                self.entries[key] = {
                    path = full_path,
                    ext = "jpg",
                    size = sz,
                    atime = self:_now(),
                }
                self.dirty = true
                self:evictIfNeeded()
                self:flushIndex()
                saved_path = full_path
            else
                os.remove(part)
            end
        end)
        pcall(function()
            if bb.free then bb:free() end
        end)
    end

    pcall(function()
        if doc.close then doc:close() end
    end)

    return saved_path
end

-- Resolve cover path for a Series Card or Book Card using the full priority chain:
--   1. Folder cover (.cover.jpg / cover.jpg / folder.jpg ...)
--   2. Existing cached cover in preader_library_covers/<hash>.<ext>
--   3. Safe CBZ/EPUB direct first-image extraction (fast, zero-crengine overhead!)
--   4. KOReader DocumentRegistry fallback (PDF/MOBI/FB2/DJVU/CBR...)
function CoverCache:resolveCover(card, opts)
    opts = opts or {}
    if type(card) ~= "table" then return nil end

    local rep_path = card.representative_path or card.path
    local key = card.cover_key or PathUtil.hashKey(card.id or rep_path or card.title or "")

    -- 1. Folder cover (for series cards, or books in dedicated folder with .cover.jpg)
    if not opts.skip_folder_cover then
        if type(card.folders) == "table" then
            for dir in pairs(card.folders) do
                local fc = self:findFolderCover(dir)
                if fc then return fc end
            end
        end
        if card.type == "series" and card.primary_dir then
            local fc = self:findFolderCover(card.primary_dir)
            if fc then return fc end
        end
    end

    -- 2. Cached cover lookup
    if not opts.force then
        local cached = self:getCoverPath(key)
        if cached then return cached end
    end

    if opts.cache_only or type(rep_path) ~= "string" or rep_path == "" then
        return nil
    end

    -- 3. Fast safe CBZ / EPUB extraction (no full document engine boot needed!)
    local ext = PathUtil.extension(rep_path)
    if ext == "cbz" or ext == "epub" then
        local bytes, img_ext = ComicInfo.extractCoverImage(rep_path)
        if bytes and img_ext then
            local saved = self:putCover(key, bytes, img_ext)
            if saved then return saved end
        end
    end

    -- 4. KOReader DocumentRegistry fallback (PDF, MOBI, AZW3, CBR, DJVU, etc.)
    if not opts.skip_document_registry then
        local saved = self:extractViaDocumentRegistry(key, rep_path)
        if saved then return saved end
    end

    return nil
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
        if type(item.path) == "string" and item.path ~= "" then
            local ok_within = PathUtil.isWithinBaseDir(self.covers_dir, item.path)
            if ok_within then
                os.remove(item.path)
            end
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
    PathUtil.ensureDir(self.covers_dir)
    local ok = saveIndex(self.index_path, self.entries)
    if ok then self.dirty = false end
    return ok
end

function CoverCache:getStats()
    local count = 0
    local total_bytes = 0
    for _, e in pairs(self.entries) do
        count = count + 1
        total_bytes = total_bytes + (tonumber(e.size) or 0)
    end
    return {
        files = count,
        bytes = total_bytes,
        max_files = self.max_files,
        max_bytes = self.max_bytes,
    }
end

-- Truly delete all cached cover files from disk and reset index.
function CoverCache:clear()
    local removed = 0
    for k, e in pairs(self.entries) do
        if type(e) == "table" and type(e.path) == "string" and e.path ~= "" then
            local ok_within = PathUtil.isWithinBaseDir(self.covers_dir, e.path)
            if ok_within then
                os.remove(e.path)
                removed = removed + 1
            end
        end
        self.entries[k] = nil
    end
    -- Also sweep any orphaned files inside covers_dir
    local lfs = tryLfs()
    if lfs and lfs.dir then
        local ok_it, iter, dir_obj = pcall(lfs.dir, self.covers_dir)
        if ok_it then
            for name in iter, dir_obj do
                if name ~= "." and name ~= ".." and name ~= "_index.lua" then
                    local full = PathUtil.safeJoin(self.covers_dir, name)
                    if full then os.remove(full) end
                end
            end
        end
    end
    self.dirty = true
    self:flushIndex()
    return removed
end

return CoverCache
