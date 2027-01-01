-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Chapters View
-- Tap opens a downloaded chapter, or downloads and opens it. Long press: every action for one chapter.
-- The menu button acts on the chapters left by the current filter.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ConfirmBox = require("ui/widget/confirmbox")
local UIManager = require("ui/uimanager")

local L10n = require("common/l10n")
local _ = L10n.t
local DownloadPath = require("domain/download_path")
local Downloads = require("ui/downloads")
local Feedback = require("ui/feedback")
local KomgaParse = require("api/komga_parse")
local Messages = require("common/messages")
local Navigator = require("ui/navigator")
local Selection = require("domain/selection")

local ChapterPicker = {}

local STATUS_FILTERS = {
    { "all", function() return _("All") end },
    { "unread", function() return _("Unread") end },
    { "in_progress", function() return _("In progress") end },
    { "downloaded", function() return _("Downloaded") end },
}

local function filterName(mode)
    for __, f in ipairs(STATUS_FILTERS) do
        if f[1] == mode then return f[2]() end
    end
    return nil
end

-- "Cap. 12 — Title", without repeating the number when the title already is one.
function ChapterPicker.bookLabel(book, with_series)
    local label = Messages.chapterLabel(book)
    local title = type(book.title) == "string" and book.title or ""
    local number = tostring(book.number or "")
    if title ~= "" and title ~= label and title ~= number and title ~= "#" .. number then
        label = label .. " — " .. title
    end
    if with_series and book.seriesTitle and book.seriesTitle ~= "" then
        label = book.seriesTitle .. " · " .. label
    end
    return label
end

function ChapterPicker.bookSubtitle(book, is_downloaded)
    local parts = {}
    local page, pages = tonumber(book.page) or 0, tonumber(book.pagesCount) or 0
    if book.completed then
        parts[#parts + 1] = _("Read")
    elseif book.inProgress and page > 0 then
        parts[#parts + 1] = pages > 0 and L10n.f("Page %1 of %2", page, pages) or L10n.f("Page %1", page)
    else
        parts[#parts + 1] = _("Unread")
    end
    if pages > 0 and not (book.inProgress and page > 0) then
        parts[#parts + 1] = L10n.f("%1 pages", pages)
    end
    if is_downloaded then parts[#parts + 1] = _("Downloaded") end
    if book.extension and book.extension ~= ".cbz" and book.extension ~= "" then
        parts[#parts + 1] = book.extension:sub(2):upper()
    end
    return table.concat(parts, " · ")
end

-- "✓" when read, "7/20" while reading, nothing when unread.
function ChapterPicker.bookBadge(book)
    if book.completed then return "✓" end
    local page, pages = tonumber(book.page) or 0, tonumber(book.pagesCount) or 0
    if book.inProgress and page > 0 then
        return pages > 0 and string.format("%d/%d", page, pages) or tostring(page)
    end
    return nil
end

local function bookProgress(book)
    local page, pages = tonumber(book.page) or 0, tonumber(book.pagesCount) or 0
    if book.completed or not book.inProgress or page <= 0 or pages <= 0 then return nil end
    return math.min(1, page / pages)
end

-- Reading and downloading update the local cache; bring those marks into the listed chapters.
local function refreshFromCache(plugin, books, series)
    local read, reading = 0, 0
    for __, b in ipairs(books) do
        local cached = plugin.cache:getBook(b.id)
        if cached then
            b.completed = cached.completed == true
            b.inProgress = cached.inProgress == true
            b.page = cached.page
        end
        if b.completed then
            read = read + 1
        elseif b.inProgress then
            reading = reading + 1
        end
    end
    -- With every chapter at hand, the counters of the parent list can be corrected too.
    if series and #books > 0 and #books >= (tonumber(series.booksCount) or 0) then
        series.booksCount = #books
        series.booksReadCount = read
        series.booksInProgressCount = reading
        series.booksUnreadCount = #books - read - reading
    end
end

-- Open one chapter: the downloaded file, or download it first.
function ChapterPicker.openBook(plugin, book, all_books, on_update)
    local local_path = plugin.cache:getLocalPath(book.id)
    if local_path then
        plugin:openBookFile(local_path)
        return
    end
    if Feedback.needsServer(plugin) then return end
    local summary, err = plugin.queue:enqueueBooks({ book }, all_books or { book })
    if not summary then
        Feedback.error(err)
        return
    end
    -- The file was already in the folder, just not known yet.
    local_path = plugin.cache:getLocalPath(book.id)
    if local_path then
        plugin:openBookFile(local_path)
        return
    end
    plugin:startQueueRunner(on_update, { open_book_id = book.id })
end

function ChapterPicker.deleteLocal(plugin, book, on_done)
    local path = plugin.cache:getLocalPath(book.id)
    if not path then return end
    UIManager:show(ConfirmBox:new{
        text = L10n.f("Delete “%1” from the device?\nYour notes and reading position are kept.",
            ChapterPicker.bookLabel(book)),
        ok_text = _("Delete"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            local removed, err = os.remove(path)
            if not removed and plugin.cache:getLocalPath(book.id) then
                Feedback.info(L10n.f("Could not delete the file:\n%1", tostring(err)), 5)
                return
            end
            plugin.cache:clearLocalPath(book.id)
            plugin.cache:flush()
            if on_done then on_done() end
        end,
    })
end

-- ctx: { series, all_books, refresh }
function ChapterPicker.showBookActions(plugin, book, ctx)
    ctx = ctx or {}
    local refresh = ctx.refresh or function() end
    local downloaded = plugin.cache:getLocalPath(book.id) ~= nil
    local rows = {}
    if downloaded then
        rows[#rows + 1] = {
            { text = _("Open"), callback = function() ChapterPicker.openBook(plugin, book, ctx.all_books, refresh) end },
            { text = _("Delete from device"), callback = function() ChapterPicker.deleteLocal(plugin, book, refresh) end },
        }
    elseif plugin.client then
        rows[#rows + 1] = {
            { text = _("Read online"), callback = function()
                plugin:openStreamReader(book, { series = ctx.series, all_books = ctx.all_books, on_close = refresh })
            end },
            { text = _("Download and open"), callback = function()
                ChapterPicker.openBook(plugin, book, ctx.all_books, refresh)
            end },
        }
        rows[#rows + 1] = {
            { text = _("Download only"), callback = function()
                Downloads.books(plugin, { book }, ctx.all_books, { on_done = refresh })
            end },
        }
    end
    if plugin.client then
        rows[#rows + 1] = {{
            text = book.completed and _("Mark as unread") or _("Mark as read"),
            callback = function()
                Feedback.load(plugin, _("Saving…"), function()
                    return plugin.sync_engine:markBookReadStatus(book, not book.completed)
                end, function() refresh() end)
            end,
        }}
    end
    Feedback.menu(ChapterPicker.bookLabel(book, not ctx.series), rows)
end

-- Folder art next to the downloaded chapters, so KOReader's file browser shows the series cover.
local function saveFolderCover(plugin, series)
    pcall(function()
        local root = plugin.settings:getEffectiveDownloadDir()
        local dir = root and DownloadPath.dirFor(root, series.title, plugin.queue:_namingOpts())
        if dir then
            plugin.cover_cache:saveSeriesFolderCover(plugin.client, series.id, dir, series.lastModified)
        end
    end)
end

-- Push the chapters view. opts: { series, books, title, subtitle, preserve_order, refetch }
function ChapterPicker.showBooks(plugin, opts)
    local series = opts.series
    local all_books = opts.books or {}
    local preserve_order = opts.preserve_order == true
    local sort_desc = false
    local status = "all"
    local downloaded = {}
    local view = {}

    local function refresh(reset_page)
        local nav = plugin.navigator
        if nav and nav:isTop(view) then nav:refresh(reset_page == true) end
    end

    -- Chapters the reader is looking at: status filter + text filter.
    local function filteredBooks()
        local out = {}
        for __, entry in ipairs(view.visible or {}) do out[#out + 1] = entry.book end
        return out
    end

    local function selectedBooks()
        return Selection.chosen(all_books, view.selected_ids or {})
    end

    local function setSelecting(on)
        view.selected_ids = on and {} or nil
        refresh()
    end

    local function download(books, title)
        if #books > 1 and series and plugin.client and plugin:isConnected() then
            saveFolderCover(plugin, series)
        end
        Downloads.books(plugin, books, all_books, { title = title, on_done = refresh })
    end

    local function markSeries(is_read)
        Feedback.load(plugin, _("Saving…"), function()
            return plugin.sync_engine:markSeriesReadStatus(series, is_read)
        end, function()
            for __, b in ipairs(all_books) do
                b.completed = is_read
                b.inProgress = false
                b.page = is_read and b.pagesCount or 0
            end
            refresh()
        end)
    end

    local function showStatusFilter()
        local rows = {}
        for __, f in ipairs(STATUS_FILTERS) do
            rows[#rows + 1] = {{
                text = f[2]() .. (status == f[1] and "  ✓" or ""),
                callback = function()
                    status = f[1]
                    refresh(true)
                end,
            }}
        end
        Feedback.menu(_("Show"), rows)
    end

    local function showSelectionMenu(nav)
        local chosen = selectedBooks()
        Feedback.menu(L10n.f("%1 selected", #chosen), {
            { { text = L10n.f("Download (%1)", #chosen), enabled = #chosen > 0, callback = function()
                setSelecting(false)
                download(chosen, _("Download the selected chapters?"))
            end } },
            {
                { text = L10n.f("Select all (%1)", #(view.visible or {})), callback = function()
                    for __, b in ipairs(filteredBooks()) do view.selected_ids[b.id] = true end
                    nav:refresh()
                end },
                { text = _("Select none"), callback = function() setSelecting(true) end },
            },
            { { text = _("Stop selecting"), callback = function() setSelecting(false) end } },
        })
    end

    local function showMenu(nav)
        if view.selected_ids then
            showSelectionMenu(nav)
            return
        end
        local books = filteredBooks()
        local unread = Selection.chosen(books, Selection.toSet(Selection.unreadIds(books)))
        local rows = {}
        if plugin.client and #all_books > 0 then
            rows[#rows + 1] = {
                { text = L10n.f("Download unread (%1)", #unread), enabled = #unread > 0, callback = function()
                    download(unread, _("Download the unread chapters?"))
                end },
                { text = L10n.f("Download all (%1)", #books), enabled = #books > 0, callback = function()
                    download(books, _("Download all these chapters?"))
                end },
            }
            rows[#rows + 1] = {
                { text = _("Next unread ones…"), callback = function()
                    Downloads.askNextN(plugin, function(n)
                        download(Selection.chosen(books, Selection.toSet(Selection.nextNUnread(books, n))))
                    end)
                end },
                { text = _("From one to another…"), callback = function()
                    Downloads.askRange(function(from_n, to_n)
                        download(Selection.chosen(books, Selection.toSet(Selection.rangeIds(books, from_n, to_n))))
                    end)
                end },
            }
            rows[#rows + 1] = { { text = _("Select chapters…"), callback = function() setSelecting(true) end } }
        end
        rows[#rows + 1] = {
            { text = L10n.f("Show: %1", filterName(status)), callback = showStatusFilter },
            {
                text = preserve_order and _("Sort by number")
                    or (sort_desc and _("Oldest first") or _("Newest first")),
                callback = function()
                    if preserve_order then
                        preserve_order = false
                    else
                        sort_desc = not sort_desc
                    end
                    refresh(true)
                end,
            },
        }
        if series and plugin.client then
            rows[#rows + 1] = {
                { text = _("Mark all as read"), callback = function() markSeries(true) end },
                { text = _("Mark all as unread"), callback = function() markSeries(false) end },
            }
        end
        local last = { nav:layoutButton() }
        if opts.refetch and plugin.client then
            last[2] = { text = _("Reload"), callback = function()
                Feedback.load(plugin, _("Loading chapters…"), opts.refetch, function(books_now)
                    all_books = books_now
                    refresh()
                end)
            end }
        end
        rows[#rows + 1] = last
        rows[#rows + 1] = { {
            text = L10n.f("Download queue (%1)", plugin.queue:getStats().active),
            callback = function() plugin:showQueueDialog() end,
        } }
        Feedback.menu(opts.title or (series and series.title) or _("Chapters"), rows)
    end

    view.title = opts.title or (series and series.title) or _("Chapters")
    view.subtitle = function()
        if view.selected_ids then
            return L10n.f("%1 selected · use the menu to download them", #selectedBooks())
        end
        return opts.subtitle or L10n.f("Chapters: %1", #all_books)
    end
    view.empty_text = opts.empty_text or _("There are no chapters here.")
    view.on_menu = showMenu
    view.on_search = opts.on_search
    view.total = function() return #all_books end
    view.filter_label = function() return status ~= "all" and filterName(status) or nil end
    view.clear_filter = function() status = "all" end
    view.entries = function()
        refreshFromCache(plugin, all_books, series)
        downloaded = {}
        for __, b in ipairs(all_books) do
            if plugin.cache:getLocalPath(b.id) then downloaded[b.id] = true end
        end
        local list = Selection.filterByStatus(all_books, status, downloaded)
        if not preserve_order then
            table.sort(list, function(a, b)
                local sa, sb = tonumber(a.sort) or 0, tonumber(b.sort) or 0
                if sa ~= sb then
                    if sort_desc then return sa > sb end
                    return sa < sb
                end
                return tostring(a.id) < tostring(b.id)
            end)
        end
        local entries = {}
        for __, book in ipairs(list) do
            local label = ChapterPicker.bookLabel(book, series == nil)
            entries[#entries + 1] = {
                text = label,
                search_text = label .. " " .. tostring(book.number or "") .. " " .. (book.seriesTitle or ""),
                subtitle = ChapterPicker.bookSubtitle(book, downloaded[book.id]),
                cover_type = "book",
                cover_id = book.id,
                last_modified = book.lastModified or "",
                select_id = book.id,
                downloaded_badge = downloaded[book.id] and "↓" or nil,
                status_badge = ChapterPicker.bookBadge(book),
                progress_ratio = bookProgress(book),
                book = book,
                callback = function()
                    if view.selected_ids then
                        view.selected_ids[book.id] = not view.selected_ids[book.id] or nil
                        refresh()
                    else
                        ChapterPicker.openBook(plugin, book, all_books, refresh)
                    end
                end,
                hold_callback = function()
                    ChapterPicker.showBookActions(plugin, book, {
                        series = series,
                        all_books = all_books,
                        refresh = refresh,
                    })
                end,
            }
        end
        return entries
    end
    return Navigator.open(plugin, view)
end

-- Fetch every chapter of a series and remember them for offline use.
function ChapterPicker.fetchSeriesBooks(plugin, series)
    local page, err = plugin.client:getBooksForSeries(series.id)
    if not page then return nil, err end
    local books = KomgaParse.applySeriesContext(page.items, series)
    plugin.cache:recordSeries(series)
    plugin.cache:recordBooks(books, true)
    plugin.cache:flush()
    return books
end

-- Open the chapters of a series. Without a server connection, whatever is known locally is shown.
-- opts: { series, books, offline_only, on_search }
function ChapterPicker.show(plugin, opts)
    local series = opts.series
    local function showLocal(note)
        local books = opts.books or plugin.cache:getBooksInSeries(series.id)
        if #books == 0 then return false end
        ChapterPicker.showBooks(plugin, {
            series = series,
            books = books,
            on_search = opts.on_search,
            subtitle = note,
            refetch = plugin.client and function() return ChapterPicker.fetchSeriesBooks(plugin, series) end or nil,
        })
        return true
    end

    if opts.offline_only or not plugin.client then
        if not showLocal() then Feedback.info(_("There are no chapters here.")) end
        return
    end
    Feedback.load(plugin, L10n.f("Loading “%1”…", Messages.shorten(series.title or "", 40)), function()
        return ChapterPicker.fetchSeriesBooks(plugin, series)
    end, function(books)
        ChapterPicker.showBooks(plugin, {
            series = series,
            books = books,
            on_search = opts.on_search,
            refetch = function() return ChapterPicker.fetchSeriesBooks(plugin, series) end,
        })
    end, function()
        return showLocal(_("No connection: showing what is saved"))
    end)
end

return ChapterPicker
