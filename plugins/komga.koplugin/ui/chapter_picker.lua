-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Series Chapter Browser & Multi-Select Picker
-- 1-tap opens downloaded chapter (or downloads+opens immediately); toggleable Multi-Select;
-- Download Unread, Next N, All, Range (e.g. 1-50), Filter, Sort, and Grid/List toggle.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template

local L10n = require("common/l10n")
local _ = L10n.t
local KomgaGridMenu = require("ui/grid_menu")
local KomgaListMenu = require("ui/list_menu")
local KomgaParse = require("api/komga_parse")
local DownloadPath = require("domain/download_path")
local Selection = require("domain/selection")

local ChapterPicker = {}

local function formatChapterSubtitle(book, is_downloaded)
    local parts = {}
    if book.number and book.number ~= "" then
        parts[#parts + 1] = "#" .. tostring(book.number)
    end
    if book.pagesCount and book.pagesCount > 0 then
        parts[#parts + 1] = T(_("%1p"), book.pagesCount)
    end
    if book.completed then
        parts[#parts + 1] = _("Read")
    elseif book.inProgress and book.page > 0 then
        parts[#parts + 1] = T(_("Page %1"), book.page)
    else
        parts[#parts + 1] = _("Unread")
    end
    if is_downloaded then
        parts[#parts + 1] = "↓ " .. _("Downloaded")
    end
    if book.extension and book.extension ~= ".cbz" then
        parts[#parts + 1] = book.extension:sub(2):upper()
    end
    return table.concat(parts, "  •  ")
end

local function formatChapterStatusBadge(book)
    if book.completed then
        return _("Done")
    elseif book.inProgress and book.page > 0 then
        if book.pagesCount and book.pagesCount > 0 then
            return string.format("%d/%d", book.page, book.pagesCount)
        end
        return tostring(book.page) .. "p"
    end
    return _("New")
end

-- Show chapters for a series (online or offline!).
-- opts: { series = table, books = optional_array, offline_only = bool, title = optional_string }
function ChapterPicker.show(plugin, opts)
    opts = opts or {}
    local series = opts.series
    local all_books = opts.books or {}
    local offline_only = opts.offline_only == true
    local base_title = opts.title or (series and series.title) or _("Chapters")

    local filter_mode = "all" -- "all" | "unread" | "in_progress" | "downloaded"
    local preserve_order = opts.preserve_order == true
    local sort_desc = false
    local select_mode = false
    local selected_ids = {}
    local menu = nil

    local function selectedCount()
        local n = 0
        for _ in pairs(selected_ids) do n = n + 1 end
        return n
    end

    local function downloadedMap()
        local map = {}
        for __, b in ipairs(all_books) do
            local lp = plugin.cache:getLocalPath(b.id)
            if lp then map[b.id] = lp end
        end
        return map
    end

    local function visibleBooks()
        local dl = downloadedMap()
        local dl_bool = {}
        for k in pairs(dl) do dl_bool[k] = true end
        local list = Selection.filterByStatus(all_books, filter_mode, dl_bool)
        if not preserve_order then
            table.sort(list, function(a, b)
                local sa, sb = tonumber(a.sort) or 0, tonumber(b.sort) or 0
                if sa ~= sb then
                    return sort_desc and (sa > sb) or (sa < sb)
                end
                return tostring(a.id) < tostring(b.id)
            end)
        end
        return list, dl
    end

    local function buildTitle()
        local parts = { base_title }
        if filter_mode ~= "all" then
            parts[#parts + 1] = "[" .. filter_mode .. "]"
        end
        if select_mode then
            parts[#parts + 1] = T(_("(%1 selected)"), selectedCount())
        end
        return table.concat(parts, " ")
    end

    local rebuild

    local function openChapter(book)
        local local_path = plugin.cache:getLocalPath(book.id)
        if local_path then
            plugin:openBookFile(local_path)
            return
        end
        if offline_only or not plugin.client then
            UIManager:show(InfoMessage:new{ text = _("Chapter is not downloaded and device is offline."), timeout = 3 })
            return
        end
        -- 1-tap undownloaded chapter: download immediately and open!
        local summary, err = plugin.queue:enqueueBooks({ book }, all_books)
        if not summary then
            UIManager:show(InfoMessage:new{ text = T(_("Cannot download: %1"), tostring(err)), timeout = 3 })
            return
        end
        plugin:startQueueRunner(function()
            if rebuild then rebuild() end
        end, {
            open_book_id = book.id,
        })
    end

    local function showChapterHoldMenu(book)
        local dlg
        local lp = plugin.cache:getLocalPath(book.id)
        local rows = {}

        rows[#rows + 1] = {{
            text = lp and _("Open Chapter") or _("Download & Open"),
            callback = function()
                UIManager:close(dlg)
                openChapter(book)
            end,
        }}

        if not offline_only and plugin.client then
            rows[#rows + 1] = {{
                text = _("⚡ Stream Now (No Download)"),
                callback = function()
                    UIManager:close(dlg)
                    plugin:openStreamReader(book, {
                        series = series,
                        all_books = all_books,
                        on_close = function() if rebuild then rebuild() end end,
                    })
                end,
            }}
        end

        if not lp and not offline_only and plugin.client then
            rows[#rows + 1] = {{
                text = _("Add to Download Queue"),
                callback = function()
                    UIManager:close(dlg)
                    plugin.queue:enqueueBooks({ book }, all_books)
                    plugin:startQueueRunner(function() if rebuild then rebuild() end end)
                end,
            }}
        end

        if plugin.client and not offline_only then
            rows[#rows + 1] = {{
                text = book.completed and _("Mark as Unread") or _("Mark as Read"),
                callback = function()
                    UIManager:close(dlg)
                    plugin:runOnline(function()
                        local ok, err = plugin.sync_engine:markBookReadStatus(book, not book.completed)
                        if not ok then
                            UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                        else
                            if rebuild then rebuild() end
                        end
                    end)
                end,
            }}
        end

        if lp then
            rows[#rows + 1] = {{
                text = _("Delete Local File (keep reading notes)"),
                callback = function()
                    UIManager:close(dlg)
                    UIManager:show(ConfirmBox:new{
                        text = T(_("Delete downloaded file for %1?"), book.title or book.number),
                        ok_text = _("Delete"),
                        ok_callback = function()
                            os.remove(lp)
                            plugin.cache:clearLocalPath(book.id)
                            plugin.cache:flush()
                            if rebuild then rebuild() end
                        end,
                    })
                end,
            }}
        end

        rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}
        dlg = ButtonDialog:new{
            title = (book.title ~= "" and book.title) or ("#" .. tostring(book.number)),
            buttons = rows,
        }
        UIManager:show(dlg)
    end

    local function enqueueIds(ids)
        local chosen = Selection.chosen(all_books, Selection.toSet(ids))
        if #chosen == 0 then
            UIManager:show(InfoMessage:new{ text = _("No matching chapters to download."), timeout = 2 })
            return
        end
        local summary, err = plugin.queue:enqueueBooks(chosen, all_books)
        if not summary then
            UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
            return
        end
        if series and plugin.cover_cache then
            pcall(function()
                local root = plugin.settings:getEffectiveDownloadDir()
                if root then
                    local dir = DownloadPath.dirFor(root, series.title, plugin.queue:_namingOpts())
                    if dir then
                        plugin.cover_cache:saveSeriesFolderCover(plugin.client, series.id, dir, series.lastModified)
                    end
                end
            end)
        end
        if summary.added == 0 then
            UIManager:show(InfoMessage:new{
                text = T(_("All %1 selected chapter(s) are already downloaded or queued."), #chosen),
                timeout = 3,
            })
            return
        end
        plugin:startQueueRunner(function() if rebuild then rebuild() end end)
    end

    local function promptNextN()
        local inp
        inp = InputDialog:new{
            title = _("Download Next N Unread Chapters"),
            input = tostring(plugin.settings:get("default_next_n", 10)),
            input_type = "number",
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(inp) end },
                {
                    text = _("Download"),
                    is_enter_default = true,
                    callback = function()
                        local n = tonumber(inp:getInputText()) or 0
                        UIManager:close(inp)
                        enqueueIds(Selection.nextNUnread(all_books, n))
                    end,
                },
            }},
        }
        UIManager:show(inp)
        inp:onShowKeyboard()
    end

    local function promptRange()
        local inp
        inp = InputDialog:new{
            title = _("Download Chapter Range (e.g. 1-50, 10-, -20)"),
            input = "1-20",
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(inp) end },
                {
                    text = _("Download"),
                    is_enter_default = true,
                    callback = function()
                        local txt = inp:getInputText()
                        UIManager:close(inp)
                        local from_n, to_n, err = Selection.parseRange(txt)
                        if err then
                            UIManager:show(InfoMessage:new{ text = err, timeout = 3 })
                            return
                        end
                        enqueueIds(Selection.rangeIds(all_books, from_n, to_n))
                    end,
                },
            }},
        }
        UIManager:show(inp)
        inp:onShowKeyboard()
    end

    local function showFilterMenu()
        local dlg
        local modes = {
            { "all", _("All Chapters") },
            { "unread", _("Unread Only") },
            { "in_progress", _("In Progress") },
            { "downloaded", _("Downloaded Only") },
        }
        local rows = {}
        for __, m in ipairs(modes) do
            rows[#rows + 1] = {{
                text = (filter_mode == m[1] and "● " or "○ ") .. m[2],
                callback = function()
                    UIManager:close(dlg)
                    filter_mode = m[1]
                    rebuild()
                end,
            }}
        end
        rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}
        dlg = ButtonDialog:new{ title = _("Filter Chapters"), buttons = rows }
        UIManager:show(dlg)
    end

    local function showActions()
        local dlg
        local unread_count = #Selection.unreadIds(all_books)
        local rows = {}

        if select_mode then
            rows[#rows + 1] = {{
                text = T(_("⬇ Download Selected (%1)"), selectedCount()),
                callback = function()
                    UIManager:close(dlg)
                    local ids = {}
                    for id in pairs(selected_ids) do ids[#ids + 1] = id end
                    select_mode = false
                    selected_ids = {}
                    rebuild()
                    enqueueIds(ids)
                end,
            }}
            rows[#rows + 1] = {{
                text = _("Select All Visible"),
                callback = function()
                    UIManager:close(dlg)
                    local vis = visibleBooks()
                    for __, b in ipairs(vis) do selected_ids[b.id] = true end
                    rebuild()
                end,
            }}
            rows[#rows + 1] = {{
                text = _("Clear Selection & Exit Select Mode"),
                callback = function()
                    UIManager:close(dlg)
                    select_mode = false
                    selected_ids = {}
                    rebuild()
                end,
            }}
        else
            if not offline_only and plugin.client then
                rows[#rows + 1] = {{
                    text = T(_("⬇ Download All Unread (%1)"), unread_count),
                    callback = function()
                        UIManager:close(dlg)
                        enqueueIds(Selection.unreadIds(all_books))
                    end,
                }}
                rows[#rows + 1] = {{
                    text = _("⬇ Download Next N Unread…"),
                    callback = function()
                        UIManager:close(dlg)
                        promptNextN()
                    end,
                }}
                rows[#rows + 1] = {{
                    text = T(_("⬇ Download Entire Series (All %1)"), #all_books),
                    callback = function()
                        UIManager:close(dlg)
                        enqueueIds(Selection.allIds(all_books))
                    end,
                }}
                rows[#rows + 1] = {{
                    text = _("⬇ Download Chapter Range…"),
                    callback = function()
                        UIManager:close(dlg)
                        promptRange()
                    end,
                }}
                rows[#rows + 1] = {{
                    text = _("☑ Multi-Select Chapters"),
                    callback = function()
                        UIManager:close(dlg)
                        select_mode = true
                        selected_ids = {}
                        rebuild()
                    end,
                }}
            end
        end

        rows[#rows + 1] = {{
            text = T(_("Filter (%1)"), filter_mode),
            callback = function()
                UIManager:close(dlg)
                showFilterMenu()
            end,
        }}
        rows[#rows + 1] = {{
            text = preserve_order and _("Sort: List Order")
                or (sort_desc and _("Sort: Chapter # Asc ↑") or _("Sort: Chapter # Desc ↓")),
            callback = function()
                UIManager:close(dlg)
                if preserve_order then
                    preserve_order = false
                    sort_desc = false
                else
                    sort_desc = not sort_desc
                end
                rebuild()
            end,
        }}

        if series and plugin.client and not offline_only then
            rows[#rows + 1] = {{
                text = _("Mark Series as Read"),
                callback = function()
                    UIManager:close(dlg)
                    plugin:runOnline(function()
                        local ok = plugin.sync_engine:markSeriesReadStatus(series, true)
                        if ok then
                            for __, b in ipairs(all_books) do b.completed = true; b.inProgress = false end
                            rebuild()
                        end
                    end)
                end,
            }}
            rows[#rows + 1] = {{
                text = _("Mark Series as Unread"),
                callback = function()
                    UIManager:close(dlg)
                    plugin:runOnline(function()
                        local ok = plugin.sync_engine:markSeriesReadStatus(series, false)
                        if ok then
                            for __, b in ipairs(all_books) do b.completed = false; b.inProgress = false; b.page = 0 end
                            rebuild()
                        end
                    end)
                end,
            }}
        end

        local q_stats = plugin.queue:getStats()
        rows[#rows + 1] = {{
            text = T(_("Download Queue (%1 active)"), q_stats.active),
            callback = function()
                UIManager:close(dlg)
                plugin:showQueueDialog()
            end,
        }}

        rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}

        dlg = ButtonDialog:new{ title = base_title, buttons = rows }
        UIManager:show(dlg)
    end

    local function buildEntries()
        local vis, dl = visibleBooks()
        local entries = {}
        for __, book in ipairs(vis) do
            local is_dl = dl[book.id] ~= nil
            local label = (book.title and book.title ~= "") and book.title or ("Chapter " .. tostring(book.number))
            if book.number and book.number ~= "" and not label:find(tostring(book.number), 1, true) then
                label = "#" .. tostring(book.number) .. " — " .. label
            end
            entries[#entries + 1] = {
                text = label,
                subtitle = formatChapterSubtitle(book, is_dl),
                cover_type = "book",
                cover_id = book.id,
                last_modified = book.lastModified or "",
                select_id = book.id,
                downloaded_badge = is_dl and "↓" or nil,
                status_badge = formatChapterStatusBadge(book),
                book = book,
                callback = function()
                    if select_mode then
                        if selected_ids[book.id] then
                            selected_ids[book.id] = nil
                        else
                            selected_ids[book.id] = true
                        end
                        rebuild()
                    else
                        openChapter(book)
                    end
                end,
                hold_callback = function()
                    showChapterHoldMenu(book)
                end,
            }
        end
        if #entries == 0 then
            entries[1] = { text = _("No chapters match the current filter.") }
        end
        return entries
    end

    rebuild = function()
        if not menu then return end
        menu.select_mode = select_mode
        menu.selected_ids = selected_ids
        menu:switchItemTable(buildTitle(), buildEntries(), 1)
    end

    local function openMenu()
        local use_grid = plugin.settings:get("view_mode", "grid") == "grid"
        local MenuClass = use_grid and KomgaGridMenu or KomgaListMenu
        menu = MenuClass:new{
            title = buildTitle(),
            item_table = buildEntries(),
            is_borderless = true,
            is_popout = false,
            width = Device.screen:getWidth(),
            height = Device.screen:getHeight(),
            columns = plugin.settings:get("grid_columns", 3),
            grid_rows = plugin.settings:get("grid_rows", 3),
            list_rows = plugin.settings:get("list_rows", 6),
            cover_cache = plugin.cover_cache,
            on_page_changed = function(missing_entries, _start_idx, _end_idx, attempted_keys)
                if offline_only or not plugin.client or not plugin.cover_cache then
                    return 0
                end
                if not plugin.settings:get("cache_covers", true) then
                    return 0
                end
                if NetworkMgr and NetworkMgr.isOnline and not NetworkMgr:isOnline() then
                    return 0
                end
                local res = plugin.cover_cache:fetchMissingForEntries(plugin.client, missing_entries, {
                    attempted = attempted_keys,
                    never_update = plugin.settings:get("never_update_covers", false),
                })
                return res and res.fetched or 0
            end,
            select_mode = select_mode,
            selected_ids = selected_ids,
            title_bar_left_icon = "appbar.menu",
            onLeftButtonTap = showActions,
        }
        UIManager:show(menu)
    end

    if #all_books == 0 and series and plugin.client and not offline_only then
        plugin:runOnline(function()
            Trapper:wrap(function()
                Trapper:info(T(_("Loading chapters for %1…"), series.title))
                local page, err = plugin.client:getBooksForSeries(series.id)
                Trapper:clear()
                if not page then
                    -- Fallback to cached chapters if available!
                    local cached = plugin.cache:getBooksInSeries(series.id)
                    if #cached > 0 then
                        all_books = cached
                        offline_only = true
                        UIManager:show(InfoMessage:new{
                            text = T(_("Server unreachable (%1). Showing cached chapters."), tostring(err)),
                            timeout = 3,
                        })
                        openMenu()
                    else
                        UIManager:show(InfoMessage:new{ text = T(_("Failed to load chapters: %1"), tostring(err)), timeout = 3 })
                    end
                    return
                end
                all_books = KomgaParse.applySeriesContext(page.items, series)
                plugin.cache:recordSeries(series)
                plugin.cache:recordBooks(all_books, true)
                plugin.cache:flush()
                -- Prefetch first page of chapter thumbnails asynchronously if cover caching is on
                if plugin.settings:get("cache_covers", true) and plugin.cover_cache then
                    for i = 1, math.min(9, #all_books) do
                        local b = all_books[i]
                        if not plugin.cover_cache:getCoverPath("book", b.id) then
                            pcall(plugin.cover_cache.fetchCover, plugin.cover_cache,
                                plugin.client, "book", b.id, b.lastModified)
                        end
                    end
                end
                openMenu()
            end)
        end)
    else
        openMenu()
    end
end

return ChapterPicker
