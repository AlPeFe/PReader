-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Manga Series View
-- A 1-tap "Continue reading (Vol. X)" button on top of the sorted grid/list of volumes and chapters.

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LineWidget = require("ui/widget/linewidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Components = require("lib_ui/components")
local L10n = require("lib_common/l10n")
local LibraryGridMenu = require("lib_ui/grid_menu")
local SeriesGrouper = require("lib_domain/series_grouper")

local _ = L10n.t
local T = L10n.template
local Screen = Device.screen

local SeriesView = {}

-- The open view: { plugin, card, menu, ascending, view_mode }
local current

local function itemStatus(item)
    local pct = tonumber(item.percent_finished) or 0
    if item.status == "complete" or pct >= 0.98 then
        return "complete", 1
    elseif item.status == "reading" or pct > 0 then
        return "reading", pct
    end
    return "new", 0
end

local function itemStatusText(item)
    local status, pct = itemStatus(item)
    if status == "complete" then return _("Read") end
    if status == "reading" and pct > 0 then return T("%1% read", Components.percent(pct)) end
    return Components.statusText(status)
end

local function heroLabel(card)
    local label = card.continue_item and SeriesGrouper.shortLabel(card.continue_item) or ""
    if card.status == "complete" then
        return T("Read again (%1)", label)
    elseif card.status == "reading" then
        return T("Continue reading (%1)", label)
    end
    return T("Start reading (%1)", label)
end

local function showChapterDetails(item, card)
    UIManager:show(TextViewer:new{
        title = SeriesGrouper.shortLabel(item),
        text = table.concat({
            T("Series: %1", card.title),
            T("Status: %1", itemStatusText(item)),
            T("Format: %1", (item.ext or ""):upper()),
            T("File: %1", item.path),
        }, "\n"),
    })
end

local function showChapterActions(view, item, title)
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
        title = title,
        title_align = "center",
        buttons = {
            action(_("Open"), function() view.plugin:openBookFile(item.path) end),
            action(_("Details"), function() showChapterDetails(item, view.card) end),
            action(_("Refresh cover"), function()
                view.plugin.cover_cache:resolveCover({ type = "book", path = item.path },
                    { force = true, skip_folder_cover = true })
                SeriesView.refresh()
            end),
            action(_("Show in file manager"), function()
                view.plugin:openInFileManager(item.path)
            end),
            action(_("Cancel")),
        },
    }
    UIManager:show(dlg)
end

local function buildEntries(view)
    local plugin, items = view.plugin, view.card.items
    local auto_covers = plugin.settings:get("auto_extract_covers", true)
    local entries = {}
    for i = 1, #items do
        local item = items[view.ascending and i or #items + 1 - i]
        local status, pct = itemStatus(item)
        local label = SeriesGrouper.shortLabel(item)
        local title = label
        if item.comicinfo and item.comicinfo.title and item.comicinfo.title ~= "" then
            title = label .. " — " .. item.comicinfo.title
        end
        local cover_card = { type = "book", path = item.path }

        entries[i] = {
            text = title,
            title = title,
            subtitle = itemStatusText(item),
            placeholder = label,
            status_badge = status == "complete" and _("Read") or nil,
            progress_ratio = pct,
            peek_cover = function()
                local path, pending = plugin.cover_cache:resolveCover(cover_card,
                    { cache_only = true, skip_folder_cover = true })
                return path, pending and auto_covers
            end,
            resolve_cover = function()
                return plugin.cover_cache:resolveCover(cover_card, { skip_folder_cover = true })
            end,
            callback = function() plugin:openBookFile(item.path) end,
            hold_callback = function() showChapterActions(view, item, title) end,
        }
    end
    return entries
end

local function subtitle(card)
    local summary = Components.seriesSummary(card)
    if card.author and card.author ~= "" then
        return card.author .. Components.SEPARATOR .. summary
    end
    return summary
end

local function buildHeroBanner(view, avail_w)
    local pad = Screen:scaleBySize(14)
    local gap = Screen:scaleBySize(8)
    local width = avail_w - pad * 2
    local card = view.card
    local half_w = math.floor((width - gap) / 2)

    local function smallButton(text, callback)
        return Button:new{
            text = text,
            width = half_w,
            bordersize = Screen:scaleBySize(1),
            radius = 0,
            padding = Screen:scaleBySize(5),
            text_font_size = 16,
            text_font_bold = false,
            show_parent = view.menu,
            callback = callback,
        }
    end

    local group = VerticalGroup:new{
        align = "center",
        Button:new{
            text = heroLabel(card),
            width = width,
            bordersize = Screen:scaleBySize(2),
            radius = 0,
            padding = Screen:scaleBySize(9),
            text_font_size = 20,
            text_font_bold = true,
            show_parent = view.menu,
            callback = function()
                if card.continue_item then view.plugin:openBookFile(card.continue_item.path) end
            end,
        },
        VerticalSpan:new{ width = gap },
        HorizontalGroup:new{
            align = "center",
            smallButton(view.ascending and _("Ascending (1 → N)") or _("Descending (N → 1)"), function()
                view.ascending = not view.ascending
                SeriesView.refresh(1)
            end),
            HorizontalSpan:new{ width = gap },
            smallButton(T("View mode: %1", view.view_mode == "grid" and _("Grid") or _("List")), function()
                view.view_mode = view.view_mode == "grid" and "list" or "grid"
                SeriesView.refresh(1)
            end),
        },
    }
    return VerticalGroup:new{
        align = "left",
        CenterContainer:new{
            dimen = Geom:new{ w = avail_w, h = group:getSize().h + 2 * gap },
            group,
        },
        LineWidget:new{
            dimen = Geom:new{ w = avail_w, h = Screen:scaleBySize(1) },
            background = Blitbuffer.COLOR_GRAY,
        },
    }
end

-- Rebuild the open view. page: 1 to go back to the first page, nil to stay on the current one.
function SeriesView.refresh(page)
    local view = current
    if not view then return end
    -- The library may have been regrouped since the view was opened
    view.card = view.plugin.index:findSeriesCard(view.card.representative_path) or view.card
    view.menu.view_mode = view.view_mode
    view.menu:switchItemTable(view.card.title, buildEntries(view), page or -1, nil, subtitle(view.card))
end

-- State to reopen this view after reading, or nil when it is closed.
function SeriesView.captureState()
    if not current then return nil end
    return {
        path = current.card.representative_path,
        page = current.menu.page,
        ascending = current.ascending,
        view_mode = current.view_mode,
    }
end

function SeriesView.close()
    if current then UIManager:close(current.menu) end
end

function SeriesView.show(plugin, card, restore)
    if type(card) ~= "table" or type(card.items) ~= "table" then return end
    SeriesView.close()
    restore = restore or {}
    local view = {
        plugin = plugin,
        card = card,
        ascending = restore.ascending ~= false,
        view_mode = restore.view_mode or plugin.settings:get("view_mode", "grid"),
    }
    current = view
    view.menu = LibraryGridMenu:new{
        name = "preader_library_series",
        title = card.title,
        subtitle = subtitle(card),
        item_table = buildEntries(view),
        view_mode = view.view_mode,
        columns = plugin.settings:get("grid_columns", 3),
        grid_rows = plugin.settings:get("grid_rows", 2),
        list_rows = plugin.settings:get("list_rows", 7),
        start_page = restore.page,
        top_banner_builder = function(avail_w) return buildHeroBanner(view, avail_w) end,
        on_covers_done = function() plugin.cover_cache:flushIndex() end,
        on_closed = function()
            if current == view then current = nil end
        end,
    }
    UIManager:show(view.menu)
end

return SeriesView
