-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Visual Online + Offline Hub & Multi-Series Batch Browser
-- KILLER UX:
--   1. Instant Offline Library even with Wi-Fi OFF!
--   2. Long-press ANY Series -> Download Entire Series / All Unread / Next N / Range / Mark Read / Details!
--   3. Multi-Series Batch Mode right inside All Series / Library / Collection / Search!
--   4. Long-press Library or Collection -> Download Entire Collection / Library in one tap!
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template

local L10n = require("common/l10n")
local _ = L10n.t
local KomgaGridMenu = require("ui/grid_menu")
local KomgaListMenu = require("ui/list_menu")
local ChapterPicker = require("ui/chapter_picker")
local KomgaParse = require("api/komga_parse")
local ReaderBridge = require("domain/reader_bridge")
local Selection = require("domain/selection")

local Browser = {}

local function seriesSubtitle(series, downloaded_count)
    local parts = {}
    parts[#parts + 1] = T(_("%1 ch"), series.booksCount or 0)
    if downloaded_count and downloaded_count > 0 then
        parts[#parts + 1] = T(_("%1 ↓"), downloaded_count)
    end
    if series.booksUnreadCount and series.booksUnreadCount > 0 then
        parts[#parts + 1] = T(_("%1 unread"), series.booksUnreadCount)
    elseif (series.booksCount or 0) > 0 and (series.booksInProgressCount or 0) == 0 then
        parts[#parts + 1] = _("Completed")
    end
    if series.booksInProgressCount and series.booksInProgressCount > 0 then
        parts[#parts + 1] = T(_("%1 reading"), series.booksInProgressCount)
    end
    return table.concat(parts, "  •  ")
end

local function seriesStatusBadge(series)
    local unread = series.booksUnreadCount or 0
    local in_prog = series.booksInProgressCount or 0
    local total = series.booksCount or 0
    if unread > 0 then
        return T(_("%1 new"), unread)
    elseif in_prog > 0 then
        return T(_("%1 reading"), in_prog)
    elseif total > 0 then
        return _("Done")
    end
    return nil
end

local function seriesDownloadedBadge(series, dl_count)
    if not dl_count or dl_count <= 0 then return nil end
    local total = series.booksCount or dl_count
    return string.format("%d/%d ↓", dl_count, total)
end

-- Prefetch covers for visible series/collections without flushing settings!
local function prefetchCovers(plugin, kind, items, limit)
    if not plugin.settings:get("cache_covers", true) or not plugin.cover_cache or not plugin.client then
        return
    end
    local cap = math.min(limit or 9, #items)
    for i = 1, cap do
        local it = items[i]
        if it and it.id and not plugin.cover_cache:getCoverPath(kind, it.id) then
            pcall(plugin.cover_cache.fetchCover, plugin.cover_cache, plugin.client, kind, it.id, it.lastModified)
        end
    end
end

-- Build a reusable per-page cover loader for KomgaGridMenu / KomgaListMenu (loads covers for Page 2, 3, ... N!).
local function makeCoverPageHandler(plugin, offline_only)
    return function(missing_entries, _start_idx, _end_idx, attempted_keys)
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
    end
end

-- Show Series Details & Synopsis viewer
local function showSeriesDetails(series, downloaded_count)
    local lines = {
        series.title or _("Untitled"),
        "",
        T(_("Chapters: %1 (Downloaded: %2, Unread: %3)"),
            series.booksCount or 0, downloaded_count or 0, series.booksUnreadCount or 0),
    }
    if series.status and series.status ~= "" then
        lines[#lines + 1] = T(_("Status: %1"), series.status)
    end
    if series.readingDirection and series.readingDirection ~= "" then
        lines[#lines + 1] = T(_("Reading Direction: %1"), series.readingDirection)
    end
    if type(series.genres) == "table" and #series.genres > 0 then
        lines[#lines + 1] = T(_("Genres: %1"), table.concat(series.genres, ", "))
    end
    if series.summary and series.summary ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = series.summary
    end
    UIManager:show(TextViewer:new{
        title = series.title or _("Series Details"),
        text = table.concat(lines, "\n"),
    })
end

-- Execute a single-series batch download right from ANY Series view!
local function triggerSeriesBatchDownload(plugin, series, mode, opts, on_done)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Komga server not configured."), timeout = 3 })
        return
    end
    local space_ok, _avail_mb, space_err = plugin.queue:checkStorageSpace()
    if not space_ok then
        UIManager:show(InfoMessage:new{
            text = T(_("Download blocked by storage guardrail:\n%1"), tostring(space_err)),
            timeout = 5,
        })
        return
    end
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(T(_("Planning chapters for %1…"), series.title or series.id))
            local res, err = plugin.queue:enqueueSeries(series, mode, opts)
            Trapper:clear()
            if not res then
                UIManager:show(InfoMessage:new{ text = T(_("Failed to enqueue series: %1"), tostring(err)), timeout = 4 })
                return
            end
            if res.added == 0 then
                UIManager:show(InfoMessage:new{
                    text = T(_("%1: all %2 matching chapter(s) already downloaded or queued."),
                        series.title, res.selected_chapters),
                    timeout = 3,
                })
                return
            end
            UIManager:show(InfoMessage:new{
                text = T(_("Queued %1 chapter(s) from %2 (%3 skipped). Starting download…"),
                    res.added, series.title, res.skipped),
                timeout = 2,
            })
            plugin:startQueueRunner(on_done, { skip_space_check = true })
        end)
    end)
end

-- Execute Multi-Series Batch Download across multiple selected series (or a full Collection / Library)!
local function triggerMultiSeriesBatchDownload(plugin, series_list, mode, label, on_done)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Komga server not configured."), timeout = 3 })
        return
    end
    if #series_list == 0 then
        UIManager:show(InfoMessage:new{ text = _("No series selected."), timeout = 2 })
        return
    end
    local space_ok, _avail_mb, space_err = plugin.queue:checkStorageSpace()
    if not space_ok then
        UIManager:show(InfoMessage:new{
            text = T(_("Batch download blocked by storage guardrail:\n%1"), tostring(space_err)),
            timeout = 5,
        })
        return
    end
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(T(_("Planning %1 series (%2)…"), #series_list, label or mode))
            local agg = plugin.queue:enqueueMultipleSeries(series_list, mode)
            Trapper:clear()
            if agg.added == 0 then
                UIManager:show(InfoMessage:new{
                    text = T(_("All chapters across %1 series are already downloaded or queued."), agg.series_count),
                    timeout = 3,
                })
                return
            end
            UIManager:show(InfoMessage:new{
                text = T(_("Queued %1 chapter(s) across %2 series (%3 skipped). Starting batch download…"),
                    agg.added, agg.series_count, agg.skipped),
                timeout = 2,
            })
            plugin:startQueueRunner(on_done, { skip_space_check = true })
        end)
    end)
end

-- KILLER UX #1: Long-press Series Action Menu (download ENTIRE manga directly from any main list/grid!)
function Browser.showSeriesActionMenu(plugin, series, opts)
    opts = opts or {}
    local on_changed = opts.on_changed
    local offline_only = opts.offline_only == true
    local dl_count = plugin.cache:countDownloadedInSeries(series.id)
    local dlg

    local function promptSeriesNextN()
        local inp
        inp = InputDialog:new{
            title = T(_("Next N Unread — %1"), series.title),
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
                        if n > 0 then
                            triggerSeriesBatchDownload(plugin, series, "next_n", { n = n }, on_changed)
                        end
                    end,
                },
            }},
        }
        UIManager:show(inp)
        inp:onShowKeyboard()
    end

    local function promptSeriesRange()
        local inp
        inp = InputDialog:new{
            title = T(_("Chapter Range (e.g. 1-50) — %1"), series.title),
            input = "1-50",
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
                        triggerSeriesBatchDownload(plugin, series, "range", { from = from_n, to = to_n }, on_changed)
                    end,
                },
            }},
        }
        UIManager:show(inp)
        inp:onShowKeyboard()
    end

    local rows = {}
    local is_subscribed = plugin.cache:isSubscribed(series.id)

    rows[#rows + 1] = {{
        text = is_subscribed
            and _("★ Unsubscribe from Series")
            or _("☆ Subscribe to Series (Auto-Sync)"),
        callback = function()
            UIManager:close(dlg)
            if is_subscribed then
                plugin.cache:unsubscribeSeries(series.id)
                plugin.cache:flush()
                UIManager:show(InfoMessage:new{
                    text = T(_("Unsubscribed from %1."), series.title or series.id),
                    timeout = 2,
                })
            else
                plugin.cache:subscribeSeries(series.id, series)
                plugin.cache:flush()
                UIManager:show(InfoMessage:new{
                    text = T(_("Subscribed to %1! Use 'Sync Subscriptions' to pull new chapters."), series.title or series.id),
                    timeout = 3,
                })
            end
            if on_changed then on_changed() end
        end,
    }}

    if not offline_only and plugin.client then
        rows[#rows + 1] = {{
            text = _("⚡ Stream Now (No Download)"),
            callback = function()
                UIManager:close(dlg)
                plugin:runOnline(function()
                    Trapper:wrap(function()
                        Trapper:info(T(_("Loading chapters for %1…"), series.title or series.id))
                        local page, err = plugin.client:getBooksForSeries(series.id)
                        Trapper:clear()
                        if not page or not page.items or #page.items == 0 then
                            UIManager:show(InfoMessage:new{
                                text = T(_("Error: %1"), tostring(err or _("No chapters match the current filter."))),
                                timeout = 3,
                            })
                            return
                        end
                        local books = KomgaParse.applySeriesContext(page.items, series)
                        plugin.cache:recordSeries(series)
                        plugin.cache:recordBooks(books, true)
                        plugin.cache:flush()
                        -- Pick first in-progress or first unread chapter (fallback: first chapter)
                        local target = books[1]
                        for __, b in ipairs(books) do
                            if b.inProgress then target = b; break end
                        end
                        if target == books[1] and target.completed then
                            for __, b in ipairs(books) do
                                if not b.completed then target = b; break end
                            end
                        end
                        plugin:openStreamReader(target, {
                            series = series,
                            all_books = books,
                            on_close = on_changed,
                        })
                    end)
                end)
            end,
        }}
        rows[#rows + 1] = {{
            text = T(_("⬇ Download Entire Series (all %1 chapters)"), series.booksCount or "?"),
            callback = function()
                UIManager:close(dlg)
                triggerSeriesBatchDownload(plugin, series, "all", nil, on_changed)
            end,
        }}
        rows[#rows + 1] = {{
            text = T(_("⬇ Download All Unread (%1 chapters)"), series.booksUnreadCount or "?"),
            callback = function()
                UIManager:close(dlg)
                triggerSeriesBatchDownload(plugin, series, "unread", nil, on_changed)
            end,
        }}
        rows[#rows + 1] = {{
            text = _("⬇ Download Next N Unread…"),
            callback = function()
                UIManager:close(dlg)
                promptSeriesNextN()
            end,
        }}
        rows[#rows + 1] = {{
            text = _("⬇ Download Chapter Range…"),
            callback = function()
                UIManager:close(dlg)
                promptSeriesRange()
            end,
        }}
    end

    rows[#rows + 1] = {{
        text = _("Open Chapters…"),
        callback = function()
            UIManager:close(dlg)
            ChapterPicker.show(plugin, {
                series = series,
                books = offline_only and series.downloadedBooks or nil,
                offline_only = offline_only,
            })
        end,
    }}

    if not offline_only and plugin.client then
        rows[#rows + 1] = {{
            text = _("Mark Series as Read"),
            callback = function()
                UIManager:close(dlg)
                plugin:runOnline(function()
                    local ok, err = plugin.sync_engine:markSeriesReadStatus(series, true)
                    if not ok then
                        UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                    else
                        UIManager:show(InfoMessage:new{ text = _("Series marked as read."), timeout = 2 })
                        if on_changed then on_changed() end
                    end
                end)
            end,
        }}
        rows[#rows + 1] = {{
            text = _("Mark Series as Unread"),
            callback = function()
                UIManager:close(dlg)
                plugin:runOnline(function()
                    local ok, err = plugin.sync_engine:markSeriesReadStatus(series, false)
                    if not ok then
                        UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                    else
                        UIManager:show(InfoMessage:new{ text = _("Series marked as unread."), timeout = 2 })
                        if on_changed then on_changed() end
                    end
                end)
            end,
        }}
    end

    rows[#rows + 1] = {{
        text = _("Series Details & Synopsis"),
        callback = function()
            UIManager:close(dlg)
            showSeriesDetails(series, dl_count)
        end,
    }}
    rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}

    dlg = ButtonDialog:new{
        title = series.title or _("Series"),
        buttons = rows,
    }
    UIManager:show(dlg)
end

-- Display a list/grid of Series with BOTH:
--   - Long-press Series Action Menu (Download Entire Series / Unread / Next N / Range!)
--   - Multi-Series Batch Mode right inside the main Series grid/list!
function Browser.showSeriesView(plugin, opts)
    opts = opts or {}
    local title = opts.title or _("Series")
    local series_list = opts.series or {}
    local offline_only = opts.offline_only == true
    local fetch_fn = opts.fetch_fn

    local select_mode = false
    local selected_ids = {}
    local menu = nil

    local function selectedSeries()
        local out = {}
        for __, s in ipairs(series_list) do
            if selected_ids[s.id] then out[#out + 1] = s end
        end
        return out
    end

    local function selectedCount()
        local n = 0
        for _ in pairs(selected_ids) do n = n + 1 end
        return n
    end

    local rebuild

    local function buildTitle()
        if select_mode then
            return T(_("%1 — Select Series (%2)"), title, selectedCount())
        end
        return T(_("%1 (%2)"), title, #series_list)
    end

    local function buildEntries()
        local entries = {}
        for __, series in ipairs(series_list) do
            local dl_count = series.downloadedCount or plugin.cache:countDownloadedInSeries(series.id)
            local total_ch = tonumber(series.booksCount) or 0
            local read_ch = tonumber(series.booksReadCount) or 0
            if read_ch == 0 and total_ch > 0 and series.booksUnreadCount ~= nil then
                local unread_ch = tonumber(series.booksUnreadCount) or 0
                local inprog_ch = tonumber(series.booksInProgressCount) or 0
                read_ch = math.max(0, total_ch - unread_ch - inprog_ch)
            end
            local progress_ratio = (total_ch > 0) and math.min(1, read_ch / total_ch) or 0
            local download_ratio = (total_ch > 0) and math.min(1, dl_count / total_ch) or 0
            entries[#entries + 1] = {
                text = series.title or _("Untitled"),
                subtitle = seriesSubtitle(series, dl_count),
                cover_type = "series",
                cover_id = series.id,
                last_modified = series.lastModified or "",
                select_id = series.id,
                subscribed = plugin.cache:isSubscribed(series.id),
                progress_ratio = progress_ratio,
                download_ratio = download_ratio,
                downloaded_badge = seriesDownloadedBadge(series, dl_count),
                status_badge = seriesStatusBadge(series),
                series = series,
                callback = function()
                    if select_mode then
                        if selected_ids[series.id] then
                            selected_ids[series.id] = nil
                        else
                            selected_ids[series.id] = true
                        end
                        rebuild()
                    else
                        ChapterPicker.show(plugin, {
                            series = series,
                            books = offline_only and series.downloadedBooks or nil,
                            offline_only = offline_only,
                        })
                    end
                end,
                hold_callback = function()
                    Browser.showSeriesActionMenu(plugin, series, {
                        offline_only = offline_only,
                        on_changed = function() rebuild() end,
                    })
                end,
            }
        end
        if #entries == 0 then
            entries[1] = { text = offline_only and _("No downloaded manga yet.") or _("No series found.") }
        end
        return entries
    end

    local function showViewActions()
        local dlg
        local rows = {}

        if not offline_only and plugin.client then
            if select_mode then
                local sel_n = selectedCount()
                rows[#rows + 1] = {{
                    text = T(_("⬇ Download Selected Series — All (%1)"), sel_n),
                    callback = function()
                        UIManager:close(dlg)
                        local chosen = selectedSeries()
                        select_mode = false
                        selected_ids = {}
                        rebuild()
                        triggerMultiSeriesBatchDownload(plugin, chosen, "all", _("All"), rebuild)
                    end,
                }}
                rows[#rows + 1] = {{
                    text = T(_("⬇ Download Selected Series — Unread (%1)"), sel_n),
                    callback = function()
                        UIManager:close(dlg)
                        local chosen = selectedSeries()
                        select_mode = false
                        selected_ids = {}
                        rebuild()
                        triggerMultiSeriesBatchDownload(plugin, chosen, "unread", _("Unread"), rebuild)
                    end,
                }}
                rows[#rows + 1] = {{
                    text = _("Select All Visible Series"),
                    callback = function()
                        UIManager:close(dlg)
                        for __, s in ipairs(series_list) do selected_ids[s.id] = true end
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
                rows[#rows + 1] = {{
                    text = _("☑ Select Series (Multi-Series Batch Download)"),
                    callback = function()
                        UIManager:close(dlg)
                        select_mode = true
                        selected_ids = {}
                        rebuild()
                    end,
                }}
                rows[#rows + 1] = {{
                    text = T(_("⬇ Download All Unread Here (%1 series)"), #series_list),
                    callback = function()
                        UIManager:close(dlg)
                        triggerMultiSeriesBatchDownload(plugin, series_list, "unread", title, rebuild)
                    end,
                }}
            end
        end

        rows[#rows + 1] = {{
            text = plugin.settings:get("view_mode", "grid") == "grid"
                and _("Switch to List View") or _("Switch to Grid (3x3) View"),
            callback = function()
                UIManager:close(dlg)
                local next_v = plugin.settings:get("view_mode", "grid") == "grid" and "list" or "grid"
                plugin.settings:set("view_mode", next_v)
                plugin.settings:save()
                if menu then UIManager:close(menu) end
                Browser.showSeriesView(plugin, {
                    title = title,
                    series = series_list,
                    offline_only = offline_only,
                    fetch_fn = fetch_fn,
                })
            end,
        }}

        local q_stats = plugin.queue:getStats()
        rows[#rows + 1] = {{
            text = T(_("Download Queue (%1 active)"), q_stats.active),
            callback = function()
                UIManager:close(dlg)
                plugin:showQueueDialog()
            end,
        }}

        if fetch_fn then
            rows[#rows + 1] = {{
                text = _("↻ Refresh"),
                callback = function()
                    UIManager:close(dlg)
                    plugin:runOnline(function()
                        Trapper:wrap(function()
                            Trapper:info(T(_("Refreshing %1…"), title))
                            local res, err = fetch_fn()
                            Trapper:clear()
                            if not res then
                                UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                                return
                            end
                            series_list = res.items or res
                            plugin.cache:recordSeriesList(series_list)
                            plugin.cache:flush()
                            prefetchCovers(plugin, "series", series_list, 9)
                            rebuild()
                        end)
                    end)
                end,
            }}
        end

        rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}
        dlg = ButtonDialog:new{ title = title, buttons = rows }
        UIManager:show(dlg)
    end

    rebuild = function()
        if not menu then return end
        menu.select_mode = select_mode
        menu.selected_ids = selected_ids
        menu:switchItemTable(buildTitle(), buildEntries(), 1)
    end

    local function createAndShow()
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
            on_page_changed = makeCoverPageHandler(plugin, offline_only),
            select_mode = select_mode,
            selected_ids = selected_ids,
            title_bar_left_icon = "appbar.menu",
            onLeftButtonTap = showViewActions,
        }
        UIManager:show(menu)
    end

    if #series_list == 0 and fetch_fn then
        if not plugin.client then
            UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
            return
        end
        plugin:runOnline(function()
            Trapper:wrap(function()
                Trapper:info(T(_("Loading %1…"), title))
                local res, err = fetch_fn()
                Trapper:clear()
                if not res then
                    UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                    return
                end
                series_list = res.items or res
                plugin.cache:recordSeriesList(series_list)
                plugin.cache:flush()
                prefetchCovers(plugin, "series", series_list, 9)
                createAndShow()
            end)
        end)
    else
        createAndShow()
    end
end

-- Show Downloaded / Offline Library (instantaneous even with Wi-Fi OFF!)
function Browser.showOfflineLibrary(plugin)
    local downloaded_series = plugin.cache:getDownloadedSeries()
    Browser.showSeriesView(plugin, {
        title = _("Downloaded / Offline Library"),
        series = downloaded_series,
        offline_only = true,
    })
end

-- Show Subscribed Series (works offline from cache, or refreshable online!)
function Browser.showSubscribedSeries(plugin)
    local subscribed = plugin.cache:getSubscribedSeries()
    local is_online = NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline()
    Browser.showSeriesView(plugin, {
        title = _("★ Subscribed Series"),
        series = subscribed,
        offline_only = not (is_online and plugin.client ~= nil),
    })
end

-- Show Libraries (with long-press -> Download All Unread / Entire Library!)
local function showLibraries(plugin)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
        return
    end
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(_("Loading libraries…"))
            local libs, err = plugin.client:getLibraries()
            Trapper:clear()
            if not libs then
                UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                return
            end
            plugin.cache:recordLibraries(libs)
            plugin.cache:flush()

            local items = {}
            for __, lib in ipairs(libs) do
                items[#items + 1] = {
                    text = lib.name,
                    library = lib,
                }
            end
            if #items == 0 then
                items[1] = { text = _("No libraries found.") }
            end

            local lib_menu = Menu:new{
                title = _("Komga Libraries (hold to batch download)"),
                item_table = items,
                is_borderless = true,
                is_popout = false,
                width = Device.screen:getWidth(),
                height = Device.screen:getHeight(),
                onMenuSelect = function(_self, item)
                    if item and item.library then
                        local lib = item.library
                        Browser.showSeriesView(plugin, {
                            title = lib.name,
                            fetch_fn = function()
                                return plugin.client:getAllSeries({ library_id = lib.id })
                            end,
                        })
                    end
                end,
                onMenuHold = function(_self, item)
                    if not (item and item.library) then return end
                    local lib = item.library
                    local dlg
                    local function dlLib(mode, label)
                        UIManager:close(dlg)
                        plugin:runOnline(function()
                            Trapper:wrap(function()
                                Trapper:info(T(_("Loading series in %1…"), lib.name))
                                local page, lerr = plugin.client:getAllSeries({ library_id = lib.id })
                                Trapper:clear()
                                if not page then
                                    UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(lerr)), timeout = 3 })
                                    return
                                end
                                triggerMultiSeriesBatchDownload(plugin, page.items, mode, label)
                            end)
                        end)
                    end
                    dlg = ButtonDialog:new{
                        title = lib.name,
                        buttons = {
                            {{ text = _("⬇ Download All Unread in Library"), callback = function() dlLib("unread", lib.name .. " Unread") end }},
                            {{ text = _("⬇ Download Entire Library (All)"), callback = function() dlLib("all", lib.name .. " All") end }},
                            {{ text = _("Browse Series"), callback = function()
                                UIManager:close(dlg)
                                Browser.showSeriesView(plugin, {
                                    title = lib.name,
                                    fetch_fn = function() return plugin.client:getAllSeries({ library_id = lib.id }) end,
                                })
                            end }},
                            {{ text = _("Close"), callback = function() UIManager:close(dlg) end }},
                        },
                    }
                    UIManager:show(dlg)
                end,
            }
            UIManager:show(lib_menu)
        end)
    end)
end

-- Show Collections (with long-press -> Download Entire Collection All / Unread!)
local function showCollections(plugin)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
        return
    end
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(_("Loading collections…"))
            local page, err = plugin.client:getCollections()
            Trapper:clear()
            if not page then
                UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                return
            end
            prefetchCovers(plugin, "collection", page.items, 9)

            local entries = {}
            for __, col in ipairs(page.items) do
                entries[#entries + 1] = {
                    text = col.name,
                    subtitle = T(_("%1 series"), col.seriesCount or 0),
                    cover_type = "collection",
                    cover_id = col.id,
                    last_modified = col.lastModified or "",
                    collection = col,
                    callback = function()
                        Browser.showSeriesView(plugin, {
                            title = col.name,
                            fetch_fn = function() return plugin.client:getSeriesForCollection(col.id) end,
                        })
                    end,
                    hold_callback = function()
                        local dlg
                        local function dlCollection(mode, label)
                            UIManager:close(dlg)
                            plugin:runOnline(function()
                                Trapper:wrap(function()
                                    Trapper:info(T(_("Loading collection %1…"), col.name))
                                    local s_page, cerr = plugin.client:getSeriesForCollection(col.id)
                                    Trapper:clear()
                                    if not s_page then
                                        UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(cerr)), timeout = 3 })
                                        return
                                    end
                                    triggerMultiSeriesBatchDownload(plugin, s_page.items, mode, label)
                                end)
                            end)
                        end
                        dlg = ButtonDialog:new{
                            title = col.name,
                            buttons = {
                                {{ text = _("⬇ Download Entire Collection (All)"), callback = function() dlCollection("all", col.name) end }},
                                {{ text = _("⬇ Download Collection Unread"), callback = function() dlCollection("unread", col.name .. " Unread") end }},
                                {{ text = _("Open Collection"), callback = function()
                                    UIManager:close(dlg)
                                    Browser.showSeriesView(plugin, {
                                        title = col.name,
                                        fetch_fn = function() return plugin.client:getSeriesForCollection(col.id) end,
                                    })
                                end }},
                                {{ text = _("Close"), callback = function() UIManager:close(dlg) end }},
                            },
                        }
                        UIManager:show(dlg)
                    end,
                }
            end
            if #entries == 0 then
                entries[1] = { text = _("No collections found.") }
            end

            local use_grid = plugin.settings:get("view_mode", "grid") == "grid"
            local MenuClass = use_grid and KomgaGridMenu or KomgaListMenu
            UIManager:show(MenuClass:new{
                title = _("Collections (hold to download all)"),
                item_table = entries,
                is_borderless = true,
                is_popout = false,
                width = Device.screen:getWidth(),
                height = Device.screen:getHeight(),
                columns = plugin.settings:get("grid_columns", 3),
                grid_rows = plugin.settings:get("grid_rows", 3),
                list_rows = plugin.settings:get("list_rows", 6),
                cover_cache = plugin.cover_cache,
                on_page_changed = makeCoverPageHandler(plugin, false),
            })
        end)
    end)
end

-- Show Komga Read Lists (Listas de lectura) with cover thumbnails, list-order browsing,
-- and long-press bulk download (All / Unread) via DownloadQueue:enqueueReadList!
local function showReadLists(plugin)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
        return
    end
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(_("Loading read lists…"))
            local page, err = plugin.client:getReadLists()
            Trapper:clear()
            if not page then
                UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                return
            end
            prefetchCovers(plugin, "readlist", page.items, 9)

            local entries = {}
            for __, rl in ipairs(page.items) do
                local readlist = rl
                local function openReadListBooks()
                    plugin:runOnline(function()
                        Trapper:wrap(function()
                            Trapper:info(T(_("Loading read list %1…"), readlist.name))
                            local b_page, berr = plugin.client:getBooksForReadList(readlist.id)
                            Trapper:clear()
                            if not b_page then
                                UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(berr)), timeout = 3 })
                                return
                            end
                            plugin.cache:recordBooks(b_page.items, false)
                            plugin.cache:flush()
                            prefetchCovers(plugin, "book", b_page.items, 9)
                            ChapterPicker.show(plugin, {
                                title = readlist.name,
                                books = b_page.items,
                                preserve_order = true,
                            })
                        end)
                    end)
                end

                local function downloadReadList(mode)
                    local space_ok, _avail_mb, space_err = plugin.queue:checkStorageSpace()
                    if not space_ok then
                        UIManager:show(InfoMessage:new{
                            text = T(_("Download blocked by storage guardrail:\n%1"), tostring(space_err)),
                            timeout = 5,
                        })
                        return
                    end
                    plugin:runOnline(function()
                        Trapper:wrap(function()
                            Trapper:info(T(_("Loading read list %1…"), readlist.name))
                            local res, rerr = plugin.queue:enqueueReadList(readlist, mode)
                            Trapper:clear()
                            if not res then
                                UIManager:show(InfoMessage:new{
                                    text = T(_("Failed to enqueue read list: %1"), tostring(rerr)),
                                    timeout = 4,
                                })
                                return
                            end
                            if res.added == 0 then
                                UIManager:show(InfoMessage:new{
                                    text = T(_("Read List '%1': all %2 matching chapter(s) already downloaded or queued."),
                                        readlist.name, res.selected_books),
                                    timeout = 3,
                                })
                                return
                            end
                            UIManager:show(InfoMessage:new{
                                text = T(_("Queued %1 chapter(s) from Read List '%2' (%3 skipped). Starting download…"),
                                    res.added, readlist.name, res.skipped),
                                timeout = 2,
                            })
                            plugin:startQueueRunner(nil, { skip_space_check = true })
                        end)
                    end)
                end

                entries[#entries + 1] = {
                    text = readlist.name,
                    subtitle = T(_("%1 books"), readlist.booksCount or 0),
                    cover_type = "readlist",
                    cover_id = readlist.id,
                    last_modified = readlist.lastModified or "",
                    readlist = readlist,
                    callback = openReadListBooks,
                    hold_callback = function()
                        local dlg
                        dlg = ButtonDialog:new{
                            title = readlist.name,
                            buttons = {
                                {{ text = _("⬇ Download Entire Read List (All)"), callback = function() UIManager:close(dlg); downloadReadList("all") end }},
                                {{ text = _("⬇ Download Read List Unread"), callback = function() UIManager:close(dlg); downloadReadList("unread") end }},
                                {{ text = _("Open Read List"), callback = function() UIManager:close(dlg); openReadListBooks() end }},
                                {{ text = _("Close"), callback = function() UIManager:close(dlg) end }},
                            },
                        }
                        UIManager:show(dlg)
                    end,
                }
            end
            if #entries == 0 then
                entries[1] = { text = _("No read lists found.") }
            end

            local use_grid = plugin.settings:get("view_mode", "grid") == "grid"
            local MenuClass = use_grid and KomgaGridMenu or KomgaListMenu
            UIManager:show(MenuClass:new{
                title = _("Read Lists (hold to download all)"),
                item_table = entries,
                is_borderless = true,
                is_popout = false,
                width = Device.screen:getWidth(),
                height = Device.screen:getHeight(),
                columns = plugin.settings:get("grid_columns", 3),
                grid_rows = plugin.settings:get("grid_rows", 3),
                list_rows = plugin.settings:get("list_rows", 6),
                cover_cache = plugin.cover_cache,
                on_page_changed = makeCoverPageHandler(plugin, false),
            })
        end)
    end)
end

-- Show a mixed-series books list (Keep Reading, On Deck, One-Shots, Latest Chapters)
local function showBooksFeed(plugin, title, fetch_fn)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
        return
    end
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(T(_("Loading %1…"), title))
            local page, err = fetch_fn()
            Trapper:clear()
            if not page then
                UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                return
            end
            plugin.cache:recordBooks(page.items, false)
            plugin.cache:flush()
            prefetchCovers(plugin, "book", page.items, 9)
            ChapterPicker.show(plugin, {
                title = title,
                books = page.items,
            })
        end)
    end)
end

-- Global Search across Series (with full long-press & Multi-Series Batch Mode!)
local function showGlobalSearch(plugin)
    if not plugin.client then
        UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
        return
    end
    local dlg
    dlg = InputDialog:new{
        title = _("Search Komga Series"),
        input = "",
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local q = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    UIManager:close(dlg)
                    if q == "" then return end
                    Browser.showSeriesView(plugin, {
                        title = T(_("Search: %1"), q),
                        fetch_fn = function() return plugin.client:searchSeries(q) end,
                    })
                end,
            },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- Main Hub Screen (opens instantaneously online OR offline!)
function Browser.showHub(plugin)
    local dl_series_count = #plugin.cache:getDownloadedSeries()
    local sub_ids = plugin.cache:getSubscribedSeriesIds()
    local sub_count = #sub_ids
    local q_stats = plugin.queue:getStats()
    local dirty_count = plugin.cache:dirtyProgressCount()
    local is_cfg = plugin.settings:isConfigured()
    local is_online = NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline() or false

    local items = {}

    -- 1. Smart Continue Reading Hero (works 100% offline AND online!)
    local continue_cand = plugin.reader_bridge:resolveContinueReading(is_online)
    local hero = continue_cand and ReaderBridge.formatContinueReadingHero(continue_cand) or nil
    if continue_cand and hero then
        items[#items + 1] = {
            text = "▶ " .. hero.title,
            mandatory = hero.badge,
            callback = function()
                if continue_cand.local_path then
                    plugin:openBookFile(continue_cand.local_path)
                elseif plugin.client and continue_cand.book then
                    local series_books = continue_cand.book.seriesId
                        and plugin.cache:getBooksInSeries(continue_cand.book.seriesId)
                        or { continue_cand.book }
                    local summary, err = plugin.queue:enqueueBooks({ continue_cand.book }, series_books)
                    if not summary then
                        UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                        return
                    end
                    plugin:startQueueRunner(nil, { open_book_id = continue_cand.book.id })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Chapter is not downloaded and device is offline."),
                        timeout = 3,
                    })
                end
            end,
            hold_callback = function()
                if continue_cand.series then
                    ChapterPicker.show(plugin, {
                        series = continue_cand.series,
                        offline_only = not (is_online and plugin.client ~= nil),
                    })
                end
            end,
        }
    end

    -- 2. 1-Tap Sync Subscriptions right at the top of Komga Home Hub!
    items[#items + 1] = {
        text = "★ " .. _("Sync Subscriptions (Download New Chapters)"),
        mandatory = sub_count > 0 and T(_("%1 series"), sub_count) or _("None yet"),
        callback = function()
            plugin:syncSubscriptions()
        end,
        hold_callback = function()
            Browser.showSubscribedSeries(plugin)
        end,
    }

    if sub_count > 0 then
        items[#items + 1] = {
            text = "★ " .. _("Subscribed Series"),
            mandatory = T(_("%1 series"), sub_count),
            callback = function() Browser.showSubscribedSeries(plugin) end,
        }
    end

    local core_items = {
        {
            text = "📚 " .. _("Downloaded / Offline Library"),
            mandatory = T(_("%1 series"), dl_series_count),
            callback = function() Browser.showOfflineLibrary(plugin) end,
        },
        {
            text = "📖 " .. _("Keep Reading"),
            callback = function()
                showBooksFeed(plugin, _("Keep Reading"), function() return plugin.client:getBooksInProgress() end)
            end,
        },
        {
            text = "▶ " .. _("On Deck"),
            callback = function()
                showBooksFeed(plugin, _("On Deck"), function() return plugin.client:getOnDeck() end)
            end,
        },
        {
            text = "🗂 " .. _("Libraries"),
            callback = function() showLibraries(plugin) end,
        },
        {
            text = "🌐 " .. _("All Series"),
            callback = function()
                Browser.showSeriesView(plugin, {
                    title = _("All Series"),
                    fetch_fn = function() return plugin.client:getAllSeries() end,
                })
            end,
        },
        {
            text = "⭐ " .. _("Collections"),
            callback = function() showCollections(plugin) end,
        },
        {
            text = "📑 " .. _("Read Lists"),
            callback = function() showReadLists(plugin) end,
        },
        {
            text = "⚡ " .. _("One-Shots"),
            callback = function()
                showBooksFeed(plugin, _("One-Shots"), function() return plugin.client:getOneShots() end)
            end,
        },
        {
            text = "🆕 " .. _("Recently Added Series"),
            callback = function()
                Browser.showSeriesView(plugin, {
                    title = _("Recently Added Series"),
                    fetch_fn = function() return plugin.client:getNewSeries(0, 100) end,
                })
            end,
        },
        {
            text = "🕒 " .. _("Recently Added Chapters"),
            callback = function()
                showBooksFeed(plugin, _("Recently Added Chapters"), function() return plugin.client:getLatestBooks(0, 100) end)
            end,
        },
        {
            text = "🔍 " .. _("Global Search"),
            callback = function() showGlobalSearch(plugin) end,
        },
        {
            text = "⬇ " .. _("Download Queue"),
            mandatory = q_stats.active > 0 and T(_("%1 active"), q_stats.active) or _("Idle"),
            callback = function() plugin:showQueueDialog() end,
        },
    }

    for __, it in ipairs(core_items) do
        items[#items + 1] = it
    end

    if dirty_count > 0 then
        items[#items + 1] = {
            text = "🔄 " .. _("Sync Offline Progress Now"),
            mandatory = T(_("%1 pending"), dirty_count),
            callback = function()
                plugin:runOnline(function()
                    local res = plugin.sync_engine:flushDirtyQueue()
                    UIManager:show(InfoMessage:new{
                        text = T(_("Synced %1 chapter(s), %2 remaining."), res.flushed, res.remaining),
                        timeout = 3,
                    })
                end)
            end,
        }
    end

    if not is_cfg then
        items[#items + 1] = {
            text = "⚙ " .. _("Configure Komga Server (Setup Required)"),
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = _("Open Main Menu → Search/Tools → Komga Manga → Server & Security to set your Server URL and API Key."),
                    timeout = 4,
                })
            end,
        }
    end

    local active_profile = plugin.settings:getActiveProfileName()
    local hub_title = active_profile ~= ""
        and T(_("Komga Manga Hub (%1)"), active_profile)
        or _("Komga Manga Hub")

    local hub = Menu:new{
        title = hub_title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        onMenuSelect = function(_self, item)
            if item and item.callback then
                item.callback()
            end
        end,
        onMenuHold = function(_self, item)
            if item and item.hold_callback then
                item.hold_callback()
            end
        end,
    }
    UIManager:show(hub)
    return hub
end

return Browser
