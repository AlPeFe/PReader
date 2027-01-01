-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Isolated Persistent Metadata, Book Index & Dirty Sync Store
-- Stored in <settingsDir>/komga_cache.lua, loaded strictly via sandboxed loadfile("t", {}).
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local L10n = require("common/l10n")

local CacheStore = {}
CacheStore.__index = CacheStore

local CURRENT_VERSION = 2

local function emptyState()
    return {
        version = CURRENT_VERSION,
        libraries = {},      -- [id] = { id, name }
        series = {},         -- [id] = { id, libraryId, title, readingDirection, booksCount, ... }
        books = {},          -- [id] = { id, seriesId, libraryId, seriesTitle, name, title, number, sort, extension, mediaType, pagesCount, completed, inProgress, page, readDate, last_read_at, progress_at, local_path, next_id, next_checked }
        path_to_book = {},   -- [local_path] = book_id
        dirty_progress = {}, -- [book_id] = { book_id, page, total_pages, completed, updated_at }
        download_queue = {}, -- array of serialized queue items
        subscriptions = {},  -- [series_id] = { series_id, title, subscribed_at, last_synced_at }
        feeds = {},          -- [name] = { ids = { ... }, updated_at } (last server suggestions, e.g. "on_deck")
    }
end

-- Parse ISO-8601 timestamp ("2026-01-02T12:00:00Z") into a comparable numeric epoch (UTC, pure Lua).
local function parseIsoTimestamp(iso)
    if type(iso) ~= "string" or #iso < 19 then return 0 end
    local y, mo, d, h, mi, s = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)")
    if not y then return 0 end
    -- Komga timestamps are UTC while os.time() reads local time: count civil days instead.
    local year, month, day = tonumber(y), tonumber(mo), tonumber(d)
    if month < 1 or month > 12 or day < 1 or day > 31 then return 0 end
    if month <= 2 then year = year - 1 end
    local era = math.floor(year / 400)
    local yoe = year - era * 400
    local doy = math.floor((153 * (month + (month > 2 and -3 or 9)) + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
end

CacheStore.parseTimestamp = parseIsoTimestamp

local function isRegularFile(path)
    if type(path) ~= "string" or path == "" then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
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
        -- Sort keys deterministically for clean diffs and stable serialization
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

-- Safe sandboxed loader: text chunks ONLY ("t") with an empty environment ({}) + bytecode guard.
local function safeLoadTable(path)
    if type(path) ~= "string" or path == "" then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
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
        return nil, ok and "not a table" or data
    end
    return data
end

local function ensureParentDir(filepath)
    local dir = filepath:match("^(.*)/[^/]+$")
    if not dir or dir == "" then return end
    local ok_util, util = pcall(require, "util")
    if ok_util and util and util.makePath then
        pcall(util.makePath, dir)
    end
end

function CacheStore.open(opts)
    opts = opts or {}
    local path = opts.path
    if not path then
        local ok_ds, DataStorage = pcall(require, "datastorage")
        if ok_ds and DataStorage and DataStorage.getSettingsDir then
            path = DataStorage:getSettingsDir() .. "/komga_cache.lua"
        end
    end

    local self = setmetatable({
        path = path,
        data = emptyState(),
        dirty = false,
    }, CacheStore)

    self:load()
    return self
end

-- One store for the whole session. FileManager and ReaderUI each build their own plugin instance;
-- two independent copies of the same file would overwrite each other's downloads and progress.
local shared_store = nil

function CacheStore.shared()
    if not shared_store then
        shared_store = CacheStore.open()
    end
    return shared_store
end

function CacheStore:load()
    local loaded = self.path and safeLoadTable(self.path) or nil
    local base = emptyState()
    if type(loaded) == "table" then
        if type(loaded.libraries) == "table" then base.libraries = loaded.libraries end
        if type(loaded.series) == "table" then base.series = loaded.series end
        if type(loaded.books) == "table" then base.books = loaded.books end
        if type(loaded.path_to_book) == "table" then base.path_to_book = loaded.path_to_book end
        if type(loaded.dirty_progress) == "table" then base.dirty_progress = loaded.dirty_progress end
        if type(loaded.download_queue) == "table" then base.download_queue = loaded.download_queue end
        if type(loaded.subscriptions) == "table" then base.subscriptions = loaded.subscriptions end
        if type(loaded.feeds) == "table" then base.feeds = loaded.feeds end
    end
    self.data = base
    self.dirty = false
    return self.data
end

function CacheStore:flush()
    if not self.path then return true end
    ensureParentDir(self.path)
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

-- Libraries
function CacheStore:recordLibraries(libs)
    if type(libs) ~= "table" then return end
    local changed = false
    for _, lib in ipairs(libs) do
        if type(lib) == "table" and type(lib.id) == "string" and lib.id ~= "" then
            self.data.libraries[lib.id] = {
                id = lib.id,
                name = tostring(lib.name or lib.id),
            }
            changed = true
        end
    end
    if changed then self.dirty = true end
end

function CacheStore:getLibraries()
    local out = {}
    for _, lib in pairs(self.data.libraries) do
        out[#out + 1] = lib
    end
    table.sort(out, function(a, b) return (a.name or "") < (b.name or "") end)
    return out
end

function CacheStore:getLibraryName(library_id)
    local lib = library_id and self.data.libraries[library_id]
    return lib and lib.name or nil
end

function CacheStore:getLibraryNameMap()
    local map = {}
    for id, lib in pairs(self.data.libraries) do
        map[id] = lib.name
    end
    return map
end

-- Series
function CacheStore:recordSeries(s)
    if type(s) ~= "table" or type(s.id) ~= "string" or s.id == "" then return end
    local prev = self.data.series[s.id] or {}
    self.data.series[s.id] = {
        id = s.id,
        libraryId = (s.libraryId ~= nil and s.libraryId ~= "") and s.libraryId or (prev.libraryId or ""),
        title = (s.title ~= nil and s.title ~= "") and s.title or (prev.title or L10n.t("Untitled")),
        summary = (s.summary ~= nil and s.summary ~= "") and s.summary or (prev.summary or ""),
        status = (s.status ~= nil and s.status ~= "") and s.status or (prev.status or ""),
        readingDirection = (s.readingDirection ~= nil and s.readingDirection ~= "") and s.readingDirection or (prev.readingDirection or ""),
        booksCount = tonumber(s.booksCount) or prev.booksCount or 0,
        booksReadCount = tonumber(s.booksReadCount) or prev.booksReadCount or 0,
        booksUnreadCount = tonumber(s.booksUnreadCount) or prev.booksUnreadCount or 0,
        booksInProgressCount = tonumber(s.booksInProgressCount) or prev.booksInProgressCount or 0,
        lastModified = (s.lastModified ~= nil and s.lastModified ~= "") and s.lastModified or (prev.lastModified or ""),
        oneshot = s.oneshot == true or prev.oneshot == true,
    }
    self.dirty = true
end

function CacheStore:recordSeriesList(list)
    if type(list) ~= "table" then return end
    for _, s in ipairs(list) do
        self:recordSeries(s)
    end
end

function CacheStore:getSeries(series_id)
    return series_id and self.data.series[series_id] or nil
end

function CacheStore:getAllSeries()
    local out = {}
    for _, s in pairs(self.data.series) do
        out[#out + 1] = s
    end
    table.sort(out, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
    return out
end

-- Books
function CacheStore:recordBook(b)
    if type(b) ~= "table" or type(b.id) ~= "string" or b.id == "" then return end
    local prev = self.data.books[b.id] or {}
    local read_date = (type(b.readProgress) == "table" and type(b.readProgress.readDate) == "string" and b.readProgress.readDate ~= "" and b.readProgress.readDate)
        or (type(b.readDate) == "string" and b.readDate ~= "" and b.readDate)
        or prev.readDate or ""
    local parsed_read_ts = parseIsoTimestamp(read_date)
    local prev_ts = tonumber(prev.last_read_at) or 0
    local incoming_ts = tonumber(b.last_read_at) or 0
    local last_read_at = math.max(prev_ts, incoming_ts, parsed_read_ts)

    -- Progress made on this device and not yet uploaded wins over an older server listing.
    local unsynced = self.data.dirty_progress[b.id]
    if unsynced and parsed_read_ts > (tonumber(unsynced.updated_at) or 0) then
        self.data.dirty_progress[b.id] = nil
        unsynced = nil
    end
    -- Same rule once uploaded: a listing whose own date is older than what was read here is stale.
    -- Without a date the server means "unread", which is accepted.
    local own_date = type(b.readProgress) == "table" and b.readProgress.readDate or b.readDate
    local own_ts = type(own_date) == "string" and own_date ~= "" and parseIsoTimestamp(own_date) or 0
    local stale = own_ts > 0 and (tonumber(prev.progress_at) or 0) > own_ts
    if (unsynced or stale) and b ~= prev then
        local merged = {}
        for k, v in pairs(b) do merged[k] = v end
        merged.completed = prev.completed == true
        merged.inProgress = prev.inProgress == true
        merged.page = prev.page
        b = merged
    end

    local entry = {
        id = b.id,
        seriesId = (b.seriesId ~= nil and b.seriesId ~= "") and b.seriesId or (prev.seriesId or ""),
        libraryId = (b.libraryId ~= nil and b.libraryId ~= "") and b.libraryId or (prev.libraryId or ""),
        seriesTitle = (b.seriesTitle ~= nil and b.seriesTitle ~= "") and b.seriesTitle or (prev.seriesTitle or ""),
        name = (b.name ~= nil and b.name ~= "") and b.name or (prev.name or ""),
        title = (b.title ~= nil and b.title ~= "") and b.title or (prev.title or ""),
        number = (b.number ~= nil and b.number ~= "") and tostring(b.number) or (prev.number or ""),
        sort = tonumber(b.sort) or prev.sort or 0,
        extension = (b.extension ~= nil and b.extension ~= "") and b.extension or (prev.extension or ".cbz"),
        mediaType = (b.mediaType ~= nil and b.mediaType ~= "") and b.mediaType or (prev.mediaType or ""),
        pagesCount = tonumber(b.pagesCount) or prev.pagesCount or 0,
        completed = (b.completed ~= nil) and (b.completed == true) or (prev.completed == true),
        inProgress = (b.inProgress ~= nil) and (b.inProgress == true) or (prev.inProgress == true),
        page = tonumber(b.page) or prev.page or 0,
        readDate = read_date,
        last_read_at = last_read_at,
        progress_at = tonumber(prev.progress_at),
        sizeBytes = tonumber(b.sizeBytes) or prev.sizeBytes,
        lastModified = (b.lastModified ~= nil and b.lastModified ~= "") and b.lastModified or (prev.lastModified or ""),
        oneshot = b.oneshot == true or prev.oneshot == true,
        local_path = b.local_path or prev.local_path,
        next_id = prev.next_id,
        next_checked = prev.next_checked,
    }
    self.data.books[b.id] = entry
    if entry.local_path and entry.local_path ~= "" then
        self.data.path_to_book[entry.local_path] = b.id
    end
    self.dirty = true
    return entry
end

-- Record a list of books (and automatically link consecutive next_id within the same series when sorted!).
function CacheStore:recordBooks(list, link_sequential)
    if type(list) ~= "table" then return end
    for _, b in ipairs(list) do
        self:recordBook(b)
    end
    if link_sequential and #list > 1 then
        local sorted = {}
        for _, b in ipairs(list) do
            if type(b) == "table" and b.id then sorted[#sorted + 1] = b end
        end
        table.sort(sorted, function(a, b)
            return (tonumber(a.sort) or 0) < (tonumber(b.sort) or 0)
        end)
        for i = 1, #sorted do
            local cur = self.data.books[sorted[i].id]
            if cur then
                if i < #sorted and sorted[i].seriesId == sorted[i + 1].seriesId then
                    cur.next_id = sorted[i + 1].id
                    cur.next_checked = os.time()
                elseif i == #sorted then
                    cur.next_id = false
                    cur.next_checked = os.time()
                end
            end
        end
        self.dirty = true
    end
end

function CacheStore:getBook(book_id)
    return book_id and self.data.books[book_id] or nil
end

function CacheStore:getBooksInSeries(series_id)
    local out = {}
    if type(series_id) ~= "string" or series_id == "" then return out end
    for _, b in pairs(self.data.books) do
        if b.seriesId == series_id then
            out[#out + 1] = b
        end
    end
    table.sort(out, function(a, b)
        local sa, sb = tonumber(a.sort) or 0, tonumber(b.sort) or 0
        if sa ~= sb then return sa < sb end
        return tostring(a.id) < tostring(b.id)
    end)
    return out
end

function CacheStore:setLocalPath(book_id, local_path, book_meta)
    if type(book_id) ~= "string" or book_id == "" then return end
    if book_meta then
        self:recordBook(book_meta)
    end
    local entry = self.data.books[book_id] or { id = book_id }
    if entry.local_path and entry.local_path ~= local_path then
        self.data.path_to_book[entry.local_path] = nil
    end
    entry.local_path = local_path
    self.data.books[book_id] = entry
    if local_path and local_path ~= "" then
        self.data.path_to_book[local_path] = book_id
    end
    self.dirty = true
end

function CacheStore:clearLocalPath(book_id)
    local entry = book_id and self.data.books[book_id]
    if not entry then return end
    if entry.local_path then
        self.data.path_to_book[entry.local_path] = nil
        entry.local_path = nil
        self.dirty = true
    end
end

function CacheStore:getLocalPath(book_id)
    local entry = book_id and self.data.books[book_id]
    if entry and type(entry.local_path) == "string" and isRegularFile(entry.local_path) then
        return entry.local_path
    end
    return nil
end

function CacheStore:getBookIdByPath(filepath)
    if type(filepath) ~= "string" or filepath == "" then return nil end
    return self.data.path_to_book[filepath]
end

function CacheStore:recordNext(book_id, next_book)
    if type(book_id) ~= "string" or book_id == "" then return end
    local entry = self.data.books[book_id] or { id = book_id }
    if type(next_book) == "table" and type(next_book.id) == "string" then
        self:recordBook(next_book)
        entry.next_id = next_book.id
    else
        entry.next_id = false
    end
    entry.next_checked = os.time()
    self.data.books[book_id] = entry
    self.dirty = true
end

-- Returns next book record, false if known to be last chapter, or nil if unknown.
function CacheStore:getNext(book_id)
    local entry = book_id and self.data.books[book_id]
    if not entry then return nil end
    if entry.next_id == false then return false end
    if type(entry.next_id) == "string" then
        return self.data.books[entry.next_id]
    end
    return nil
end

function CacheStore:updateBookProgress(book_id, page, completed, read_at)
    local entry = book_id and self.data.books[book_id]
    if not entry then return end
    entry.page = tonumber(page) or 0
    entry.completed = completed == true
    entry.inProgress = (not entry.completed) and entry.page > 0
    local when = tonumber(read_at) or os.time()
    entry.progress_at = when
    if entry.page > 0 or entry.completed then
        entry.last_read_at = when
    end
    self.dirty = true
end

function CacheStore:recordLastOpened(book_id, timestamp)
    local entry = book_id and self.data.books[book_id]
    if not entry then return false end
    entry.last_read_at = tonumber(timestamp) or os.time()
    self.dirty = true
    return true
end

-- Return all cached books that have reading activity, sorted most-recently-read first.
function CacheStore:getRecentReadBooks()
    local list = {}
    for _, b in pairs(self.data.books) do
        local ts = tonumber(b.last_read_at) or 0
        if b.inProgress or b.completed or ts > 0 or (type(b.readDate) == "string" and b.readDate ~= "") then
            list[#list + 1] = b
        end
    end
    table.sort(list, function(a, b)
        local ta, tb = tonumber(a.last_read_at) or 0, tonumber(b.last_read_at) or 0
        if ta ~= tb then return ta > tb end
        local da, db = tostring(a.readDate or ""), tostring(b.readDate or "")
        if da ~= db then return da > db end
        local sa, sb = tonumber(a.sort) or 0, tonumber(b.sort) or 0
        if sa ~= sb then return sa > sb end
        return tostring(a.id) < tostring(b.id)
    end)
    return list
end

-- Series Subscriptions (persisted across restarts & metadata clears!)
function CacheStore:subscribeSeries(series_id, series_meta)
    if type(series_id) ~= "string" or series_id == "" then return false end
    if type(series_meta) == "table" and series_meta.id == series_id then
        self:recordSeries(series_meta)
    end
    local prev = self.data.subscriptions[series_id] or {}
    local cached_s = self.data.series[series_id]
    local title = (type(series_meta) == "table" and series_meta.title)
        or (cached_s and cached_s.title)
        or prev.title
        or ""
    self.data.subscriptions[series_id] = {
        series_id = series_id,
        title = title,
        subscribed_at = tonumber(prev.subscribed_at) or os.time(),
        last_synced_at = tonumber(prev.last_synced_at) or 0,
    }
    self.dirty = true
    return true
end

function CacheStore:unsubscribeSeries(series_id)
    if type(series_id) ~= "string" or series_id == "" then return false end
    if self.data.subscriptions[series_id] ~= nil then
        self.data.subscriptions[series_id] = nil
        self.dirty = true
        return true
    end
    return false
end

function CacheStore:isSubscribed(series_id)
    if type(series_id) ~= "string" or series_id == "" then return false end
    return self.data.subscriptions[series_id] ~= nil
end

function CacheStore:getSubscribedSeriesIds()
    local entries = {}
    for sid, sub in pairs(self.data.subscriptions) do
        local s = self.data.series[sid]
        entries[#entries + 1] = {
            id = sid,
            title = (s and s.title) or (type(sub) == "table" and sub.title) or sid,
        }
    end
    table.sort(entries, function(a, b)
        local ta, tb = (a.title or ""):lower(), (b.title or ""):lower()
        if ta ~= tb then return ta < tb end
        return a.id < b.id
    end)
    local ids = {}
    for i, e in ipairs(entries) do
        ids[i] = e.id
    end
    return ids
end

function CacheStore:getSubscribedSeries()
    local ids = self:getSubscribedSeriesIds()
    local out = {}
    for _, sid in ipairs(ids) do
        local s = self.data.series[sid]
        local sub = self.data.subscriptions[sid]
        if s then
            out[#out + 1] = s
        else
            out[#out + 1] = {
                id = sid,
                title = (type(sub) == "table" and sub.title ~= "" and sub.title) or sid,
                booksCount = 0,
                booksReadCount = 0,
                booksUnreadCount = 0,
                booksInProgressCount = 0,
            }
        end
    end
    return out
end

function CacheStore:markSubscriptionSynced(series_id, timestamp)
    local sub = series_id and self.data.subscriptions[series_id]
    if type(sub) == "table" then
        sub.last_synced_at = tonumber(timestamp) or os.time()
        self.dirty = true
        return true
    end
    return false
end

-- Offline Library discovery: returns series that have >= 1 downloaded file existing on disk,
-- with live downloadedCount and local chapters list! Works 100% offline.
function CacheStore:getDownloadedSeries()
    local by_series = {}
    for _, b in pairs(self.data.books) do
        if type(b.local_path) == "string" and isRegularFile(b.local_path) then
            local sid = (b.seriesId and b.seriesId ~= "") and b.seriesId or ("local_" .. (b.seriesTitle or ""))
            local group = by_series[sid]
            if not group then
                local cached_s = self.data.series[sid]
                group = {
                    id = sid,
                    title = (cached_s and cached_s.title) or (b.seriesTitle ~= "" and b.seriesTitle) or L10n.t("Downloaded manga"),
                    libraryId = (cached_s and cached_s.libraryId) or b.libraryId or "",
                    readingDirection = (cached_s and cached_s.readingDirection) or "",
                    booksCount = (cached_s and cached_s.booksCount) or 0,
                    booksReadCount = (cached_s and cached_s.booksReadCount) or 0,
                    booksUnreadCount = (cached_s and cached_s.booksUnreadCount) or 0,
                    booksInProgressCount = (cached_s and cached_s.booksInProgressCount) or 0,
                    lastModified = (cached_s and cached_s.lastModified) or "",
                    summary = (cached_s and cached_s.summary) or "",
                    downloadedCount = 0,
                    downloadedBooks = {},
                }
                by_series[sid] = group
            end
            group.downloadedCount = group.downloadedCount + 1
            group.downloadedBooks[#group.downloadedBooks + 1] = b
        end
    end

    local list = {}
    for _, g in pairs(by_series) do
        table.sort(g.downloadedBooks, function(a, b)
            return (tonumber(a.sort) or 0) < (tonumber(b.sort) or 0)
        end)
        if g.booksCount < g.downloadedCount then
            g.booksCount = g.downloadedCount
        end
        list[#list + 1] = g
    end
    table.sort(list, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
    return list
end

function CacheStore:countDownloadedInSeries(series_id)
    local count = 0
    if type(series_id) ~= "string" or series_id == "" then return 0 end
    for _, b in pairs(self.data.books) do
        if b.seriesId == series_id and type(b.local_path) == "string" and isRegularFile(b.local_path) then
            count = count + 1
        end
    end
    return count
end

-- Downloaded chapters per series in a single pass (one disk check per downloaded file), for lists.
function CacheStore:getDownloadedCounts()
    local counts = {}
    for _, b in pairs(self.data.books) do
        if type(b.local_path) == "string" and b.seriesId and b.seriesId ~= "" and isRegularFile(b.local_path) then
            counts[b.seriesId] = (counts[b.seriesId] or 0) + 1
        end
    end
    return counts
end

-- Offline dirty progress sync queue
function CacheStore:enqueueDirtyProgress(book_id, page, total_pages, completed)
    if type(book_id) ~= "string" or book_id == "" then return end
    self.data.dirty_progress[book_id] = {
        book_id = book_id,
        page = math.max(1, math.floor(tonumber(page) or 1)),
        total_pages = tonumber(total_pages) or 0,
        completed = completed == true,
        updated_at = os.time(),
    }
    self:updateBookProgress(book_id, page, completed)
    self.dirty = true
end

function CacheStore:getDirtyProgress()
    local list = {}
    for _, item in pairs(self.data.dirty_progress) do
        list[#list + 1] = item
    end
    table.sort(list, function(a, b) return (a.updated_at or 0) < (b.updated_at or 0) end)
    return list
end

function CacheStore:getDirtyProgressFor(book_id)
    return book_id and self.data.dirty_progress[book_id] or nil
end

function CacheStore:dirtyProgressCount()
    local n = 0
    for _ in pairs(self.data.dirty_progress) do n = n + 1 end
    return n
end

function CacheStore:clearDirtyProgress(book_id)
    if self.data.dirty_progress[book_id] then
        self.data.dirty_progress[book_id] = nil
        self.dirty = true
    end
end

-- Server suggestions ("in_progress", "on_deck") remembered so the hub can draw them without network.
function CacheStore:recordFeed(name, books)
    local ids = {}
    for i, b in ipairs(books or {}) do
        if i > 20 then break end
        self:recordBook(b)
        ids[#ids + 1] = b.id
    end
    self.data.feeds[name] = { ids = ids, updated_at = os.time() }
    self.dirty = true
end

function CacheStore:getFeedBooks(name)
    local out = {}
    local feed = self.data.feeds[name]
    for _, id in ipairs(type(feed) == "table" and type(feed.ids) == "table" and feed.ids or {}) do
        local b = self.data.books[id]
        if b then out[#out + 1] = b end
    end
    return out
end

-- Persistent Download Queue state
function CacheStore:saveQueue(items)
    self.data.download_queue = items or {}
    self.dirty = true
    return self:flush()
end

function CacheStore:loadQueue()
    return self.data.download_queue or {}
end

-- Clear cached server metadata while keeping downloaded file links & unsynced progress intact!
function CacheStore:clearMetadata()
    local kept_books = {}
    local kept_paths = {}
    for id, b in pairs(self.data.books) do
        if type(b.local_path) == "string" and isRegularFile(b.local_path) then
            kept_books[id] = b
            kept_paths[b.local_path] = id
        end
    end
    self.data.libraries = {}
    self.data.series = {}
    self.data.feeds = {}
    self.data.books = kept_books
    self.data.path_to_book = kept_paths
    self.dirty = true
    return self:flush()
end

function CacheStore:clearAll()
    self.data = emptyState()
    self.dirty = true
    return self:flush()
end

return CacheStore
