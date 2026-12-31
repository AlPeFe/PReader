-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Main Browser ("Biblioteca Visual")
-- Top filter tabs: Todo | Libros | Manga | Leyendo | No leídos | Terminados
-- Instant search, Sort (Reciente / Título / Progreso / Añadido), Grid 3x3 / List toggle,
-- Folder manager shortcut, Book direct-open, Manga Series -> SeriesView.

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputDialog = require("ui/widget/inputdialog")
local LineWidget = require("ui/widget/linewidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")

local L10n = require("lib_common/l10n")
local LibraryGridMenu = require("lib_ui/grid_menu")
local SeriesView = require("lib_ui/series_view")
local SettingsMenu = require("lib_ui/settings_menu")

local _ = L10n.t
local T = L10n.template
local Screen = Device.screen

local LibraryBrowser = {}

local FILTER_TABS = {
    { id = "all",       label_key = "All" },
    { id = "books",     label_key = "Books" },
    { id = "manga",     label_key = "Manga" },
    { id = "reading",   label_key = "Reading" },
    { id = "unread",    label_key = "Unread" },
    { id = "completed", label_key = "Completed" },
}

local SORT_OPTIONS = {
    { id = "recent",   label_key = "Recent" },
    { id = "title",    label_key = "Title" },
    { id = "progress", label_key = "Progress" },
    { id = "added",    label_key = "Added" },
}

local function sortLabel(sort_id)
    for __, opt in ipairs(SORT_OPTIONS) do
        if opt.id == sort_id then return _(opt.label_key) end
    end
    return _("Recent")
end

local function cardStatusText(card)
    if card.status == "complete" then return _("Finished")
    elseif card.status == "reading" then return _("In progress")
    end
    return _("New")
end

local function buildCardSubtitle(card)
    local parts = {}
    if card.type == "series" then
        parts[#parts + 1] = T("%1/%2 read", card.completed_count or 0, card.total_count or 0)
        parts[#parts + 1] = cardStatusText(card)
        if (card.unread_count or 0) > 0 then
            parts[#parts + 1] = (card.unread_count == 1) and _("1 new") or T("%1 new", card.unread_count)
        end
    else
        parts[#parts + 1] = card.format_badge or "BOOK"
        if card.status == "complete" then
            parts[#parts + 1] = _("Finished")
        elseif (card.progress_ratio or 0) > 0 then
            parts[#parts + 1] = T("%1% read", math.floor((card.progress_ratio or 0) * 100 + 0.5))
        else
            parts[#parts + 1] = _("New")
        end
    end
    return table.concat(parts, "  •  ")
end

local function showCardDetails(card)
    local lines = {
        card.title or "",
        "",
        T("Format: %1", card.format_badge or ""),
        T("Status: %1", cardStatusText(card)),
    }
    if card.type == "series" then
        lines[#lines + 1] = T("Chapters / Volumes: %1", card.total_count or 0)
        lines[#lines + 1] = T("%1/%2 read", card.completed_count or 0, card.total_count or 0)
    end
    if card.primary_dir and card.primary_dir ~= "" then
        lines[#lines + 1] = T("Folder: %1", card.primary_dir)
    end
    if card.path and card.path ~= "" then
        lines[#lines + 1] = T("File: %1", card.path)
    end
    UIManager:show(TextViewer:new{
        title = card.title or _("Details"),
        text = table.concat(lines, "\n"),
    })
end

function LibraryBrowser.show(plugin)
    local s = plugin.settings
    local active_tab = s:get("default_tab", "all")
    local active_sort = s:get("default_sort", "recent")
    local search_query = ""
    local view_mode = s:get("view_mode", "grid")
    local menu

    -- If index is empty on first launch, trigger an automatic initial scan!
    if plugin.index and plugin.index:getFileCount() == 0 then
        local folders = s:getEffectiveFolders()
        if #folders > 0 then
            plugin:scanLibrarySync()
        end
    end

    local function buildHeaderTitle()
        local base = _("Biblioteca Visual")
        if search_query ~= "" then
            return string.format("%s  [%s]", base, search_query)
        end
        return base
    end

    local function buildHeaderSubtitle(count)
        return string.format("%d  •  %s: %s", count, _("Sort by"), sortLabel(active_sort))
    end

    local function buildMenuEntries()
        local cards = plugin.index:queryCards({
            tab = active_tab,
            sort_by = active_sort,
            search = search_query,
            fuzzy_grouping = s:get("fuzzy_grouping", true),
        })

        local auto_covers = s:get("auto_extract_covers", true)
        local entries = {}

        for __, c in ipairs(cards) do
            local card = c
            local count_badge = nil
            local status_badge = nil
            local status_inverted = false

            if card.type == "series" then
                count_badge = string.format("%d/%d", card.completed_count or 0, card.total_count or 0)
                if card.status == "complete" then
                    status_badge = _("Finished")
                    status_inverted = true
                elseif (card.unread_count or 0) > 0 and card.status == "reading" then
                    status_badge = (card.unread_count == 1) and _("1 new") or T("%1 new", card.unread_count)
                elseif card.status == "new" then
                    status_badge = _("New")
                else
                    status_badge = _("In progress")
                end
            else
                if card.status == "complete" then
                    status_badge = _("Finished")
                    status_inverted = true
                elseif (card.progress_ratio or 0) > 0 then
                    status_badge = string.format("%d%%", math.floor(card.progress_ratio * 100 + 0.5))
                else
                    status_badge = _("New")
                end
            end

            entries[#entries + 1] = {
                text = card.title or "",
                title = card.title,
                subtitle = buildCardSubtitle(card),
                format_badge = card.format_badge,
                count_badge = count_badge,
                status_badge = status_badge,
                status_inverted = status_inverted,
                progress_ratio = card.progress_ratio or 0,
                resolve_cover = function()
                    if not plugin.cover_cache then return nil end
                    return plugin.cover_cache:resolveCover(card, {
                        cache_only = not auto_covers,
                    })
                end,
                callback = function()
                    if card.type == "series" then
                        SeriesView.show(plugin, card, function()
                            if menu then
                                local refreshed, count = buildMenuEntries()
                                menu:switchItemTable(buildHeaderTitle(), refreshed, -1, nil, buildHeaderSubtitle(count))
                            end
                        end)
                    elseif card.path then
                        if menu then UIManager:close(menu) end
                        plugin:openBookFile(card.path)
                    end
                end,
                hold_callback = function()
                    local dlg
                    local btns = {
                        {{
                            text = _("Open"),
                            callback = function()
                                UIManager:close(dlg)
                                if card.type == "series" then
                                    SeriesView.show(plugin, card)
                                elseif card.path then
                                    if menu then UIManager:close(menu) end
                                    plugin:openBookFile(card.path)
                                end
                            end,
                        }},
                        {{
                            text = _("Details"),
                            callback = function()
                                UIManager:close(dlg)
                                showCardDetails(card)
                            end,
                        }},
                        {{
                            text = _("Refresh cover"),
                            callback = function()
                                UIManager:close(dlg)
                                if plugin.cover_cache then
                                    plugin.cover_cache:resolveCover(card, { force = true })
                                end
                                if menu then
                                    local refreshed, count = buildMenuEntries()
                                    menu:switchItemTable(buildHeaderTitle(), refreshed, -1, nil, buildHeaderSubtitle(count))
                                end
                            end,
                        }},
                    }
                    if card.primary_dir and card.primary_dir ~= "" then
                        btns[#btns + 1] = {{
                            text = _("Show in file manager"),
                            callback = function()
                                UIManager:close(dlg)
                                if menu then UIManager:close(menu) end
                                plugin:openInFileManager(card.primary_dir)
                            end,
                        }}
                    end
                    btns[#btns + 1] = {{
                        text = _("Cancel"),
                        callback = function() UIManager:close(dlg) end,
                    }}
                    dlg = ButtonDialog:new{
                        title = card.title,
                        buttons = btns,
                    }
                    UIManager:show(dlg)
                end,
            }
        end

        return entries, #cards
    end

    local function refreshMenu(reset_page)
        if not menu then return end
        local entries, count = buildMenuEntries()
        menu.view_mode = view_mode
        menu:switchItemTable(buildHeaderTitle(), entries, reset_page and 1 or -1, nil, buildHeaderSubtitle(count))
    end

    local function openSearchDialog()
        local dlg
        dlg = InputDialog:new{
            title = _("Search library"),
            description = _("Search title, series, or folder…"),
            input = search_query,
            buttons = {{
                {
                    text = _("Clear search"),
                    callback = function()
                        UIManager:close(dlg)
                        search_query = ""
                        refreshMenu(true)
                    end,
                },
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        search_query = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dlg)
                        refreshMenu(true)
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function openOptionsDialog()
        local dlg
        local sort_buttons = {}
        for __, opt in ipairs(SORT_OPTIONS) do
            local o = opt
            local prefix = (active_sort == o.id) and "● " or "○ "
            sort_buttons[#sort_buttons + 1] = {
                text = prefix .. _(o.label_key),
                callback = function()
                    UIManager:close(dlg)
                    active_sort = o.id
                    s:set("default_sort", active_sort)
                    s:save()
                    refreshMenu(true)
                end,
            }
        end

        dlg = ButtonDialog:new{
            title = _("Biblioteca Visual") .. " — " .. _("Options"),
            buttons = {
                {{
                    text = "🔍 " .. _("Search library"),
                    callback = function()
                        UIManager:close(dlg)
                        openSearchDialog()
                    end,
                }},
                { sort_buttons[1], sort_buttons[2] },
                { sort_buttons[3], sort_buttons[4] },
                {{
                    text = (view_mode == "grid")
                        and (_("View mode") .. ": " .. _("List"))
                        or (_("View mode") .. ": " .. _("Grid")),
                    callback = function()
                        UIManager:close(dlg)
                        view_mode = (view_mode == "grid") and "list" or "grid"
                        s:set("view_mode", view_mode)
                        s:save()
                        refreshMenu(true)
                    end,
                }},
                {{
                    text = _("Library folders") .. " / " .. _("Add folder…"),
                    callback = function()
                        UIManager:close(dlg)
                        SettingsMenu.showFolderManagerDialog(plugin, function()
                            refreshMenu(true)
                        end)
                    end,
                }},
                {{
                    text = "↻ " .. _("Rescan now"),
                    callback = function()
                        UIManager:close(dlg)
                        plugin:scanLibraryAsync(function()
                            refreshMenu(false)
                        end)
                    end,
                }},
                {{
                    text = _("Close"),
                    callback = function() UIManager:close(dlg) end,
                }},
            },
        }
        UIManager:show(dlg)
    end

    -- Top Filter Tab Strip: Todo | Libros | Manga | Leyendo | No leídos | Terminados
    local function buildFilterTabBar(avail_w)
        local pad_h = Screen:scaleBySize(6)
        local pad_v = Screen:scaleBySize(6)
        local gap = Screen:scaleBySize(4)
        local usable_w = math.max(120, avail_w - pad_h * 2)
        local num_tabs = #FILTER_TABS
        local tab_w = math.floor((usable_w - gap * (num_tabs - 1)) / num_tabs)

        local row = { align = "center" }
        for i, tab in ipairs(FILTER_TABS) do
            local t_id = tab.id
            local is_active = (active_tab == t_id)
            if i > 1 then
                row[#row + 1] = HorizontalSpan:new{ width = gap }
            end
            local btn = Button:new{
                text = _(tab.label_key),
                width = tab_w,
                bordersize = is_active and math.max(2, Screen:scaleBySize(2)) or 1,
                radius = Screen:scaleBySize(4),
                padding_v = Screen:scaleBySize(5),
                padding_h = Screen:scaleBySize(2),
                text_font_size = 13,
                text_font_bold = is_active,
                callback = function()
                    if active_tab ~= t_id then
                        active_tab = t_id
                        s:set("default_tab", active_tab)
                        s:save()
                        refreshMenu(true)
                    end
                end,
            }
            if is_active then
                btn = FrameContainer:new{
                    bordersize = 0,
                    padding = 0,
                    margin = 0,
                    background = Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY,
                    btn,
                }
            end
            row[#row + 1] = btn
        end

        return VerticalGroup:new{
            align = "left",
            FrameContainer:new{
                width = avail_w,
                padding_top = pad_v,
                padding_bottom = pad_v,
                padding_left = pad_h,
                padding_right = pad_h,
                bordersize = 0,
                background = Blitbuffer.COLOR_WHITE,
                HorizontalGroup:new(row),
            },
            LineWidget:new{
                dimen = Geom:new{ w = avail_w, h = math.max(1, Screen:scaleBySize(1)) },
                background = Blitbuffer.COLOR_GRAY,
            },
        }
    end

    local initial_entries, initial_count = buildMenuEntries()
    local folders = s:getEffectiveFolders()
    local empty_msg = (#folders == 0)
        and (_("No library folders configured.") .. "\n\n" .. _("Add a folder in Biblioteca Visual settings to scan your books and manga."))
        or _("No items match the current filter.")

    menu = LibraryGridMenu:new{
        title = buildHeaderTitle(),
        subtitle = buildHeaderSubtitle(initial_count),
        item_table = initial_entries,
        view_mode = view_mode,
        columns = s:get("grid_columns", 3),
        grid_rows = s:get("grid_rows", 3),
        list_rows = s:get("list_rows", 7),
        top_banner_builder = buildFilterTabBar,
        empty_message = empty_msg,
        title_bar_left_icon = "appbar.menu",
        onLeftButtonTap = openOptionsDialog,
        search_callback = function(text)
            search_query = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
            refreshMenu(true)
        end,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        covers_fullscreen = true,
        close_callback = function()
            UIManager:close(menu)
        end,
    }
    UIManager:show(menu)
end

return LibraryBrowser
