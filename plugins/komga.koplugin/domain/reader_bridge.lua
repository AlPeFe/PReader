-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Reader Bridge
-- Handles seamless offline/online next-chapter transition, non-blocking next-N prefetch,
-- finished-chapter cleanup (preserving .sdr sidecars), and Auto-Manga Mode (RTL + PReader event).
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local KomgaParse = require("api/komga_parse")
local L10n = require("common/l10n")
local _ = L10n.t

local ReaderBridge = {}
ReaderBridge.__index = ReaderBridge

local function safeLogger()
    local ok, logger = pcall(require, "logger")
    if ok and logger then return logger end
    return { dbg = function() end, info = function() end, warn = function() end, err = function() end }
end

function ReaderBridge.new(opts)
    opts = opts or {}
    return setmetatable({
        client = opts.client,
        cache = opts.cache,
        queue = opts.queue,
        settings = opts.settings,
        sync_engine = opts.sync_engine,
    }, ReaderBridge)
end

function ReaderBridge:setClient(client)
    self.client = client
end

-- Resolve the next chapter after `book_id`.
-- 1) Checks cache_store:getNext(book_id) (instant, works 100% offline!)
-- 2) Falls back to sequential neighbor inside cache_store:getBooksInSeries(seriesId)
-- 3) If online and still unknown, queries Komga `/api/v1/books/{id}/next` and caches the result!
function ReaderBridge:resolveNextBook(book_id, is_online)
    if type(book_id) ~= "string" or book_id == "" then return nil end

    if self.cache then
        local next_b = self.cache:getNext(book_id)
        if type(next_b) == "table" then
            return next_b
        elseif next_b == false and not is_online then
            return nil
        end

        -- Offline neighbor scan in cached series
        local cur = self.cache:getBook(book_id)
        if cur and cur.seriesId and cur.seriesId ~= "" then
            local books = self.cache:getBooksInSeries(cur.seriesId)
            for i, b in ipairs(books) do
                if b.id == book_id and i < #books then
                    self.cache:recordNext(book_id, books[i + 1])
                    self.cache:flush()
                    return books[i + 1]
                end
            end
        end
    end

    if is_online and self.client then
        local next_remote, err, code = self.client:getNextBook(book_id)
        if next_remote then
            if self.cache then
                self.cache:recordNext(book_id, next_remote)
                self.cache:flush()
            end
            return next_remote
        elseif code == 404 then
            if self.cache then
                self.cache:recordNext(book_id, nil)
                self.cache:flush()
            end
            return nil
        end
    end
    return nil
end

-- Resolve next N chapters starting after `book_id` and enqueue missing ones into DownloadQueue.
-- Non-blocking: only enqueues (caller schedules queue drain asynchronously via UIManager).
function ReaderBridge:prefetchNextChapters(book_id, count, is_online)
    count = tonumber(count) or (self.settings and self.settings:get("auto_prefetch_next", 0)) or 0
    if count <= 0 or not self.queue or not self.cache then
        return { queued = 0, books = {} }
    end

    local cur = self.cache:getBook(book_id)
    local candidates = {}
    local all_series_books = nil

    if cur and cur.seriesId and cur.seriesId ~= "" then
        all_series_books = self.cache:getBooksInSeries(cur.seriesId)
        -- If online and cache has only 1 book, fetch full series list once for accurate planning
        if is_online and self.client and #all_series_books <= 1 then
            local page = self.client:getBooksForSeries(cur.seriesId)
            if page and #page.items > 0 then
                local series = self.cache:getSeries(cur.seriesId)
                all_series_books = KomgaParse.applySeriesContext(page.items, series or cur.seriesTitle)
                self.cache:recordBooks(all_series_books, true)
                self.cache:flush()
            end
        end
        local found_idx = nil
        for i, b in ipairs(all_series_books) do
            if b.id == book_id then found_idx = i break end
        end
        if found_idx then
            for j = found_idx + 1, math.min(#all_series_books, found_idx + count) do
                local nxt = all_series_books[j]
                if not self.cache:getLocalPath(nxt.id) then
                    candidates[#candidates + 1] = nxt
                end
            end
        end
    end

    -- Fallback: walk /next links if series list wasn't available
    if #candidates == 0 then
        local cursor = book_id
        for _i = 1, count do
            local nxt = self:resolveNextBook(cursor, is_online)
            if not nxt then break end
            if not self.cache:getLocalPath(nxt.id) then
                candidates[#candidates + 1] = nxt
            end
            cursor = nxt.id
        end
    end

    if #candidates == 0 then
        return { queued = 0, books = {} }
    end

    local summary = self.queue:enqueueBooks(candidates, all_series_books or candidates)
    return {
        queued = summary and summary.added or 0,
        books = candidates,
    }
end

-- Delete older finished chapter files in `series_id`, keeping at least `keep_recent` recent chapters
-- AND never deleting `current_book_id`. Preserves `.sdr` sidecar directories intact!
function ReaderBridge:cleanupFinishedChapters(series_id, current_book_id, keep_recent)
    keep_recent = tonumber(keep_recent) or (self.settings and self.settings:get("keep_recent_chapters", 0)) or 0
    if keep_recent <= 0 or not self.cache or type(series_id) ~= "string" or series_id == "" then
        return { deleted = 0, paths = {} }
    end

    local books = self.cache:getBooksInSeries(series_id)
    local downloaded = {}
    for __, b in ipairs(books) do
        local lp = self.cache:getLocalPath(b.id)
        if lp then
            downloaded[#downloaded + 1] = { book = b, path = lp }
        end
    end

    -- Keep the newest `keep_recent` downloaded chapters; only remove older FINISHED chapters
    local deleted_paths = {}
    local excess = #downloaded - keep_recent
    if excess <= 0 then
        return { deleted = 0, paths = {} }
    end

    for i = 1, excess do
        local entry = downloaded[i]
        if entry.book.completed and entry.book.id ~= current_book_id then
            -- Delete ONLY the archive/book file; leave `.sdr` directory completely untouched!
            if os.remove(entry.path) then
                self.cache:clearLocalPath(entry.book.id)
                deleted_paths[#deleted_paths + 1] = entry.path
            end
        end
    end

    if #deleted_paths > 0 then
        self.cache:flush()
    end
    return { deleted = #deleted_paths, paths = deleted_paths }
end

-- Smart Continue Reading resolver (works 100% offline AND online!).
-- Finds the most recently read/in-progress manga:
--   1. In-progress downloaded chapter -> "resume" (instant 1-tap open!)
--   2. Completed chapter whose next chapter is downloaded -> "next_chapter" (auto-open next!)
--   3. Online fallback -> remote next chapter, Keep Reading (in-progress), or On Deck
--   4. Offline fallback -> first unread downloaded chapter ready to start
function ReaderBridge:resolveContinueReading(is_online)
    local recent = self.cache and self.cache:getRecentReadBooks() or {}
    local online_next_candidate = nil

    for idx, book in ipairs(recent) do
        local series = (book.seriesId and book.seriesId ~= "" and self.cache) and self.cache:getSeries(book.seriesId) or nil
        if not book.completed then
            local lp = self.cache and self.cache:getLocalPath(book.id) or nil
            if lp then
                return {
                    mode = "resume",
                    book = book,
                    local_path = lp,
                    series = series,
                    is_downloaded = true,
                    online = false,
                }
            elseif is_online and idx == 1 and not online_next_candidate then
                online_next_candidate = {
                    mode = "download_resume",
                    book = book,
                    local_path = nil,
                    series = series,
                    is_downloaded = false,
                    online = true,
                }
            end
        else
            -- Most recently finished chapter -> look for next chapter in series!
            local next_b = self:resolveNextBook(book.id, is_online)
            if next_b then
                local next_lp = self.cache and self.cache:getLocalPath(next_b.id) or nil
                if next_lp then
                    return {
                        mode = "next_chapter",
                        book = next_b,
                        previous_book = book,
                        local_path = next_lp,
                        series = series or (next_b.seriesId and self.cache and self.cache:getSeries(next_b.seriesId)) or nil,
                        is_downloaded = true,
                        online = false,
                    }
                elseif is_online and not online_next_candidate then
                    online_next_candidate = {
                        mode = "download_next",
                        book = next_b,
                        previous_book = book,
                        local_path = nil,
                        series = series or (next_b.seriesId and self.cache and self.cache:getSeries(next_b.seriesId)) or nil,
                        is_downloaded = false,
                        online = true,
                    }
                end
            end
        end
    end

    if online_next_candidate then
        return online_next_candidate
    end

    -- Online server lookup if nothing local was active
    if is_online and self.client then
        local ok_ip, ip_page = pcall(self.client.getBooksInProgress, self.client)
        if ok_ip and type(ip_page) == "table" and type(ip_page.items) == "table" and #ip_page.items > 0 then
            local b = ip_page.items[1]
            if self.cache then
                self.cache:recordBook(b)
                self.cache:flush()
            end
            local lp = self.cache and self.cache:getLocalPath(b.id) or nil
            return {
                mode = lp and "resume" or "download_resume",
                book = b,
                local_path = lp,
                series = self.cache and b.seriesId and self.cache:getSeries(b.seriesId) or nil,
                is_downloaded = lp ~= nil,
                online = true,
            }
        end

        local ok_od, od_page = pcall(self.client.getOnDeck, self.client)
        if ok_od and type(od_page) == "table" and type(od_page.items) == "table" and #od_page.items > 0 then
            local b = od_page.items[1]
            if self.cache then
                self.cache:recordBook(b)
                self.cache:flush()
            end
            local lp = self.cache and self.cache:getLocalPath(b.id) or nil
            return {
                mode = lp and "next_chapter" or "download_next",
                book = b,
                local_path = lp,
                series = self.cache and b.seriesId and self.cache:getSeries(b.seriesId) or nil,
                is_downloaded = lp ~= nil,
                online = true,
            }
        end
    end

    -- Offline fallback: first unread (or first available) downloaded chapter
    if self.cache then
        local dl_series = self.cache:getDownloadedSeries()
        for __, s in ipairs(dl_series) do
            for __, b in ipairs(s.downloadedBooks or {}) do
                if not b.completed then
                    local lp = self.cache:getLocalPath(b.id)
                    if lp then
                        return {
                            mode = "start_downloaded",
                            book = b,
                            local_path = lp,
                            series = s,
                            is_downloaded = true,
                            online = false,
                        }
                    end
                end
            end
        end
    end

    return nil
end

-- Format human-readable Hero title/badge for Continue Reading candidate.
function ReaderBridge.formatContinueReadingHero(cand)
    if type(cand) ~= "table" or type(cand.book) ~= "table" then return nil end
    local b = cand.book
    local s_title = (cand.series and cand.series.title and cand.series.title ~= "" and cand.series.title)
        or (b.seriesTitle ~= "" and b.seriesTitle)
        or "Manga"
    local ch = (b.number and b.number ~= "") and ("#" .. tostring(b.number)) or (b.title or "")
    local label_prefix
    if cand.mode == "resume" then
        label_prefix = _("Continue Reading")
    elseif cand.mode == "next_chapter" then
        label_prefix = _("Up Next")
    elseif cand.mode == "download_next" then
        label_prefix = _("Download & Next")
    elseif cand.mode == "download_resume" then
        label_prefix = _("Download & Resume")
    else
        label_prefix = _("Start Reading")
    end

    local badge
    if cand.mode == "resume" and b.page and b.page > 0 then
        if b.pagesCount and b.pagesCount > 0 then
            badge = string.format("p.%d/%d", b.page, b.pagesCount)
        else
            badge = string.format("p.%d", b.page)
        end
    elseif cand.is_downloaded then
        badge = _("Offline Ready")
    else
        badge = _("Online")
    end

    return {
        title = string.format("%s: %s %s", label_prefix, s_title, ch),
        badge = badge,
        series_title = s_title,
        chapter_label = ch,
    }
end

-- Determine whether a Komga series/book should activate Manga Mode (RIGHT_TO_LEFT).
function ReaderBridge:shouldUseMangaMode(book_id)
    if self.settings and not self.settings:get("auto_manga_mode", true) then
        return false
    end
    if not self.cache or not book_id then return false end
    local book = self.cache:getBook(book_id)
    if not book then return false end
    local series = book.seriesId and self.cache:getSeries(book.seriesId)
    local dir = (series and series.readingDirection) or book.readingDirection or ""
    if dir == "RIGHT_TO_LEFT" then
        return true
    end
    return false
end

-- Activate RTL reading order + broadcast PReader Manga Mode events safely.
function ReaderBridge:applyAutoMangaMode(ui, book_id)
    if not ui or not self:shouldUseMangaMode(book_id) then
        return false
    end
    local logger = safeLogger()
    local applied = false

    pcall(function()
        if ui.view and not ui.view.inverse_reading_order and ui.view.onToggleReadingOrder then
            ui.view:onToggleReadingOrder(true)
            applied = true
        end
        if ui.doc_settings and ui.doc_settings.saveSetting then
            ui.doc_settings:saveSetting("inverse_reading_order", true)
            applied = true
        end
    end)

    -- Broadcast PReader's native ToggleMangaMode event (handled by ReaderManga) if not already active
    pcall(function()
        local Event = require("ui/event")
        local already_on = ui.manga and ui.manga.manga_mode == true
        if not already_on then
            if ui.handleEvent then
                ui:handleEvent(Event:new("ToggleMangaMode", true))
                applied = true
            else
                local UIManager = require("ui/uimanager")
                UIManager:broadcastEvent(Event:new("ToggleMangaMode", true))
                applied = true
            end
        end
    end)

    if applied then
        logger.info("KomgaReaderBridge: Auto-Manga Mode (RTL) activated for book", tostring(book_id))
    end
    return applied
end

return ReaderBridge
