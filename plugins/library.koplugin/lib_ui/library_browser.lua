-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Main Browser
-- Filter tabs, search button in the title bar, sorting, grid/list, book opening and series view.

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputDialog = require("ui/widget/inputdialog")
local LineWidget = require("ui/widget/linewidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Components = require("lib_ui/components")
local L10n = require("lib_common/l10n")
local LibraryGridMenu = require("lib_ui/grid_menu")
local SeriesView = require("lib_ui/series_view")
local SettingsMenu = require("lib_ui/settings_menu")

local _ = L10n.t
local T = L10n.template
local Screen = Device.screen

local LibraryBrowser = {}

-- Always in sight, at the top
local FILTER_TABS = {
    { id = "all",       label_key = "All" },
    { id = "books",     label_key = "Books" },
    { id = "manga",     label_key = "Manga" },
    { id = "reading",   label_key = "Reading" },
}

-- Seldom used: offered in the menu, and shown as a filter that can be removed while they are active
local MENU_FILTERS = {
    { id = "unread",    label_key = "Unread" },
    { id = "completed", label_key = "Completed" },
}

local SORT_OPTIONS = {
    { id = "recent",   label_key = "Recent" },
    { id = "title",    label_key = "Title" },
    { id = "progress", label_key = "Progress" },
    { id = "added",    label_key = "Added" },
}

-- The open browser: { plugin, menu, tab, search, count, scan_text }
local current

local function sortLabel(sort_id)
    for __, opt in ipairs(SORT_OPTIONS) do
        if opt.id == sort_id then return _(opt.label_key) end
    end
    return _("Recent")
end

local function queryCards(view, tab, search)
    local s = view.plugin.settings
    return view.plugin.index:queryCards({
        tab = tab,
        sort_by = s:get("default_sort", "recent"),
        search = search,
        fuzzy_grouping = s:get("fuzzy_grouping", true),
    })
end

local function subtitle(view)
    if view.scan_text then return view.scan_text end
    local count = view.count == 1 and _("1 item") or T("%1 items", view.count)
    return count .. Components.SEPARATOR .. _("Sort by") .. ": "
        .. sortLabel(view.plugin.settings:get("default_sort", "recent"))
end

local function setTab(view, tab)
    view.tab = tab
    view.plugin.settings:set("default_tab", tab)
    view.plugin.settings:save()
end

--------------------------------------------------------------------------------
-- Entries
--------------------------------------------------------------------------------
local function openCard(view, card)
    if card.type == "series" then
        SeriesView.show(view.plugin, card)
    else
        view.plugin:openBookFile(card.path)
    end
end

local function showCardDetails(card)
    local lines = {}
    if card.author and card.author ~= "" then lines[#lines + 1] = T("Author: %1", card.author) end
    if card.type == "series" then
        lines[#lines + 1] = T("Status: %1", Components.seriesSummary(card))
        lines[#lines + 1] = T("Folder: %1", card.primary_dir)
    else
        lines[#lines + 1] = T("Status: %1", card.status == "reading"
            and T("%1% read", Components.percent(card.progress_ratio)) or Components.statusText(card.status))
        lines[#lines + 1] = T("Format: %1", card.format_badge)
        lines[#lines + 1] = T("File: %1", card.path)
    end
    UIManager:show(TextViewer:new{
        title = card.title,
        text = table.concat(lines, "\n"),
    })
end

local function showCardActions(view, card)
    local dlg
    local function action(text, fn)
        return {{
            text = text,
            callback = function()
                UIManager:close(dlg)
                if fn then fn() end
            end,
        }}
    end
    dlg = ButtonDialog:new{
        title = card.title,
        title_align = "center",
        buttons = {
            action(_("Open"), function() openCard(view, card) end),
            action(_("Details"), function() showCardDetails(card) end),
            action(_("Refresh cover"), function()
                view.plugin.cover_cache:resolveCover(card, { force = true })
                LibraryBrowser.refresh()
            end),
            action(_("Show in file manager"), function()
                view.plugin:openInFileManager(card.representative_path)
            end),
            action(_("Cancel")),
        },
    }
    UIManager:show(dlg)
end

local function countBadge(card)
    if card.status == "reading" and (card.completed_count or 0) > 0 then
        return string.format("%d/%d", card.completed_count, card.total_count)
    end
    return tostring(card.total_count)
end

local function buildEntries(view)
    local cards = queryCards(view, view.tab, view.search)
    view.count = #cards
    local cache = view.plugin.cover_cache
    local auto_covers = view.plugin.settings:get("auto_extract_covers", true)
    local entries = {}
    for i = 1, #cards do
        local card = cards[i]
        local is_series = card.type == "series"
        entries[i] = {
            text = card.title,
            title = card.title,
            subtitle = is_series and Components.seriesSummary(card) or Components.bookSummary(card),
            placeholder = is_series and (card.items[1].ext or ""):upper() or card.format_badge,
            -- A cover only gets what cannot be guessed: the format of a book, the size of a series
            format_badge = not is_series and card.format_badge or nil,
            count_badge = is_series and countBadge(card) or nil,
            status_badge = card.status == "complete" and _("Finished") or nil,
            progress_ratio = card.progress_ratio or 0,
            peek_cover = function()
                local path, pending = cache:resolveCover(card, { cache_only = true })
                return path, pending and auto_covers
            end,
            resolve_cover = function() return cache:resolveCover(card) end,
            callback = function() openCard(view, card) end,
            hold_callback = function() showCardActions(view, card) end,
        }
    end
    return entries
end

--------------------------------------------------------------------------------
-- Search, options and empty pages
--------------------------------------------------------------------------------
local function setSearch(view, text)
    view.search = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    -- Found only outside the current tab: show it anyway instead of an empty page
    if view.search ~= "" and view.tab ~= "all"
        and #queryCards(view, view.tab, view.search) == 0 and #queryCards(view, "all", view.search) > 0 then
        setTab(view, "all")
    end
    LibraryBrowser.refresh(1)
end

local function openSearchDialog(view)
    local dlg
    dlg = InputDialog:new{
        title = _("Search library"),
        input = view.search,
        input_hint = _("Title, series, author or folder"),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dlg) end,
            },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local text = dlg:getInputText()
                    UIManager:close(dlg)
                    setSearch(view, text)
                end,
            },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

local function openOptionsDialog(view)
    local s = view.plugin.settings
    local dlg
    local function button(text, fn, checked_func)
        return {
            text = text,
            checked_func = checked_func,
            callback = function()
                UIManager:close(dlg)
                if fn then fn() end
            end,
        }
    end
    local sort = {}
    for i, opt in ipairs(SORT_OPTIONS) do
        sort[i] = button(_(opt.label_key), function()
            s:set("default_sort", opt.id)
            s:save()
            LibraryBrowser.refresh(1)
        end, function() return s:get("default_sort", "recent") == opt.id end)
    end
    local filters = {}
    for i, filter in ipairs(MENU_FILTERS) do
        filters[i] = button(_(filter.label_key), function()
            setTab(view, view.tab == filter.id and "all" or filter.id)
            LibraryBrowser.refresh(1)
        end, function() return view.tab == filter.id end)
    end
    dlg = ButtonDialog:new{
        title = _("Library options"),
        title_align = "center",
        buttons = {
            { { text = _("Sort by"), enabled = false } },
            { sort[1], sort[2] },
            { sort[3], sort[4] },
            {},
            filters,
            {},
            { button(T("View mode: %1", s:get("view_mode") == "grid" and _("Grid") or _("List")), function()
                s:set("view_mode", s:get("view_mode") == "grid" and "list" or "grid")
                s:save()
                LibraryBrowser.refresh(1)
            end) },
            { button(_("Rescan now"), function()
                view.plugin:scanLibraryAsync(function() LibraryBrowser.refresh() end)
            end) },
            { button(_("Library settings"), function()
                SettingsMenu.showSettingsDialog(view.plugin, function() LibraryBrowser.refresh(1) end)
            end) },
            { button(_("Close")) },
        },
    }
    UIManager:show(dlg)
end

-- What to show, and above all what to do next, when there is nothing to list.
local function emptyState(view)
    local plugin = view.plugin
    local show_all = { text = _("Show all"), callback = function()
        view.search = ""
        setTab(view, "all")
        LibraryBrowser.refresh(1)
    end }
    if view.search ~= "" then
        return {
            text = _("Nothing matches your search."),
            buttons = {
                { text = _("Clear search"), callback = function() setSearch(view, "") end },
                view.tab ~= "all" and show_all or nil,
            },
        }
    elseif plugin.index:getFileCount() > 0 then
        return { text = _("There is nothing in this section yet."), buttons = { show_all } }
    elseif view.scan_text then
        return { text = view.scan_text }
    end
    local add_folder = { text = _("Add folder…"), callback = function()
        SettingsMenu.promptAddFolder(plugin, function() LibraryBrowser.refresh(1) end)
    end }
    if #plugin.settings:getEffectiveFolders() == 0 then
        return {
            text = _("No library folders configured.") .. "\n\n"
                .. _("Add a folder with your books or manga to get started."),
            buttons = { add_folder },
        }
    end
    return {
        text = _("No books or manga were found in your folders."),
        buttons = {
            add_folder,
            { text = _("Rescan now"), callback = function()
                plugin:scanLibraryAsync(function() LibraryBrowser.refresh(1) end)
            end },
        },
    }
end

-- The Komga plugin is only registered in the file manager or reader while it is enabled.
local function hasKomga(view)
    local ui = view.plugin.ui
    return ui ~= nil and ui.komga ~= nil
end

-- The library stays open right below, so that closing Komga comes back to it.
local function openKomga()
    UIManager:broadcastEvent(Event:new("KomgaBrowse"))
end

-- Filter tabs and the way to Komga, plus the active filters with their number of results.
local function buildBanner(view, avail_w)
    local pad = Screen:scaleBySize(7)
    local width = avail_w - 2 * pad
    local tabs = {}
    for i, tab in ipairs(FILTER_TABS) do
        tabs[i] = { id = tab.id, text = _(tab.label_key) }
    end
    local function onSelect(id)
        setTab(view, id)
        LibraryBrowser.refresh(1)
    end
    local strip
    if hasKomga(view) then
        -- Set apart from the tabs: it leads to another screen
        local gap = Screen:scaleBySize(16)
        local komga_w = math.floor((width - gap) / (#tabs + 1))
        strip = HorizontalGroup:new{
            align = "center",
            Components.tabStrip(tabs, view.tab, width - gap - komga_w, onSelect),
            HorizontalSpan:new{ width = gap },
            Components.tabStrip({ { id = "komga", text = _("Komga") } }, nil, komga_w, openKomga),
        }
    else
        strip = Components.tabStrip(tabs, view.tab, width, onSelect)
    end
    local group = VerticalGroup:new{ align = "center", strip }
    local function addChip(label, on_clear)
        local text = view.count == 1 and T("Filter: «%1» · 1 result", label)
            or T("Filter: «%1» · %2 results", label, view.count)
        table.insert(group, VerticalSpan:new{ width = pad })
        table.insert(group, Components.filterChip(text, width, on_clear))
    end
    for __, filter in ipairs(MENU_FILTERS) do
        if view.tab == filter.id then addChip(_(filter.label_key), function() onSelect("all") end) end
    end
    if view.search ~= "" then
        addChip(view.search, function() setSearch(view, "") end)
    end
    return VerticalGroup:new{
        align = "left",
        CenterContainer:new{
            dimen = Geom:new{ w = avail_w, h = group:getSize().h + 2 * pad },
            group,
        },
        LineWidget:new{
            dimen = Geom:new{ w = avail_w, h = Screen:scaleBySize(1) },
            background = Blitbuffer.COLOR_GRAY,
        },
    }
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------
function LibraryBrowser.isShown()
    return current ~= nil
end

-- Rebuild the open browser. page: 1 to go back to the first page, nil to stay on the current one.
function LibraryBrowser.refresh(page)
    local view = current
    if not view then return end
    local s, menu = view.plugin.settings, view.menu
    menu.view_mode = s:get("view_mode", "grid")
    menu.columns = s:get("grid_columns", 3)
    menu.grid_rows = s:get("grid_rows", 2)
    menu.list_rows = s:get("list_rows", 7)
    local entries = buildEntries(view)
    menu:switchItemTable(_("Visual Library"), entries, page or -1, nil, subtitle(view))
    SeriesView.refresh()
end

-- State to reopen the library exactly as it is now, or nil when it is closed.
function LibraryBrowser.captureState()
    if not current then return nil end
    return {
        tab = current.tab,
        page = current.menu.page,
        search = current.search,
        series = SeriesView.captureState(),
    }
end

-- Close the series view and the browser. Nothing of the library is left on the window stack.
-- owner: only when it was opened by this plugin instance (optional)
function LibraryBrowser.closeAll(owner)
    if owner and not (current and current.plugin == owner) then return end
    SeriesView.close()
    if current then UIManager:close(current.menu) end
end

local function startScan(view)
    -- Every slice of a first scan would otherwise look like an empty library
    local empty = view.plugin.index:getFileCount() == 0
    if empty then
        view.scan_text = _("Scanning library…")
        LibraryBrowser.refresh()
    end
    local shown_at = 0
    local started = view.plugin:startBackgroundScan{
        on_progress = function(total)
            if current ~= view or not empty or os.time() - shown_at < 2 then return end
            shown_at = os.time()
            view.scan_text = T("Scanning library… (%1 files)", total)
            LibraryBrowser.refresh()
        end,
        on_done = function(stats)
            if current ~= view then return end
            view.scan_text = nil
            if empty or stats.changed then LibraryBrowser.refresh() end
        end,
    }
    if not started and view.scan_text then
        view.scan_text = nil
        LibraryBrowser.refresh()
    end
end

-- restore: state from captureState(), when coming back from a book
function LibraryBrowser.show(plugin, restore)
    if current then return end
    local s = plugin.settings
    local view = {
        plugin = plugin,
        tab = restore and restore.tab or s:get("default_tab", "all"),
        search = restore and restore.search or "",
        count = 0,
    }
    local entries = buildEntries(view)
    if #entries == 0 and view.tab ~= "all" and view.search == "" then
        -- The last tab used has been emptied since: do not open on a blank page
        view.tab = "all"
        entries = buildEntries(view)
    end
    current = view

    view.menu = LibraryGridMenu:new{
        name = "preader_library_browser",
        title = _("Visual Library"),
        subtitle = subtitle(view),
        item_table = entries,
        view_mode = s:get("view_mode", "grid"),
        columns = s:get("grid_columns", 3),
        grid_rows = s:get("grid_rows", 2),
        list_rows = s:get("list_rows", 7),
        start_page = restore and restore.page,
        top_banner_builder = function(avail_w) return buildBanner(view, avail_w) end,
        empty_state = function() return emptyState(view) end,
        title_bar_left_icon = "appbar.menu",
        onLeftButtonTap = function() openOptionsDialog(view) end,
        on_search = function() openSearchDialog(view) end,
        search_callback = function(text) setSearch(view, text) end,
        on_covers_done = function() plugin.cover_cache:flushIndex() end,
        on_closed = function()
            if current ~= view then return end
            current = nil
            plugin:cancelBackgroundScan()
            plugin.cover_cache:flushIndex()
        end,
    }
    UIManager:show(view.menu)

    if restore and restore.series then
        local card = plugin.index:findSeriesCard(restore.series.path)
        if card then SeriesView.show(plugin, card, restore.series) end
    end
    if not restore or plugin:isScanDue() then startScan(view) end
end

return LibraryBrowser
