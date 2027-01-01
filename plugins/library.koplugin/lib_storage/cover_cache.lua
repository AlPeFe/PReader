-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Bounded LRU Thumbnail Cache & Cover Extractor
-- Every cover is scaled to THUMB_MAX_W x THUMB_MAX_H before it reaches the disk: a full-size
-- 1600x2400 page decodes to more than ImageWidget's whole 8 MB cache and used to crash the app.
-- Cover resolution priority:
--   1. Series folder cover (.cover.jpg/cover.jpg/folder.jpg...), scaled like any other
--   2. Cached thumbnail, keyed by (path, mtime, size)
--   3. EPUB: the engine's declared cover, then the archive. CBZ: the archive, then the engine.
--      Anything else (PDF, MOBI, CBR, DJVU...): the engine.
-- Files without a usable cover are remembered by the same key and not retried until they change.

local PathUtil = require("lib_common/pathutil")
local ComicInfo = require("lib_domain/comicinfo")

local ok_log, logger = pcall(require, "logger")

local CoverCache = {}
CoverCache.__index = CoverCache

CoverCache.SCHEMA_VERSION = 2
CoverCache.THUMB_MAX_W = 360
CoverCache.THUMB_MAX_H = 540
CoverCache.JPEG_QUALITY = 85

local INDEX_NAME = "_index.tsv"
local INDEX_HEADER = "PREADER-COVERS\t" .. CoverCache.SCHEMA_VERSION
-- Holds the key of the file being opened by a document engine. Still there on the next start
-- means the engine took the whole app down with it, so that file must not be tried again.
local CRASH_MARKER = "_extracting"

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

local function warn(...)
    if ok_log and logger then logger.warn("VisualLibrary covers:", ...) end
end

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

-- KOReader's image backend, or nil when running outside of it.
local function koreaderRenderer()
    local ok, RenderImage = pcall(require, "ui/renderimage")
    if ok and type(RenderImage) == "table" and RenderImage.renderImageData and RenderImage.scaleBlitBuffer then
        return RenderImage
    end
    return nil
end

local function fileAttributes(path)
    if type(path) ~= "string" or path == "" then return nil end
    local lfs = tryLfs()
    if not lfs then return nil end
    local a = lfs.attributes(path)
    if a and a.mode == "file" then return a end
    return nil
end

local function fileSize(path)
    local a = fileAttributes(path)
    return a and (a.size or 0) or nil
end

local function readFile(path, max_bytes)
    local size = fileSize(path)
    if not size or size == 0 or size > max_bytes then return nil end
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local bytes = fh:read("*a")
    fh:close()
    return bytes
end

local function atomicWrite(dest, bytes)
    local part = dest .. ".part"
    local fh, err = io.open(part, "wb")
    if not fh then return false, err end
    local ok_w, w_err = fh:write(bytes)
    local ok_c, c_err = fh:close()
    if not ok_w or not ok_c then
        os.remove(part)
        return false, w_err or c_err
    end
    local ok_rn, rn_err = os.rename(part, dest)
    if not ok_rn then
        os.remove(part)
        return false, rn_err
    end
    return true
end

-- opts: covers_dir, max_mb | max_bytes, max_files, clock_fn, renderer (false: no scaling, for tests)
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

    local max_bytes = math.max(1024, (tonumber(opts.max_mb) or 64) * 1024 * 1024)
    if opts.max_bytes then
        max_bytes = math.max(1, tonumber(opts.max_bytes))
    end

    local self = setmetatable({
        covers_dir = covers_dir,
        index_path = covers_dir .. "/" .. INDEX_NAME,
        marker_path = covers_dir .. "/" .. CRASH_MARKER,
        max_bytes = max_bytes,
        max_files = math.max(1, tonumber(opts.max_files) or 1000),
        clock_fn = opts.clock_fn or os.time,
        renderer = opts.renderer,
        _clock_seq = 0,
        entries = {}, -- [cover_key] = { path, ext, size, atime }
        failed = {},  -- [cover_key] = true
        dirty = false,
    }, CoverCache)
    self:_loadIndex()
    return self
end

function CoverCache:_renderer()
    if self.renderer == nil then
        self.renderer = koreaderRenderer() or false
    end
    return self.renderer or nil
end

function CoverCache:_now()
    self._clock_seq = self._clock_seq + 1
    return (tonumber(self.clock_fn()) or 0) * 1000 + (self._clock_seq % 1000)
end

function CoverCache:_listDir()
    local names = {}
    local lfs = tryLfs()
    if lfs and lfs.dir then
        local ok_it, iter, dir_obj = pcall(lfs.dir, self.covers_dir)
        if ok_it then
            for name in iter, dir_obj do
                if name ~= "." and name ~= ".." then names[#names + 1] = name end
            end
        end
    end
    return names
end

function CoverCache:_wipeDir()
    for _, name in ipairs(self:_listDir()) do
        local full = PathUtil.safeJoin(self.covers_dir, name)
        if full then os.remove(full) end
    end
end

-- Line-delimited index: plain data, never executed, and no LuaJIT constant limit.
function CoverCache:_loadIndex()
    local fh = io.open(self.index_path, "rb")
    local header = fh and fh:read("*l")
    if header ~= INDEX_HEADER then
        if fh then fh:close() end
        -- First run, or a cache from an older schema (it may hold unscaled covers): start clean.
        self:_wipeDir()
        self.dirty = true
        self:flushIndex()
        return
    end
    for line in fh:lines() do
        local cover_key, ext, size, atime = line:match("^C\t([^\t]+)\t(%w+)\t(%d+)\t(%d+)$")
        local full = cover_key and PathUtil.coverFilePath(self.covers_dir, cover_key, ext)
        if full then
            self.entries[cover_key] = { path = full, ext = ext, size = tonumber(size), atime = tonumber(atime) }
        else
            local failed_key = line:match("^F\t([^\t]+)$")
            if failed_key and PathUtil.isSafeCoverKey(failed_key) then
                self.failed[failed_key] = true
            end
        end
    end
    fh:close()

    local marker = io.open(self.marker_path, "rb")
    if marker then
        local cover_key = marker:read("*l")
        marker:close()
        os.remove(self.marker_path)
        if cover_key and PathUtil.isSafeCoverKey(cover_key) then
            warn("the last cover extraction crashed, skipping that file from now on")
            self.failed[cover_key] = true
            self.dirty = true
        end
    end

    -- Adopt thumbnails written after the last index flush, so the LRU limits still count them.
    for _, name in ipairs(self:_listDir()) do
        local cover_key, ext = name:match("^(%x+)%.(%w+)$")
        if cover_key and not self.entries[cover_key] then
            local full = PathUtil.coverFilePath(self.covers_dir, cover_key, ext)
            if full then
                self.entries[cover_key] = { path = full, ext = ext, size = fileSize(full) or 0, atime = self:_now() }
                self.dirty = true
            end
        end
    end
end

function CoverCache:flushIndex()
    if not self.dirty then return true end
    PathUtil.ensureDir(self.covers_dir)
    local lines = { INDEX_HEADER }
    for cover_key, e in pairs(self.entries) do
        lines[#lines + 1] = string.format("C\t%s\t%s\t%.0f\t%.0f", cover_key, e.ext, e.size or 0, e.atime or 0)
    end
    for cover_key in pairs(self.failed) do
        lines[#lines + 1] = "F\t" .. cover_key
    end
    lines[#lines + 1] = ""
    local ok, err = atomicWrite(self.index_path, table.concat(lines, "\n"))
    if ok then
        self.dirty = false
    else
        warn("cannot write index:", err)
    end
    return ok
end

function CoverCache:setLimits(max_mb, max_files)
    if max_mb then self.max_bytes = math.max(1024, tonumber(max_mb) * 1024 * 1024) end
    if max_files then self.max_files = math.max(1, tonumber(max_files)) end
    self:evictIfNeeded()
    self:flushIndex()
end

-- Cache key of a source file. It changes with the file, so a replaced book gets a new cover.
function CoverCache.keyForFile(path)
    local a = fileAttributes(path)
    if not a then return nil end
    return PathUtil.hashKey(string.format("v%d|%s|%.0f|%.0f",
        CoverCache.SCHEMA_VERSION, path, tonumber(a.modification) or 0, tonumber(a.size) or 0))
end

-- Check for a folder-level cover (.cover.jpg, cover.jpg, folder.jpg, etc.) inside `dir`.
function CoverCache:findFolderCover(dir)
    if type(dir) ~= "string" or dir == "" then return nil end
    for i = 1, #FOLDER_COVER_NAMES do
        local candidate = PathUtil.safeJoin(dir, FOLDER_COVER_NAMES[i])
        if candidate and (fileSize(candidate) or 0) > 0 then
            return candidate
        end
    end
    return nil
end

function CoverCache:_folderCoverFor(card)
    if card.type ~= "series" then return nil end
    local dirs = {}
    for dir in pairs(card.folders or {}) do dirs[#dirs + 1] = dir end
    if #dirs == 0 and card.primary_dir and card.primary_dir ~= card.root_dir then
        dirs[1] = card.primary_dir
    end
    table.sort(dirs)
    for _, dir in ipairs(dirs) do
        local found = self:findFolderCover(dir)
        if found then return found end
    end
    return nil
end

-- Lookup an already-cached cover by safe cache key (validates containment, updates LRU atime).
function CoverCache:getCoverPath(cover_key)
    if not PathUtil.isSafeCoverKey(cover_key) then
        return nil, "unsafe cover key rejected"
    end
    local entry = self.entries[cover_key]
    if not entry then return nil end
    local size = fileSize(entry.path)
    self.dirty = true
    if not size or size == 0 then
        self.entries[cover_key] = nil
        return nil
    end
    entry.atime = self:_now()
    entry.size = size
    return entry.path
end

function CoverCache:_register(cover_key, full_path, ext, size)
    self.entries[cover_key] = { path = full_path, ext = ext, size = size, atime = self:_now() }
    self.failed[cover_key] = nil
    self.dirty = true
    self:evictIfNeeded()
    return full_path
end

-- Thumbnail size for a source image: fits the bounding box, keeps the ratio, never upscales.
function CoverCache.thumbnailSize(w, h)
    local scale = math.min(1, CoverCache.THUMB_MAX_W / w, CoverCache.THUMB_MAX_H / h)
    return math.max(1, math.floor(w * scale + 0.5)), math.max(1, math.floor(h * scale + 0.5))
end

-- Scale a BlitBuffer down and store it as JPEG. Always takes ownership of `bb`.
function CoverCache:putBitmap(cover_key, bb)
    local full_path, path_err = PathUtil.coverFilePath(self.covers_dir, cover_key, "jpg")
    if not full_path then
        bb:free()
        return nil, path_err
    end
    local part = full_path .. ".part"
    local ok, err = pcall(function()
        local w, h = bb:getWidth(), bb:getHeight()
        assert(w > 0 and h > 0, "empty image")
        local tw, th = CoverCache.thumbnailSize(w, h)
        if tw ~= w or th ~= h then
            local scaled = self:_renderer():scaleBlitBuffer(bb, tw, th, false)
            assert(scaled, "scaling failed")
            if scaled ~= bb then
                bb:free()
                bb = scaled
            end
        end
        -- JPEG has no alpha channel: lay transparent covers on white instead of black
        local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
        if ok_bb and bb.getType and (bb:getType() == Blitbuffer.TYPE_BBRGB32 or bb:getType() == Blitbuffer.TYPE_BB8A) then
            local flat = Blitbuffer.new(tw, th, Blitbuffer.TYPE_BBRGB32)
            flat:fill(Blitbuffer.COLOR_WHITE)
            flat:pmulalphablitFrom(bb, 0, 0, 0, 0, tw, th)
            bb:free()
            bb = flat
        end
        PathUtil.ensureDir(self.covers_dir)
        local ok_w, w_err = bb:writeToFile(part, "jpg", CoverCache.JPEG_QUALITY)
        assert(ok_w ~= false, w_err)
        assert((fileSize(part) or 0) > 0, "empty thumbnail")
        assert(os.rename(part, full_path))
    end)
    bb:free()
    if not ok then
        os.remove(part)
        return nil, err
    end
    return self:_register(cover_key, full_path, "jpg", fileSize(full_path) or 0)
end

-- Store encoded image bytes. Inside KOReader they are decoded and scaled first; without an image
-- backend (plain LuaJIT) the validated bytes are stored as they are.
function CoverCache:putCover(cover_key, bytes, ext)
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, "empty cover bytes"
    end
    if not PathUtil.isSafeCoverKey(cover_key) then
        return nil, "unsafe cover key rejected"
    end
    local w, h = ComicInfo.imageDimensions(bytes)
    if w and w * h > ComicInfo.MAX_COVER_PIXELS then
        return nil, "image dimensions exceed safety limit"
    end

    local renderer = self:_renderer()
    if renderer then
        local ok, bb = pcall(renderer.renderImageData, renderer, bytes, #bytes)
        if not ok or not bb then
            return nil, "cannot decode image"
        end
        return self:putBitmap(cover_key, bb)
    end

    ext = (ext or ComicInfo.detectImageFormat(bytes) or "jpg"):lower()
    local full_path, path_err = PathUtil.coverFilePath(self.covers_dir, cover_key, ext)
    if not full_path then
        return nil, path_err
    end
    PathUtil.ensureDir(self.covers_dir)
    local ok, err = atomicWrite(full_path, bytes)
    if not ok then
        return nil, err
    end
    return self:_register(cover_key, full_path, ext, #bytes)
end

function CoverCache:_fromArchive(cover_key, path)
    local bytes, ext = ComicInfo.extractCoverImage(path)
    if not bytes then return nil end
    return self:putCover(cover_key, bytes, ext)
end

-- Ask the document engine for the cover (for EPUB this is the one declared in the OPF).
function CoverCache:_fromDocument(cover_key, path)
    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    if not ok_dr or type(DocumentRegistry) ~= "table" or not DocumentRegistry.openDocument then
        return nil
    end

    atomicWrite(self.marker_path, cover_key .. "\n")
    local saved
    local ok, err = pcall(function()
        local provider = DocumentRegistry.getProvider and DocumentRegistry:getProvider(path) or nil
        if provider then
            -- Resets the engine's per-format flags, which a previously opened book may have changed
            local ok_ui, ReaderUI = pcall(require, "apps/reader/readerui")
            if ok_ui and type(ReaderUI) == "table" and ReaderUI.extendProvider then
                provider = ReaderUI:extendProvider(path, provider)
            end
        end
        local doc = DocumentRegistry:openDocument(path, provider)
        if not doc then return end
        local ok_cover, bb = pcall(function()
            if doc.is_locked then return nil end
            -- crengine crashes when queried about a document it could not load
            if doc.loadDocument and not doc:loadDocument(false) then return nil end
            return doc.getCoverPageImage and doc:getCoverPageImage() or nil
        end)
        pcall(doc.close, doc)
        if ok_cover and bb then
            local put_err
            saved, put_err = self:putBitmap(cover_key, bb)
            if not saved then warn("cannot store cover of", path, put_err) end
        end
    end)
    os.remove(self.marker_path)
    if not ok then warn("engine failed on", path, err) end
    return saved
end

-- True when the file is open right now: loading it a second time would disturb the reader.
local function isOpenInReader(path)
    local ok, DocumentRegistry = pcall(require, "document/documentregistry")
    return ok and type(DocumentRegistry) == "table" and type(DocumentRegistry.registry) == "table"
        and DocumentRegistry.registry[path] ~= nil
end

function CoverCache:_extract(cover_key, path, opts)
    local ext = PathUtil.extension(path)
    local use_engine = not opts.skip_document_registry
    if ext == "epub" then
        return use_engine and self:_fromDocument(cover_key, path) or self:_fromArchive(cover_key, path)
    elseif ext == "cbz" then
        return self:_fromArchive(cover_key, path) or (use_engine and self:_fromDocument(cover_key, path)) or nil
    end
    return use_engine and self:_fromDocument(cover_key, path) or nil
end

-- Resolve the thumbnail of a series, book or chapter card.
-- opts: cache_only (never extract), force (discard the cached one), skip_folder_cover, skip_document_registry
-- Returns the path, or `nil, true` when an extraction is worth trying (cache_only lookups).
function CoverCache:resolveCover(card, opts)
    opts = opts or {}
    if type(card) ~= "table" then return nil end
    local pending = false

    local function fromSource(path, extract)
        local cover_key = CoverCache.keyForFile(path)
        if not cover_key then return nil end
        if opts.force then
            self.failed[cover_key] = nil
        else
            local cached = self:getCoverPath(cover_key)
            if cached then return cached end
            if self.failed[cover_key] then return nil end
        end
        if opts.cache_only then
            pending = true
            return nil
        end
        if isOpenInReader(path) then return nil end
        local saved = extract(cover_key)
        if not saved then
            self.failed[cover_key] = true
            self.dirty = true
        end
        return saved
    end

    if not opts.skip_folder_cover then
        local folder_cover = self:_folderCoverFor(card)
        if folder_cover then
            if not self:_renderer() then return folder_cover end
            local found = fromSource(folder_cover, function(cover_key)
                return self:putCover(cover_key, readFile(folder_cover, ComicInfo.MAX_COVER_BYTES))
            end)
            if found then return found end
            if pending then return nil, true end
        end
    end

    local path = card.representative_path or card.path
    if type(path) ~= "string" or path == "" then return nil end
    local found = fromSource(path, function(cover_key) return self:_extract(cover_key, path, opts) end)
    return found, (not found and pending) or nil
end

-- Enforce max_bytes and max_files by evicting least-recently-used cover files from disk.
function CoverCache:evictIfNeeded()
    local list = {}
    local total_bytes = 0
    for cover_key, e in pairs(self.entries) do
        total_bytes = total_bytes + (e.size or 0)
        list[#list + 1] = { id = cover_key, path = e.path, size = e.size or 0, atime = e.atime or 0 }
    end
    if total_bytes <= self.max_bytes and #list <= self.max_files then
        return 0
    end

    table.sort(list, function(a, b)
        if a.atime ~= b.atime then return a.atime < b.atime end
        return a.id < b.id
    end)

    local evicted = 0
    for _, item in ipairs(list) do
        if total_bytes <= self.max_bytes and #list - evicted <= self.max_files then
            break
        end
        if PathUtil.isWithinBaseDir(self.covers_dir, item.path) then
            os.remove(item.path)
        end
        self.entries[item.id] = nil
        total_bytes = total_bytes - item.size
        evicted = evicted + 1
        self.dirty = true
    end
    return evicted
end

function CoverCache:getStats()
    local count, total_bytes = 0, 0
    for _, e in pairs(self.entries) do
        count = count + 1
        total_bytes = total_bytes + (e.size or 0)
    end
    return {
        files = count,
        bytes = total_bytes,
        max_files = self.max_files,
        max_bytes = self.max_bytes,
    }
end

-- Delete every cached cover from disk and forget failed files, so all of them are tried again.
function CoverCache:clear()
    local removed = self:getStats().files
    for _, e in pairs(self.entries) do
        if PathUtil.isWithinBaseDir(self.covers_dir, e.path) then
            os.remove(e.path)
        end
    end
    self.entries = {}
    self.failed = {}
    self:_wipeDir()
    self.dirty = true
    self:flushIndex()
    return removed
end

return CoverCache
