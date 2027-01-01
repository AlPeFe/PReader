-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Two-Way Progress Sync & Offline Dirty Queue
-- Safe DocSettings binding ONLY (ZERO unsandboxed loadfile/dofile on .sdr files!).
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local CacheStore = require("storage/cache_store")

local SyncEngine = {}
SyncEngine.__index = SyncEngine

local function safeLogger()
    local ok, logger = pcall(require, "logger")
    if ok and logger then return logger end
    return { dbg = function() end, info = function() end, warn = function() end, err = function() end }
end

local function tryDocSettings()
    local ok, ds = pcall(require, "docsettings")
    if ok and type(ds) == "table" then return ds end
    return nil
end

local function authorNamesString(authors, writers_only)
    if type(authors) ~= "table" then return "" end
    local function collect(only_writers)
        local names, seen = {}, {}
        for _, a in ipairs(authors) do
            local name = type(a) == "table" and a.name or (type(a) == "string" and a or nil)
            local role = type(a) == "table" and a.role or ""
            if type(name) == "string" and name ~= "" and not seen[name] then
                if not only_writers or role == "" or role:lower() == "writer" then
                    seen[name] = true
                    names[#names + 1] = name
                end
            end
        end
        return names
    end
    local names = writers_only and collect(true) or {}
    if #names == 0 then names = collect(false) end
    return table.concat(names, ", ")
end

function SyncEngine.new(opts)
    opts = opts or {}
    return setmetatable({
        client = opts.client,
        cache = opts.cache,
        settings = opts.settings,
        is_online_fn = opts.is_online_fn,
    }, SyncEngine)
end

function SyncEngine:setClient(client)
    self.client = client
end

function SyncEngine:isOnline()
    if type(self.is_online_fn) == "function" then
        return self.is_online_fn() == true
    end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and type(NetworkMgr) == "table" then
        -- A LAN server needs a network link, not Internet: isOnline() resolves a public DNS name.
        if NetworkMgr.isConnected then return NetworkMgr:isConnected() == true end
        if NetworkMgr.isOnline then return NetworkMgr:isOnline() == true end
    end
    return true
end

-- Safely bind a downloaded file path to a Komga book via CacheStore + KOReader DocSettings API.
-- NEVER executes raw loadfile/dofile on .sdr files!
function SyncEngine:bindBookToFile(filepath, book, series_title)
    if type(filepath) ~= "string" or filepath == "" or type(book) ~= "table" or not book.id then
        return false
    end
    if self.cache then
        self.cache:setLocalPath(book.id, filepath, book)
        self.cache:flush()
    end

    local DocSettings = tryDocSettings()
    if not DocSettings then
        return true
    end

    pcall(function()
        local writer_only = self.settings and self.settings:get("writers_only_authors", false)
        local meta_file = DocSettings.findCustomMetadataFile and DocSettings:findCustomMetadataFile(filepath) or nil
        local custom_ds = DocSettings.openSettingsFile and DocSettings.openSettingsFile(meta_file)
        if not custom_ds then return end

        local custom_props = custom_ds:readSetting("custom_props") or {}
        local doc_props = custom_ds:readSetting("doc_props") or {}

        if type(book.title) == "string" and book.title ~= "" then
            custom_props.title = book.title
            doc_props.title = book.title
        end
        if type(book.summary) == "string" and book.summary ~= "" then
            custom_props.description = book.summary
            doc_props.description = book.summary
        end
        if book.number and book.number ~= "" then
            custom_props.series_index = tostring(book.number)
            doc_props.series_index = tostring(book.number)
        end
        local s_title = series_title or book.seriesTitle
        if type(s_title) == "string" and s_title ~= "" then
            custom_props.series = s_title
            doc_props.series = s_title
        end
        local authors = authorNamesString(book.authors, writer_only)
        if authors ~= "" then
            custom_props.authors = authors
            doc_props.authors = authors
        end

        custom_ds:saveSetting("komga_book_id", book.id)
        custom_ds:saveSetting("komga_series_id", book.seriesId or "")
        custom_ds:saveSetting("custom_props", custom_props)
        custom_ds:saveSetting("doc_props", doc_props)
        if custom_ds.flushCustomMetadata then
            custom_ds:flushCustomMetadata(filepath)
        elseif custom_ds.flush then
            custom_ds:flush()
        end
    end)

    return true
end

-- Resolve a Komga book_id from a local file path via CacheStore first (O(1)), then safe DocSettings.
function SyncEngine:getBookIdForFile(filepath)
    if type(filepath) ~= "string" or filepath == "" then return nil end
    if self.cache then
        local cached = self.cache:getBookIdByPath(filepath)
        if cached and cached ~= "" then
            return cached
        end
    end

    local DocSettings = tryDocSettings()
    if not DocSettings then return nil end

    local found_id = nil
    pcall(function()
        if DocSettings.openSettingsFile and DocSettings.findCustomMetadataFile then
            local meta_file = DocSettings:findCustomMetadataFile(filepath)
            if meta_file then
                local cds = DocSettings.openSettingsFile(meta_file)
                if cds then
                    found_id = cds:readSetting("komga_book_id") or cds:readSetting("komga_id")
                end
            end
        end
        if (not found_id or found_id == "") and DocSettings.hasSidecarFile and DocSettings:hasSidecarFile(filepath) then
            local ds = DocSettings:open(filepath)
            if ds then
                found_id = ds:readSetting("komga_book_id") or ds:readSetting("komga_id")
            end
        end
    end)

    if type(found_id) == "string" and found_id ~= "" then
        if self.cache then
            self.cache:setLocalPath(found_id, filepath)
            self.cache:flush()
        end
        return found_id
    end
    return nil
end

function SyncEngine:unlinkFile(filepath)
    if type(filepath) ~= "string" or filepath == "" then return false end
    local book_id = self.cache and self.cache:getBookIdByPath(filepath)
    if book_id and self.cache then
        self.cache:clearLocalPath(book_id)
        self.cache:flush()
    end
    local DocSettings = tryDocSettings()
    if DocSettings and DocSettings.openSettingsFile and DocSettings.findCustomMetadataFile then
        pcall(function()
            local meta_file = DocSettings:findCustomMetadataFile(filepath)
            if meta_file then
                local cds = DocSettings.openSettingsFile(meta_file)
                if cds then
                    cds:saveSetting("komga_book_id", nil)
                    if cds.flushCustomMetadata then
                        cds:flushCustomMetadata(filepath)
                    elseif cds.flush then
                        cds:flush()
                    end
                end
            end
        end)
    end
    return true
end

-- Pull read progress from Komga and decide whether to jump/prompt/noop.
-- Returns { action = "jump"|"prompt"|"noop", remote_page = number|nil, completed = bool, synced = bool }, err
function SyncEngine:pullProgress(book_id, current_page, opts)
    opts = opts or {}
    local strategy = opts.strategy
        or (self.settings and self.settings:get("sync_pull_strategy", "prompt"))
        or "prompt"
    if strategy == "off" and not opts.manual then
        return { action = "noop", synced = false }
    end
    if not self.client or not book_id then
        return nil, "not configured or unlinked"
    end
    if not self:isOnline() then
        return nil, "offline"
    end

    -- opts.quick: one short attempt, for a pull nobody asked for.
    local client = opts.quick and self.client.quick and self.client:quick() or self.client
    local rp, err = client:getReadProgress(book_id)
    if err then
        return nil, err
    end
    if type(rp) ~= "table" or not rp.page then
        return { action = "noop", synced = true, remote_page = nil, completed = false }
    end

    local remote_page = tonumber(rp.page) or 1
    local local_page = tonumber(current_page) or 1
    local completed = rp.completed == true
    local remote_ts = CacheStore.parseTimestamp(rp.readDate)

    -- An older position on the server must never replace newer reading done on this device.
    local local_newer = false
    if self.cache then
        local unsynced = self.cache:getDirtyProgressFor(book_id)
        local entry = self.cache:getBook(book_id)
        if unsynced then
            local_newer = (tonumber(unsynced.updated_at) or 0) >= remote_ts
        elseif entry and remote_ts > 0 then
            local_newer = (tonumber(entry.progress_at) or 0) > remote_ts
        end
        if not local_newer then
            self.cache:updateBookProgress(book_id, remote_page, completed, remote_ts > 0 and remote_ts or nil)
            self.cache:clearDirtyProgress(book_id)
            self.cache:flush()
        end
    end
    if local_newer and not opts.manual then
        return {
            action = "noop",
            synced = false,
            local_newer = true,
            remote_page = remote_page,
            local_page = local_page,
            completed = completed,
        }
    end

    if remote_page == local_page then
        return { action = "noop", synced = true, remote_page = remote_page, completed = completed }
    end

    local action = (strategy == "silent") and "jump" or "prompt"
    return {
        action = action,
        synced = true,
        remote_page = remote_page,
        local_page = local_page,
        remote_ahead = remote_page > local_page,
        local_newer = local_newer,
        completed = completed,
    }
end

-- Push reading progress to Komga.
-- If offline OR server fails, persists into cache_store's dirty progress queue for flush on reconnect!
function SyncEngine:pushProgress(book_id, page, total_pages, opts)
    opts = opts or {}
    if type(book_id) ~= "string" or book_id == "" then
        return false, "missing book_id"
    end
    local cur_page = math.max(1, math.floor(tonumber(page) or 1))
    local tot_pages = tonumber(total_pages) or 0
    local completed = opts.completed
    if completed == nil then
        completed = (tot_pages > 0 and cur_page >= tot_pages) or false
    end
    -- Leafing through a finished chapter must not turn it back into "in progress" on the server.
    -- Only "Mark as unread" does that.
    if not completed and self.cache then
        local known = self.cache:getBook(book_id)
        if known and known.completed == true then
            return true, "already_completed"
        end
    end

    if self.cache then
        self.cache:updateBookProgress(book_id, cur_page, completed)
    end

    local logger = safeLogger()
    if not self.client or not self:isOnline() then
        if self.cache then
            self.cache:enqueueDirtyProgress(book_id, cur_page, tot_pages, completed)
            self.cache:flush()
        end
        logger.info("KomgaSync: offline, queued dirty progress for", book_id, "page", cur_page)
        return false, "queued_offline"
    end

    -- opts.quick: one short attempt while the reader is waiting. If it fails it stays queued for later.
    local client = self.client
    if opts.quick and client.quick then client = client:quick() end
    local ok, err = client:patchReadProgress(book_id, cur_page, completed)
    if ok then
        if self.cache then
            self.cache:clearDirtyProgress(book_id)
            self.cache:flush()
        end
        return true, nil
    end

    -- Network/server failure: preserve progress in offline dirty queue!
    if self.cache then
        self.cache:enqueueDirtyProgress(book_id, cur_page, tot_pages, completed)
        self.cache:flush()
    end
    logger.warn("KomgaSync: push failed, queued dirty progress for", book_id, tostring(err))
    return false, err
end

-- Flush all queued offline dirty progress entries upon reconnect (or manual sync).
function SyncEngine:flushDirtyQueue()
    if not self.cache or not self.client or not self:isOnline() then
        return { flushed = 0, failed = 0, remaining = self.cache and self.cache:dirtyProgressCount() or 0 }
    end

    local pending = self.cache:getDirtyProgress()
    local flushed, failed = 0, 0
    for _, entry in ipairs(pending) do
        local ok = self.client:patchReadProgress(entry.book_id, entry.page, entry.completed)
        if ok then
            self.cache:clearDirtyProgress(entry.book_id)
            flushed = flushed + 1
        else
            failed = failed + 1
        end
    end
    if flushed > 0 then
        self.cache:flush()
    end
    return {
        flushed = flushed,
        failed = failed,
        remaining = self.cache:dirtyProgressCount(),
    }
end

-- Mark single book as read/unread on server + update cache & local sidecar status.
function SyncEngine:markBookReadStatus(book, is_read)
    if not self.client then return false, "not configured" end
    local book_id = type(book) == "table" and book.id or book
    if type(book_id) ~= "string" or book_id == "" then return false, "invalid book_id" end

    local ok, err
    if is_read then
        ok, err = self.client:markBookRead(book_id)
    else
        ok, err = self.client:markBookUnread(book_id)
    end
    if not ok then return false, err end

    local pages = type(book) == "table" and tonumber(book.pagesCount) or 1
    if self.cache then
        self.cache:updateBookProgress(book_id, is_read and math.max(1, pages) or 0, is_read == true)
        self.cache:clearDirtyProgress(book_id)
        self.cache:flush()
    end
    if type(book) == "table" then
        book.completed = is_read == true
        book.inProgress = false
        book.page = is_read and math.max(1, pages) or 0
        book.readProgress = is_read and { page = book.page, completed = true } or nil
    end
    return true
end

-- Mark entire series as read/unread on server + update cached chapters.
function SyncEngine:markSeriesReadStatus(series, is_read)
    if not self.client then return false, "not configured" end
    local series_id = type(series) == "table" and series.id or series
    if type(series_id) ~= "string" or series_id == "" then return false, "invalid series_id" end

    local ok, err
    if is_read then
        ok, err = self.client:markSeriesRead(series_id)
    else
        ok, err = self.client:markSeriesUnread(series_id)
    end
    if not ok then return false, err end

    if type(series) == "table" and type(series.booksCount) == "number" then
        series.booksReadCount = is_read and series.booksCount or 0
        series.booksUnreadCount = is_read and 0 or series.booksCount
        series.booksInProgressCount = 0
        series.unread = series.booksUnreadCount
    end
    if self.cache then
        if type(series) == "table" then self.cache:recordSeries(series) end
        for _, b in ipairs(self.cache:getBooksInSeries(series_id)) do
            self.cache:updateBookProgress(b.id, is_read and math.max(1, b.pagesCount or 1) or 0, is_read == true)
            self.cache:clearDirtyProgress(b.id)
        end
        self.cache:flush()
    end
    return true
end

return SyncEngine
