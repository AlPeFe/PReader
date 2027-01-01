-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Library Views
-- Series, libraries, collections, read lists and chapter feeds, all on the shared navigator.
-- Tap opens; long press shows the actions (download, subscribe, mark as read…).
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")

local L10n = require("common/l10n")
local _ = L10n.t
local ChapterPicker = require("ui/chapter_picker")
local Downloads = require("ui/downloads")
local Feedback = require("ui/feedback")
local Hub = require("ui/hub")
local Messages = require("common/messages")
local Navigator = require("ui/navigator")

local Browser = {}

local function count(set)
    local n = 0
    for __ in pairs(set or {}) do n = n + 1 end
    return n
end

local function seriesSubtitle(series, downloaded)
    local parts = { L10n.f("%1 ch.", series.booksCount or 0) }
    local unread = tonumber(series.booksUnreadCount) or 0
    local reading = tonumber(series.booksInProgressCount) or 0
    if unread > 0 then
        parts[#parts + 1] = L10n.f("%1 unread", unread)
    elseif reading == 0 and (series.booksCount or 0) > 0 then
        parts[#parts + 1] = _("Read")
    end
    if reading > 0 then parts[#parts + 1] = L10n.f("%1 in progress", reading) end
    if downloaded > 0 then parts[#parts + 1] = L10n.f("%1 downloaded", downloaded) end
    return table.concat(parts, " · ")
end

-- Unread chapters as a bare number, "✓" once everything is read.
local function seriesBadge(series)
    local pending = (tonumber(series.booksUnreadCount) or 0) + (tonumber(series.booksInProgressCount) or 0)
    if pending > 0 then return tostring(pending) end
    return (tonumber(series.booksCount) or 0) > 0 and "✓" or nil
end

local function seriesProgress(series)
    local total = tonumber(series.booksCount) or 0
    if total <= 0 then return nil end
    local unread = tonumber(series.booksUnreadCount) or 0
    local reading = tonumber(series.booksInProgressCount) or 0
    local read = math.max(0, total - unread - reading)
    if read == 0 or read >= total then return nil end
    return read / total
end

local function showSeriesDetails(series, downloaded)
    local lines = {
        L10n.f("Chapters: %1", series.booksCount or 0),
        L10n.f("Unread: %1", series.booksUnreadCount or 0),
        L10n.f("Downloaded: %1", downloaded),
    }
    if series.status and series.status ~= "" then
        lines[#lines + 1] = L10n.f("Status: %1", Messages.seriesStatus(series.status))
    end
    if series.readingDirection and series.readingDirection ~= "" then
        lines[#lines + 1] = L10n.f("Reading direction: %1", Messages.readingDirection(series.readingDirection))
    end
    if type(series.genres) == "table" and #series.genres > 0 then
        lines[#lines + 1] = L10n.f("Genres: %1", table.concat(series.genres, ", "))
    end
    if series.summary and series.summary ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = series.summary
    end
    UIManager:show(TextViewer:new{
        title = series.title or _("Untitled"),
        text = table.concat(lines, "\n"),
    })
end

-- The chapter to read now: the one in progress, else the first unread, else the first.
local function chapterToRead(books)
    for __, b in ipairs(books) do
        if b.inProgress and not b.completed then return b end
    end
    for __, b in ipairs(books) do
        if not b.completed then return b end
    end
    return books[1]
end

local function readSeriesNow(plugin, series, on_changed)
    local function open(books)
        local book = chapterToRead(books)
        if not book then
            Feedback.info(_("There are no chapters here."))
        elseif plugin.cache:getLocalPath(book.id) then
            plugin:openBookFile(plugin.cache:getLocalPath(book.id))
        else
            plugin:openStreamReader(book, { series = series, all_books = books, on_close = on_changed })
        end
    end
    if not plugin.client or not plugin:isConnected() then
        local downloaded = {}
        for __, b in ipairs(plugin.cache:getBooksInSeries(series.id)) do
            if plugin.cache:getLocalPath(b.id) then downloaded[#downloaded + 1] = b end
        end
        if #downloaded > 0 or not plugin.client then
            open(downloaded)
            return
        end
    end
    Feedback.load(plugin, L10n.f("Loading “%1”…", Messages.shorten(series.title or "", 40)), function()
        return ChapterPicker.fetchSeriesBooks(plugin, series)
    end, function(books)
        UIManager:nextTick(function() open(books) end)
    end)
end

-- Long press on a series.
function Browser.showSeriesActionMenu(plugin, series, opts)
    opts = opts or {}
    local on_changed = opts.on_changed or function() end
    local downloaded = plugin.cache:countDownloadedInSeries(series.id)
    local subscribed = plugin.cache:isSubscribed(series.id)
    local unread = Downloads.expectedChapters(series, "unread")
    local total = Downloads.expectedChapters(series, "all")

    local function mark(is_read)
        Feedback.load(plugin, _("Saving…"), function()
            return plugin.sync_engine:markSeriesReadStatus(series, is_read)
        end, function() on_changed() end)
    end

    local rows = {
        {
            { text = _("Read now"), callback = function() readSeriesNow(plugin, series, on_changed) end },
            { text = _("See chapters"), callback = function()
                ChapterPicker.show(plugin, {
                    series = series,
                    books = opts.offline_only and series.downloadedBooks or nil,
                    offline_only = opts.offline_only,
                    on_search = function(text) Browser.searchBooks(plugin, text) end,
                })
            end },
        },
    }
    if plugin.client then
        rows[#rows + 1] = {
            { text = L10n.f("Download unread (%1)", unread), enabled = unread > 0, callback = function()
                Downloads.series(plugin, series, "unread", nil, on_changed)
            end },
            { text = L10n.f("Download all (%1)", total), enabled = total > 0, callback = function()
                Downloads.series(plugin, series, "all", nil, on_changed)
            end },
        }
        rows[#rows + 1] = {
            { text = _("Next unread ones…"), callback = function()
                Downloads.askNextN(plugin, function(n)
                    Downloads.series(plugin, series, "next_n", { n = n }, on_changed)
                end)
            end },
            { text = _("From one to another…"), callback = function()
                Downloads.askRange(function(from_n, to_n)
                    Downloads.series(plugin, series, "range", { from = from_n, to = to_n }, on_changed)
                end)
            end },
        }
    end
    rows[#rows + 1] = {
        { text = subscribed and _("Unsubscribe") or _("Subscribe"), callback = function()
            if subscribed then
                plugin.cache:unsubscribeSeries(series.id)
            else
                plugin.cache:subscribeSeries(series.id, series)
                Feedback.info(_("Subscribed. “Sync subscriptions” will download its new chapters."))
            end
            plugin.cache:flush()
            on_changed()
        end },
        { text = _("Details"), callback = function() showSeriesDetails(series, downloaded) end },
    }
    if plugin.client then
        rows[#rows + 1] = {
            { text = _("Mark as read"), callback = function() mark(true) end },
            { text = _("Mark as unread"), callback = function() mark(false) end },
        }
    end
    Feedback.menu(series.title or _("Untitled"), rows)
end

-- Push a series view. opts: { title, series, offline_only, note, refetch, reload_local, empty_text }
--   refetch       function -> list|nil, err (server)
--   reload_local  function -> list: rebuilt from the cache every time the view is shown again
function Browser.showSeriesView(plugin, opts)
    local list = opts.series or {}
    local view = {}

    local function refresh()
        local nav = plugin.navigator
        if nav and nav:isTop(view) then nav:refresh() end
    end

    local function filteredSeries()
        local out = {}
        for __, entry in ipairs(view.visible or {}) do out[#out + 1] = entry.series end
        return out
    end

    local function selectedSeries()
        local out = {}
        for __, s in ipairs(list) do
            if view.selected_ids and view.selected_ids[s.id] then out[#out + 1] = s end
        end
        return out
    end

    local function setSelecting(on)
        view.selected_ids = on and {} or nil
        refresh()
    end

    local function pendingOf(series_list, mode)
        local n = 0
        for __, s in ipairs(series_list) do n = n + Downloads.expectedChapters(s, mode) end
        return n
    end

    local function showSelectionMenu()
        local chosen = selectedSeries()
        local function start(mode)
            setSelecting(false)
            Downloads.manySeries(plugin, chosen, mode, _("Download the selected series?"), refresh)
        end
        Feedback.menu(L10n.f("%1 selected", #chosen), {
            {
                { text = L10n.f("Download unread (%1)", pendingOf(chosen, "unread")), enabled = #chosen > 0,
                    callback = function() start("unread") end },
                { text = L10n.f("Download all (%1)", pendingOf(chosen, "all")), enabled = #chosen > 0,
                    callback = function() start("all") end },
            },
            {
                { text = L10n.f("Select all (%1)", #(view.visible or {})), callback = function()
                    for __, s in ipairs(filteredSeries()) do view.selected_ids[s.id] = true end
                    refresh()
                end },
                { text = _("Select none"), callback = function() setSelecting(true) end },
            },
            { { text = _("Stop selecting"), callback = function() setSelecting(false) end } },
        })
    end

    view.title = opts.title
    view.filter_text = opts.filter_text
    view.empty_text = opts.empty_text or _("There are no series here.")
    view.subtitle = function()
        if view.selected_ids then
            return L10n.f("%1 selected · use the menu to download them", count(view.selected_ids))
        end
        return opts.note or L10n.f("Series: %1", #list)
    end
    view.on_search = function(text) Browser.searchSeries(plugin, text) end
    view.on_menu = function(nav)
        if view.selected_ids then
            showSelectionMenu()
            return
        end
        local shown = filteredSeries()
        local rows = {}
        if plugin.client and #shown > 0 then
            rows[#rows + 1] = { { text = _("Select series…"), callback = function() setSelecting(true) end } }
            rows[#rows + 1] = { {
                text = L10n.f("Download everything unread (%1)", pendingOf(shown, "unread")),
                callback = function()
                    Downloads.manySeries(plugin, shown, "unread", _("Download the unread chapters of these series?"), refresh)
                end,
            } }
        end
        local last = { nav:layoutButton() }
        if opts.refetch and plugin.client then
            last[2] = { text = _("Reload"), callback = function()
                Feedback.load(plugin, _("Loading series…"), opts.refetch, function(fresh)
                    list = fresh
                    opts.note = nil
                    refresh()
                end)
            end }
        end
        rows[#rows + 1] = last
        rows[#rows + 1] = { {
            text = L10n.f("Download queue (%1)", plugin.queue:getStats().active),
            callback = function() plugin:showQueueDialog() end,
        } }
        Feedback.menu(opts.title, rows)
    end
    view.entries = function()
        if opts.reload_local then list = opts.reload_local() end
        local downloaded = plugin.cache:getDownloadedCounts()
        local entries = {}
        for __, series in ipairs(list) do
            local on_device = series.downloadedCount or downloaded[series.id] or 0
            entries[#entries + 1] = {
                text = series.title or _("Untitled"),
                subtitle = seriesSubtitle(series, on_device),
                cover_type = "series",
                cover_id = series.id,
                last_modified = series.lastModified or "",
                select_id = series.id,
                subscribed = plugin.cache:isSubscribed(series.id),
                progress_ratio = seriesProgress(series),
                downloaded_badge = on_device > 0 and ("↓ " .. on_device) or nil,
                status_badge = seriesBadge(series),
                series = series,
                callback = function()
                    if view.selected_ids then
                        view.selected_ids[series.id] = not view.selected_ids[series.id] or nil
                        refresh()
                    else
                        ChapterPicker.show(plugin, {
                            series = series,
                            books = opts.offline_only and series.downloadedBooks or nil,
                            offline_only = opts.offline_only,
                            on_search = function(text) Browser.searchBooks(plugin, text) end,
                        })
                    end
                end,
                hold_callback = function()
                    Browser.showSeriesActionMenu(plugin, series, {
                        offline_only = opts.offline_only,
                        on_changed = refresh,
                    })
                end,
            }
        end
        return entries
    end
    return Navigator.open(plugin, view)
end

-- Fetch a list of series and show it. `fallback()` gives a saved copy when the server can't be reached.
local function openSeries(plugin, title, fetch_page, fallback)
    if Feedback.needsServer(plugin) then return end
    local function fetch()
        local page, err = fetch_page()
        if not page then return nil, err end
        local list = page.items or page
        plugin.cache:recordSeriesList(list)
        plugin.cache:flush()
        return list
    end
    Feedback.load(plugin, L10n.f("Loading “%1”…", title), fetch, function(list)
        Browser.showSeriesView(plugin, { title = title, series = list, refetch = fetch })
    end, function()
        local saved = fallback and fallback() or {}
        if #saved == 0 then return false end
        Browser.showSeriesView(plugin, {
            title = title,
            series = saved,
            refetch = fetch,
            note = _("No connection: showing what is saved"),
        })
        return true
    end)
end

-- Chapters from several series (in progress, up next, latest, one-shots, search).
local function openBooks(plugin, title, fetch_page, opts)
    if Feedback.needsServer(plugin) then return end
    opts = opts or {}
    local function fetch()
        local page, err = fetch_page()
        if not page then return nil, err end
        plugin.cache:recordBooks(page.items, false)
        plugin.cache:flush()
        return page.items
    end
    Feedback.load(plugin, L10n.f("Loading “%1”…", title), fetch, function(books)
        ChapterPicker.showBooks(plugin, {
            title = title,
            books = books,
            preserve_order = true,
            refetch = fetch,
            empty_text = opts.empty_text,
            on_search = function(text) Browser.searchBooks(plugin, text) end,
        })
    end)
end

function Browser.showAllSeries(plugin)
    openSeries(plugin, _("All series"), function() return plugin.client:getAllSeries() end,
        function() return plugin.cache:getAllSeries() end)
end

function Browser.searchSeries(plugin, text)
    openSeries(plugin, L10n.f("Results: %1", text), function() return plugin.client:searchSeries(text) end)
end

function Browser.searchBooks(plugin, text)
    openBooks(plugin, L10n.f("Results: %1", text), function() return plugin.client:searchBooks(text) end,
        { empty_text = _("No chapter matches that search.") })
end

function Browser.showInProgress(plugin)
    openBooks(plugin, _("In progress"), function() return plugin.client:getBooksInProgress() end,
        { empty_text = _("You have no chapters half read.") })
end

function Browser.showOnDeck(plugin)
    openBooks(plugin, _("Up next"), function() return plugin.client:getOnDeck() end,
        { empty_text = _("Finish a chapter and the next one will show up here.") })
end

function Browser.showOneShots(plugin)
    openBooks(plugin, _("One-shots"), function() return plugin.client:getOneShots() end)
end

function Browser.showRecentlyAdded(plugin)
    if Feedback.needsServer(plugin) then return end
    Feedback.menu(_("Recently added"), {
        {
            { text = _("Series"), callback = function()
                openSeries(plugin, _("New series"), function() return plugin.client:getNewSeries(0, 100) end)
            end },
            { text = _("Chapters"), callback = function()
                openBooks(plugin, _("New chapters"), function() return plugin.client:getLatestBooks(0, 100) end)
            end },
        },
    })
end

-- Every series known to this device, filtered: works without a connection.
function Browser.filterKnownSeries(plugin, text)
    local known = plugin.cache:getAllSeries()
    if #known == 0 then
        Feedback.info(_("There are no saved series yet. Open “All series” once with a connection."))
        return
    end
    Browser.showSeriesView(plugin, {
        title = _("Saved series"),
        filter_text = text,
        reload_local = function() return plugin.cache:getAllSeries() end,
    })
end

-- Downloaded chapters: everything from the device, no connection needed.
function Browser.showOfflineLibrary(plugin)
    Browser.showSeriesView(plugin, {
        title = _("Downloaded"),
        offline_only = true,
        reload_local = function() return plugin.cache:getDownloadedSeries() end,
        empty_text = _("Nothing downloaded yet.\nLong-press a series to download it."),
    })
end

function Browser.showSubscribedSeries(plugin)
    Browser.showSeriesView(plugin, {
        title = _("Subscriptions"),
        reload_local = function() return plugin.cache:getSubscribedSeries() end,
        empty_text = _("You are not subscribed to any series.\nLong-press a series and choose “Subscribe”."),
    })
end

-- Menu for anything that contains series (a library, a collection).
local function showContainerActions(plugin, title, open, fetch_page)
    local function download(mode, question)
        Feedback.load(plugin, L10n.f("Loading “%1”…", title), fetch_page, function(page)
            UIManager:nextTick(function()
                Downloads.manySeries(plugin, page.items or page, mode, question)
            end)
        end)
    end
    local question = L10n.f("Download “%1”?", title)
    Feedback.menu(title, {
        { { text = _("Open"), callback = open } },
        {
            { text = _("Download unread…"), callback = function() download("unread", question) end },
            { text = _("Download all…"), callback = function() download("all", question) end },
        },
    })
end

-- Shared menu of the container lists.
local function containerMenu(title, reload, has_covers)
    return function(nav)
        local row = {}
        if has_covers then row[#row + 1] = nav:layoutButton() end
        row[#row + 1] = { text = _("Reload"), callback = reload }
        Feedback.menu(title, { row })
    end
end

-- Lists whose items open something else. opts: { title, fetch, fallback, entry(item), layout, label, empty_text }
local function openContainers(plugin, opts)
    if Feedback.needsServer(plugin) then return end
    local items, note
    local view = {}
    local function reload()
        Feedback.load(plugin, L10n.f("Loading “%1”…", opts.title), opts.fetch, function(fresh)
            items, note = fresh, nil
            if plugin.navigator and plugin.navigator:isTop(view) then plugin.navigator:refresh() end
        end)
    end
    view.title = opts.title
    view.layout = opts.layout
    view.empty_text = opts.empty_text
    view.subtitle = function() return note or _("Long-press to download everything") end
    view.on_search = function(text) Browser.searchSeries(plugin, text) end
    view.on_menu = containerMenu(opts.title, reload, opts.layout ~= "plain")
    view.entries = function()
        local entries = {}
        for i, item in ipairs(items) do entries[i] = opts.entry(item) end
        return entries
    end
    Feedback.load(plugin, L10n.f("Loading “%1”…", opts.title), opts.fetch, function(fresh)
        items = fresh
        Navigator.open(plugin, view)
    end, function()
        local saved = opts.fallback and opts.fallback() or {}
        if #saved == 0 then return false end
        items, note = saved, _("No connection: showing what is saved")
        Navigator.open(plugin, view)
        return true
    end)
end

function Browser.showLibraries(plugin)
    openContainers(plugin, {
        title = _("Libraries"),
        layout = "plain",
        empty_text = _("The server has no libraries."),
        fetch = function()
            local libs, err = plugin.client:getLibraries()
            if not libs then return nil, err end
            plugin.cache:recordLibraries(libs)
            plugin.cache:flush()
            return libs
        end,
        fallback = function() return plugin.cache:getLibraries() end,
        entry = function(lib)
            local function fetch() return plugin.client:getAllSeries({ library_id = lib.id }) end
            local function open()
                openSeries(plugin, lib.name, fetch, function()
                    local saved = {}
                    for __, s in ipairs(plugin.cache:getAllSeries()) do
                        if s.libraryId == lib.id then saved[#saved + 1] = s end
                    end
                    return saved
                end)
            end
            return {
                text = lib.name,
                callback = open,
                hold_callback = function() showContainerActions(plugin, lib.name, open, fetch) end,
            }
        end,
    })
end

function Browser.showCollections(plugin)
    openContainers(plugin, {
        title = _("Collections"),
        empty_text = _("The server has no collections."),
        fetch = function()
            local page, err = plugin.client:getCollections()
            if not page then return nil, err end
            return page.items
        end,
        entry = function(col)
            local function fetch() return plugin.client:getSeriesForCollection(col.id) end
            local function open() openSeries(plugin, col.name, fetch) end
            return {
                text = col.name,
                subtitle = L10n.f("Series: %1", col.seriesCount or 0),
                status_badge = tostring(col.seriesCount or 0),
                cover_type = "collection",
                cover_id = col.id,
                last_modified = col.lastModified or "",
                callback = open,
                hold_callback = function() showContainerActions(plugin, col.name, open, fetch) end,
            }
        end,
    })
end

function Browser.showReadLists(plugin)
    openContainers(plugin, {
        title = _("Read lists"),
        empty_text = _("The server has no read lists."),
        fetch = function()
            local page, err = plugin.client:getReadLists()
            if not page then return nil, err end
            return page.items
        end,
        entry = function(list)
            local function open()
                openBooks(plugin, list.name, function() return plugin.client:getBooksForReadList(list.id) end)
            end
            return {
                text = list.name,
                subtitle = L10n.f("Chapters: %1", list.booksCount or 0),
                status_badge = tostring(list.booksCount or 0),
                cover_type = "readlist",
                cover_id = list.id,
                last_modified = list.lastModified or "",
                callback = open,
                hold_callback = function()
                    Feedback.menu(list.name, {
                        { { text = _("Open"), callback = open } },
                        {
                            { text = _("Download unread"), callback = function()
                                Downloads.readList(plugin, list, "unread")
                            end },
                            { text = _("Download all"), callback = function()
                                Downloads.readList(plugin, list, "all")
                            end },
                        },
                    })
                end,
            }
        end,
    })
end

-- The Komga home screen.
function Browser.showHub(plugin)
    return Hub.show(plugin, Browser)
end

return Browser
