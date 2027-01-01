-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Reader Bridge
-- Handles seamless offline/online next-chapter transition, non-blocking next-N prefetch,
-- finished-chapter cleanup (preserving .sdr sidecars), and Auto-Manga Mode (RTL + PReader event).
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local KomgaParse = require("api/komga_parse")
local L10n = require("common/l10n")
local _ = L10n.t

local Messages = require("common/messages")

local ReaderBridge = {}
ReaderBridge.__index = ReaderBridge

-- "This is the last chapter" is remembered this long before asking the server again.
ReaderBridge.NO_NEXT_TTL = 6 * 3600
-- At most this many series are looked up on the server while resolving "Continue reading".
local MAX_NEXT_LOOKUPS = 2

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
        elseif next_b == false then
            local entry = self.cache:getBook(book_id)
            local age = os.time() - (entry and tonumber(entry.next_checked) or 0)
            if not is_online or (age >= 0 and age < ReaderBridge.NO_NEXT_TTL) then
                return nil
            end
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

-- Enqueue what is missing among the next N chapters after `book_id`, leaving out those already read.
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
                if nxt.completed ~= true and not self.cache:getLocalPath(nxt.id) then
                    candidates[#candidates + 1] = nxt
                end
            end
        end
    end

    -- Fallback: walk /next links if series list wasn't available
    if #candidates == 0 then
        local cursor = book_id
        for __ = 1, count do
            local nxt = self:resolveNextBook(cursor, is_online)
            if not nxt then break end
            if nxt.completed ~= true and not self.cache:getLocalPath(nxt.id) then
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

-- Next chapter that is still unread, following only what is already cached after the first hop.
function ReaderBridge:_nextUnread(book_id, allow_network)
    local next_b = self:resolveNextBook(book_id, allow_network)
    local hops = 0
    while next_b and next_b.completed and hops < 200 do
        next_b = self:resolveNextBook(next_b.id, false)
        hops = hops + 1
    end
    return next_b
end

function ReaderBridge:_candidate(mode_local, mode_remote, book, previous_book)
    local lp = self.cache and self.cache:getLocalPath(book.id) or nil
    local series = (self.cache and book.seriesId and book.seriesId ~= "") and self.cache:getSeries(book.seriesId) or nil
    return {
        mode = lp and mode_local or mode_remote,
        book = book,
        previous_book = previous_book,
        local_path = lp,
        series = series,
        is_downloaded = lp ~= nil,
        online = lp == nil,
    }
end

-- Smart Continue Reading resolver (works 100% offline AND online).
-- Walks the reading history, most recent first, one candidate per series:
--   1. In-progress chapter -> "resume" (downloaded) or "download_resume" (needs the server)
--   2. Finished chapter    -> its next unread chapter: "next_chapter" / "download_next"
--   3. Server suggestions (In Progress, On Deck), then the first unread downloaded chapter
-- opts.cache_only: never touch the network. The hub uses it to paint at once and refreshes afterwards.
function ReaderBridge:resolveContinueReading(is_online, opts)
    opts = opts or {}
    local use_network = is_online == true and not opts.cache_only
    local recent = self.cache and self.cache:getRecentReadBooks() or {}
    local seen_series = {}
    local lookups = 0

    for __, book in ipairs(recent) do
        local series_key = (book.seriesId and book.seriesId ~= "") and book.seriesId or book.id
        if not seen_series[series_key] then
            seen_series[series_key] = true
            local cand
            if not book.completed then
                cand = self:_candidate("resume", "download_resume", book)
            else
                local ask_server = use_network and lookups < MAX_NEXT_LOOKUPS
                if ask_server then lookups = lookups + 1 end
                local next_b = self:_nextUnread(book.id, ask_server)
                if next_b then
                    cand = self:_candidate("next_chapter", "download_next", next_b, book)
                end
            end
            if cand and (cand.is_downloaded or is_online) then
                return cand
            end
        end
    end

    if is_online then
        if use_network and not opts.skip_suggestions then self:refreshSuggestions() end
        local in_progress = self.cache and self.cache:getFeedBooks("in_progress") or {}
        if in_progress[1] and not in_progress[1].completed then
            return self:_candidate("resume", "download_resume", in_progress[1])
        end
        local on_deck = self.cache and self.cache:getFeedBooks("on_deck") or {}
        if on_deck[1] and not on_deck[1].completed then
            return self:_candidate("next_chapter", "download_next", on_deck[1])
        end
    end

    -- Offline fallback: first unread downloaded chapter
    if self.cache then
        for __, s in ipairs(self.cache:getDownloadedSeries()) do
            for __, b in ipairs(s.downloadedBooks or {}) do
                if not b.completed then
                    local cand = self:_candidate("start_downloaded", "start_downloaded", b)
                    cand.series = s
                    return cand
                end
            end
        end
    end

    return nil
end

-- Ask the server for its In Progress / On Deck lists and remember them. Returns true when both answered.
function ReaderBridge:refreshSuggestions(client)
    client = client or self.client
    if not client or not self.cache then return false end
    local ok_ip, in_progress = pcall(client.getBooksInProgress, client, 10)
    if not ok_ip or type(in_progress) ~= "table" or type(in_progress.items) ~= "table" then
        return false
    end
    self.cache:recordFeed("in_progress", in_progress.items)
    local ok_od, on_deck = pcall(client.getOnDeck, client, 10)
    local got_deck = ok_od and type(on_deck) == "table" and type(on_deck.items) == "table"
    if got_deck then
        self.cache:recordFeed("on_deck", on_deck.items)
    end
    self.cache:flush()
    return got_deck
end

-- Background refresh of everything the "Continue reading" card depends on. The next cache_only
-- resolve will see the result. Returns true when the server answered.
function ReaderBridge:refreshContinueReading(client)
    local own_client = self.client
    self.client = client or own_client
    local ok, reached = pcall(function()
        local answered = self:refreshSuggestions()
        if answered then
            self:resolveContinueReading(true, { skip_suggestions = true })
        end
        return answered
    end)
    self.client = own_client
    return ok and reached == true
end

-- Texts for the "Continue reading" card.
function ReaderBridge.formatContinueReadingHero(cand)
    if type(cand) ~= "table" or type(cand.book) ~= "table" then return nil end
    local b = cand.book
    local s_title = (cand.series and cand.series.title and cand.series.title ~= "" and cand.series.title)
        or (b.seriesTitle and b.seriesTitle ~= "" and b.seriesTitle)
        or _("Manga")
    local ch = (b.number and b.number ~= "") and ("#" .. tostring(b.number)) or (b.title or "")

    local heading
    if cand.mode == "resume" or cand.mode == "download_resume" then
        heading = _("Continue Reading")
    elseif cand.mode == "next_chapter" or cand.mode == "download_next" then
        heading = _("Up Next")
    else
        heading = _("Start Reading")
    end

    local page, pages = tonumber(b.page) or 0, tonumber(b.pagesCount) or 0
    local progress
    local badge
    if page > 0 and not b.completed then
        if pages > 0 then
            badge = L10n.f("Page %1 of %2", page, pages)
            progress = math.min(1, page / pages)
        else
            badge = L10n.f("Page %1", page)
        end
    elseif cand.is_downloaded then
        badge = _("Downloaded")
    else
        badge = _("Read online")
    end

    local chapter_line = Messages.chapterLabel(b)
    if b.number and b.number ~= "" and b.title and b.title ~= "" and b.title ~= tostring(b.number) then
        chapter_line = chapter_line .. " · " .. b.title
    end

    return {
        title = string.format("%s: %s %s", heading, s_title, ch),
        heading = heading,
        badge = badge,
        progress = progress,
        series_title = s_title,
        chapter_label = ch,
        chapter_line = chapter_line,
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
