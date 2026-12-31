-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Manga Series View
-- Features a 1-tap "Continuar leyendo (Tomo/Cap X)" hero button at the top + sorted
-- Grid/List of all volumes and chapters with crisp read/unread/in-progress badges.

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LineWidget = require("ui/widget/linewidget")
local TextViewer = require("ui/widget/textviewer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local L10n = require("lib_common/l10n")
local LibraryGridMenu = require("lib_ui/grid_menu")

local _ = L10n.t
local T = L10n.template
local Screen = Device.screen

local SeriesView = {}

local function formatSeriesStatus(card)
    if card.status == "complete" then
        return _("Finished")
    elseif card.status == "reading" then
        return _("In progress")
    end
    return _("New")
end

local function chapterStatusBadge(item)
    local st = item.status or "new"
    local pct = tonumber(item.percent_finished) or 0
    if st == "complete" or pct >= 0.98 then
        return _("Read"), true
    elseif st == "reading" or pct > 0 then
        return string.format("%d%%", math.floor(pct * 100 + 0.5)), false
    end
    return _("New"), false
end

local function buildHeroLabel(card)
    local target = card.continue_item or (card.items and card.items[1])
    local label = target and target.order and target.order.short_label or (target and target.filename) or ""
    if card.status == "complete" then
        return "↺ " .. T("Read again (%1)", label)
    elseif card.status == "reading" then
        return "▶ " .. T("Continue reading (%1)", label)
    end
    return "▶ " .. T("Start reading (%1)", label)
end

local function showChapterDetails(item, card)
    local lines = {
        T("Series: %1", card.title or ""),
        T("File: %1", item.filename or ""),
        T("Format: %1", (item.ext or ""):upper()),
        T("Status: %1", (chapterStatusBadge(item))),
        "",
        item.path or "",
    }
    UIManager:show(TextViewer:new{
        title = (item.order and item.order.short_label) or item.filename or _("Details"),
        text = table.concat(lines, "\n"),
    })
end

function SeriesView.show(plugin, card, on_close_refresh)
    if type(card) ~= "table" then return end

    local ascending = true
    local view_mode = plugin.settings:get("view_mode", "list")
    local menu

    local function buildEntries()
        local items = card.items or {}
        local ordered = {}
        if ascending then
            for i = 1, #items do ordered[i] = items[i] end
        else
            for i = #items, 1, -1 do ordered[#ordered + 1] = items[i] end
        end

        local entries = {}
        local auto_covers = plugin.settings:get("auto_extract_covers", true)
        for __, it in ipairs(ordered) do
            local item = it
            local badge_text, inverted = chapterStatusBadge(item)
            local short_lbl = (item.order and item.order.short_label) or item.filename
            local title_str = short_lbl
            if item.comicinfo and item.comicinfo.title and item.comicinfo.title ~= "" then
                title_str = short_lbl .. " — " .. item.comicinfo.title
            end

            local sub_parts = { badge_text }
            if item.filename and item.filename ~= short_lbl then
                sub_parts[#sub_parts + 1] = item.filename
            end

            entries[#entries + 1] = {
                text = title_str,
                title = title_str,
                subtitle = table.concat(sub_parts, "  •  "),
                format_badge = (item.ext or "CBZ"):upper(),
                status_badge = badge_text,
                status_inverted = inverted,
                progress_ratio = item.percent_finished or 0,
                no_cover = (view_mode == "list"),
                resolve_cover = function()
                    if not plugin.cover_cache then return nil end
                    return plugin.cover_cache:resolveCover({
                        type = "book",
                        id = "ch_" .. (item.path or ""),
                        path = item.path,
                        representative_path = item.path,
                    }, {
                        cache_only = not auto_covers,
                        skip_folder_cover = true,
                    })
                end,
                callback = function()
                    if menu then UIManager:close(menu) end
                    plugin:openBookFile(item.path)
                end,
                hold_callback = function()
                    local dlg
                    dlg = ButtonDialog:new{
                        title = title_str,
                        buttons = {
                            {{
                                text = _("Open"),
                                callback = function()
                                    UIManager:close(dlg)
                                    if menu then UIManager:close(menu) end
                                    plugin:openBookFile(item.path)
                                end,
                            }},
                            {{
                                text = _("Details"),
                                callback = function()
                                    UIManager:close(dlg)
                                    showChapterDetails(item, card)
                                end,
                            }},
                            {{
                                text = _("Cancel"),
                                callback = function() UIManager:close(dlg) end,
                            }},
                        },
                    }
                    UIManager:show(dlg)
                end,
            }
        end
        return entries
    end

    local function buildHeroBanner(avail_w)
        local pad_h = Screen:scaleBySize(14)
        local pad_v = Screen:scaleBySize(10)
        local btn_w = math.max(120, avail_w - pad_h * 2)
        local target = card.continue_item or (card.items and card.items[1])

        local summary_str = T("%1/%2 read", card.completed_count or 0, card.total_count or 0)
            .. "  •  " .. formatSeriesStatus(card)
        if (card.unread_count or 0) > 0 then
            summary_str = summary_str .. "  •  "
                .. ((card.unread_count == 1) and _("1 new") or T("%1 new", card.unread_count))
        end

        local hero_btn = Button:new{
            text = buildHeroLabel(card),
            width = btn_w,
            bordersize = math.max(2, Screen:scaleBySize(2)),
            radius = Screen:scaleBySize(6),
            padding = Screen:scaleBySize(8),
            text_font_size = 18,
            text_font_bold = true,
            callback = function()
                if target and target.path then
                    if menu then UIManager:close(menu) end
                    plugin:openBookFile(target.path)
                end
            end,
        }

        local small_btn_w = math.floor((btn_w - Screen:scaleBySize(10)) / 2)
        local sort_btn = Button:new{
            text = ascending and _("Ascending (1 → N)") or _("Descending (N → 1)"),
            width = small_btn_w,
            bordersize = 1,
            padding = Screen:scaleBySize(4),
            text_font_size = 14,
            callback = function()
                ascending = not ascending
                if menu then
                    menu:switchItemTable(card.title, buildEntries(), 1)
                end
            end,
        }
        local view_btn = Button:new{
            text = (view_mode == "grid") and (_("View mode") .. ": " .. _("List")) or (_("View mode") .. ": " .. _("Grid")),
            width = small_btn_w,
            bordersize = 1,
            padding = Screen:scaleBySize(4),
            text_font_size = 14,
            callback = function()
                view_mode = (view_mode == "grid") and "list" or "grid"
                if menu then
                    menu.view_mode = view_mode
                    menu:switchItemTable(card.title, buildEntries(), 1)
                end
            end,
        }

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
                VerticalGroup:new{
                    align = "center",
                    TextWidget:new{
                        text = summary_str,
                        face = Font:getFace("smallinfofont", 15),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
                        max_width = btn_w,
                    },
                    VerticalSpan:new{ width = Screen:scaleBySize(8) },
                    hero_btn,
                    VerticalSpan:new{ width = Screen:scaleBySize(8) },
                    HorizontalGroup:new{
                        align = "center",
                        sort_btn,
                        HorizontalSpan:new{ width = Screen:scaleBySize(10) },
                        view_btn,
                    },
                },
            },
            LineWidget:new{
                dimen = Geom:new{ w = avail_w, h = math.max(1, Screen:scaleBySize(1)) },
                background = Blitbuffer.COLOR_GRAY,
            },
        }
    end

    menu = LibraryGridMenu:new{
        title = card.title or _("Manga"),
        item_table = buildEntries(),
        view_mode = view_mode,
        columns = plugin.settings:get("grid_columns", 3),
        grid_rows = math.max(2, plugin.settings:get("grid_rows", 3) - 1),
        list_rows = math.max(5, plugin.settings:get("list_rows", 7)),
        top_banner_builder = buildHeroBanner,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        covers_fullscreen = true,
        close_callback = function()
            UIManager:close(menu)
            if type(on_close_refresh) == "function" then
                on_close_refresh()
            end
        end,
    }
    UIManager:show(menu)
end

return SeriesView
