-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Unified 3x3 Color Cover Grid & List Menu
-- Tuned for Kobo Clara Colour (1072x1448 Kaleido 3, 512MB RAM):
--   - Cached font metrics (zero per-tile TextBoxWidget layout thrashing)
--   - Format badge (MANGA / EPUB / PDF), count/unread badge (12/24, 3 nuevos), bottom progress bar
--   - Seamless Grid / List switching + top banner slot (Filter Tabs or Continue Reading hero button)

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local L10n = require("lib_common/l10n")
local _ = L10n.t

local Screen = Device.screen

local GRID_LAYOUT = {
    padding = Screen:scaleBySize(6),
    cover_text_gap = Screen:scaleBySize(5),
    text_height = Screen:scaleBySize(44),
    badge_margin = Screen:scaleBySize(4),
}

local LIST_LAYOUT = {
    padding_v = Screen:scaleBySize(5),
    padding_h = Screen:scaleBySize(14),
    cover_text_gap = Screen:scaleBySize(12),
    delimiter_h = math.max(1, Screen:scaleBySize(1)),
}

-- Cached font metric table: avoids creating multiple TextBoxWidgets per tile on page turns.
local FONT_METRICS_CACHE = {}

local function pickTitleFace(text, box_width, max_height)
    local len = type(text) == "string" and #text or 0
    local bucket = math.floor(len / 8)
    local cache_key = string.format("%d:%d:%d", math.floor(box_width), math.floor(max_height), bucket)
    local cached_size = FONT_METRICS_CACHE[cache_key]
    if cached_size then
        return Font:getFace("smallinfofont", cached_size)
    end

    local chosen = 12
    for __, size in ipairs({ 16, 15, 14, 13, 12 }) do
        local scaled_px = Screen:scaleBySize(size)
        local chars_per_line = math.max(6, math.floor(box_width / (scaled_px * 0.56)))
        local est_lines = math.max(1, math.ceil(math.max(1, len) / chars_per_line))
        local est_height = est_lines * (scaled_px * 1.28)
        if est_height <= max_height then
            chosen = size
            break
        end
    end

    FONT_METRICS_CACHE[cache_key] = chosen
    return Font:getFace("smallinfofont", chosen)
end

local function createBadge(text, opts)
    opts = opts or {}
    local font_size = opts.font_size or 10
    local str = tostring(text)
    local badge_w = math.max(
        Screen:scaleBySize(24),
        math.floor(Screen:scaleBySize(10) + #str * Screen:scaleBySize(6.2))
    )
    local badge_h = Screen:scaleBySize(18)
    local bg = opts.bg or Blitbuffer.COLOR_WHITE
    local fg = opts.fg or Blitbuffer.COLOR_BLACK

    local badge = FrameContainer:new{
        bordersize = math.max(1, Screen:scaleBySize(1)),
        padding = 0,
        background = bg,
        dimen = Geom:new{ w = badge_w, h = badge_h },
        CenterContainer:new{
            dimen = Geom:new{ w = badge_w, h = badge_h },
            TextWidget:new{
                text = str,
                face = Font:getFace("smallinfofont", font_size),
                fgcolor = fg,
                bold = opts.bold == true,
            },
        },
    }
    return badge, badge_w, badge_h
end

local function buildCoverPlaceholder(cover_w, cover_h, format_badge)
    return FrameContainer:new{
        bordersize = 0,
        padding = 0,
        background = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_GRAY_E,
        dimen = Geom:new{ w = cover_w, h = cover_h },
        CenterContainer:new{
            dimen = Geom:new{ w = cover_w, h = cover_h },
            TextWidget:new{
                text = tostring(format_badge or "BOOK"),
                face = Font:getFace("smallinfofont", math.max(14, math.min(22, math.floor(cover_w / 6)))),
                bold = true,
                fgcolor = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
            },
        },
    }
end

--------------------------------------------------------------------------------
-- Grid Tile Widget
--------------------------------------------------------------------------------
local LibraryGridItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
}

function LibraryGridItem:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }

    local entry = self.entry or {}
    local title_text = entry.title or entry.text or _("Untitled")
    local text_width = math.max(20, self.width - (GRID_LAYOUT.padding * 2))

    local v_text_space = GRID_LAYOUT.text_height + GRID_LAYOUT.cover_text_gap
    local v_padding = GRID_LAYOUT.padding * 2
    local cover_h = math.max(36, self.height - v_text_space - v_padding)
    local cover_w = math.floor(cover_h * 2 / 3)
    local max_w = self.width - (GRID_LAYOUT.padding * 2)
    if cover_w > max_w then
        cover_w = max_w
        cover_h = math.floor(cover_w * 3 / 2)
    end

    local cover_path = entry.cover_path
    if not cover_path and not entry._cover_attempted and type(entry.resolve_cover) == "function" then
        entry._cover_attempted = true
        local ok_cov, resolved = pcall(entry.resolve_cover)
        if ok_cov and type(resolved) == "string" and resolved ~= "" then
            cover_path = resolved
            entry.cover_path = resolved
        end
    end

    local cover_widget
    if cover_path then
        local ok_img, img = pcall(ImageWidget.new, ImageWidget, {
            file = cover_path,
            width = cover_w,
            height = cover_h,
            scale_factor = 0,
            alpha = true,
        })
        if ok_img and img then
            cover_widget = img
        end
    end
    if not cover_widget then
        cover_widget = buildCoverPlaceholder(cover_w, cover_h, entry.format_badge)
    end

    local fmt_badge = nil
    if entry.format_badge and entry.format_badge ~= "" then
        local is_manga = entry.format_badge == "MANGA"
        fmt_badge = createBadge(entry.format_badge, {
            font_size = 9,
            bold = true,
            bg = is_manga and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            fg = is_manga and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
        })
    end

    local count_badge, cnt_w = nil, 0
    if entry.count_badge and entry.count_badge ~= "" then
        count_badge, cnt_w = createBadge(entry.count_badge, {
            font_size = 10,
            bold = true,
            bg = Blitbuffer.COLOR_WHITE,
            fg = Blitbuffer.COLOR_BLACK,
        })
    end

    local status_badge, st_w, st_h = nil, 0, 0
    if entry.status_badge and entry.status_badge ~= "" then
        status_badge, st_w, st_h = createBadge(entry.status_badge, {
            font_size = 9,
            bold = true,
            bg = entry.status_inverted and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            fg = entry.status_inverted and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
        })
    end

    local prog_ratio = tonumber(entry.progress_ratio) or 0
    local show_bar = prog_ratio > 0
    local bar_h = show_bar and math.max(5, Screen:scaleBySize(6)) or 0

    local orig_paintTo = cover_widget.paintTo
    cover_widget.paintTo = function(this, canvas, x, y)
        orig_paintTo(this, canvas, x, y)
        local bw = math.max(1, Screen:scaleBySize(1))
        local bc = Blitbuffer.COLOR_GRAY
        canvas:paintRect(x, y, cover_w, bw, bc)
        canvas:paintRect(x, y + cover_h - bw, cover_w, bw, bc)
        canvas:paintRect(x, y, bw, cover_h, bc)
        canvas:paintRect(x + cover_w - bw, y, bw, cover_h, bc)

        if show_bar then
            local inner_w = math.max(0, cover_w - bw * 2)
            local bar_x = x + bw
            local bar_y = y + cover_h - bw - bar_h
            canvas:paintRect(bar_x, bar_y - bw, inner_w, bw, Blitbuffer.COLOR_GRAY)
            canvas:paintRect(bar_x, bar_y, inner_w, bar_h, Blitbuffer.COLOR_WHITE)
            local fill_w = math.min(inner_w, math.floor(inner_w * math.min(1, prog_ratio) + 0.5))
            if fill_w > 0 then
                canvas:paintRect(bar_x, bar_y, fill_w, bar_h, Blitbuffer.COLOR_BLACK)
            end
        end

        local m = GRID_LAYOUT.badge_margin
        if fmt_badge then
            fmt_badge:paintTo(canvas, x + m, y + m)
        end
        if count_badge then
            count_badge:paintTo(canvas, x + cover_w - cnt_w - m, y + m)
        end
        if status_badge then
            status_badge:paintTo(canvas, x + cover_w - st_w - m, y + cover_h - st_h - m - bar_h)
        end
    end

    local title_face = pickTitleFace(title_text, text_width, GRID_LAYOUT.text_height)
    local title_widget = TextBoxWidget:new{
        text = title_text,
        face = title_face,
        width = text_width,
        height = GRID_LAYOUT.text_height,
        alignment = "center",
        bold = true,
    }

    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = GRID_LAYOUT.padding,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{
                w = self.width - (GRID_LAYOUT.padding * 2),
                h = self.height - (GRID_LAYOUT.padding * 2),
            },
            VerticalGroup:new{
                align = "center",
                cover_widget,
                VerticalSpan:new{ width = GRID_LAYOUT.cover_text_gap },
                title_widget,
            },
        },
    }
end

function LibraryGridItem:onTapSelect()
    if self.menu and self.menu.onMenuSelect then
        self.menu:onMenuSelect(self.entry)
        return true
    end
    return false
end

function LibraryGridItem:onHoldSelect()
    if self.menu and self.menu.onMenuHold then
        self.menu:onMenuHold(self.entry)
        return true
    end
    return false
end

--------------------------------------------------------------------------------
-- List Row Widget
--------------------------------------------------------------------------------
local LibraryListItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
}

function LibraryListItem:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }

    local entry = self.entry or {}
    local title_text = entry.title or entry.text or _("Untitled")
    local subtitle_text = entry.subtitle or ""
    local show_cover = entry.no_cover ~= true

    local inner_h = math.max(24, self.height - (LIST_LAYOUT.padding_v * 2) - LIST_LAYOUT.delimiter_h)
    local cover_w = show_cover and math.floor(inner_h * 2 / 3) or 0
    local text_w = math.max(
        60,
        self.width - (LIST_LAYOUT.padding_h * 2) - (show_cover and (cover_w + LIST_LAYOUT.cover_text_gap) or 0)
    )

    local row_parts = { align = "center" }
    if show_cover then
        local cover_path = entry.cover_path
        if not cover_path and not entry._cover_attempted and type(entry.resolve_cover) == "function" then
            entry._cover_attempted = true
            local ok_cov, resolved = pcall(entry.resolve_cover)
            if ok_cov and type(resolved) == "string" and resolved ~= "" then
                cover_path = resolved
                entry.cover_path = resolved
            end
        end
        local cw
        if cover_path then
            local ok_img, img = pcall(ImageWidget.new, ImageWidget, {
                file = cover_path,
                width = cover_w,
                height = inner_h,
                scale_factor = 0,
                alpha = true,
            })
            if ok_img and img then
                cw = img
            end
        end
        if not cw then
            cw = buildCoverPlaceholder(cover_w, inner_h, entry.format_badge)
        end
        row_parts[#row_parts + 1] = cw
        row_parts[#row_parts + 1] = HorizontalSpan:new{ width = LIST_LAYOUT.cover_text_gap }
    end

    local text_col = { align = "left" }
    text_col[#text_col + 1] = TextWidget:new{
        text = title_text,
        face = Font:getFace("smallinfofont", 18),
        bold = true,
        max_width = text_w,
    }
    if subtitle_text ~= "" then
        text_col[#text_col + 1] = VerticalSpan:new{ width = Screen:scaleBySize(3) }
        text_col[#text_col + 1] = TextWidget:new{
            text = subtitle_text,
            face = Font:getFace("smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK,
            max_width = text_w,
        }
    end

    local prog_ratio = tonumber(entry.progress_ratio) or 0
    if prog_ratio > 0 then
        local bar_w = math.min(text_w, Screen:scaleBySize(180))
        local bar_h = math.max(4, Screen:scaleBySize(5))
        local fill_w = math.max(2, math.floor(bar_w * math.min(1, prog_ratio) + 0.5))
        text_col[#text_col + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
        local bar_box = FrameContainer:new{
            bordersize = 1,
            padding = 0,
            margin = 0,
            background = Blitbuffer.COLOR_WHITE,
            dimen = Geom:new{ w = bar_w, h = bar_h },
            HorizontalGroup:new{
                FrameContainer:new{
                    bordersize = 0,
                    padding = 0,
                    margin = 0,
                    background = Blitbuffer.COLOR_BLACK,
                    dimen = Geom:new{ w = fill_w, h = bar_h },
                    HorizontalSpan:new{ width = fill_w },
                },
            },
        }
        text_col[#text_col + 1] = bar_box
    end

    row_parts[#row_parts + 1] = VerticalGroup:new(text_col)

    self[1] = VerticalGroup:new{
        align = "left",
        FrameContainer:new{
            width = self.width,
            height = self.height - LIST_LAYOUT.delimiter_h,
            padding_top = LIST_LAYOUT.padding_v,
            padding_bottom = LIST_LAYOUT.padding_v,
            padding_left = LIST_LAYOUT.padding_h,
            padding_right = LIST_LAYOUT.padding_h,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            HorizontalGroup:new(row_parts),
        },
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = LIST_LAYOUT.delimiter_h },
            background = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_GRAY,
        },
    }
end

function LibraryListItem:onTapSelect()
    if self.menu and self.menu.onMenuSelect then
        self.menu:onMenuSelect(self.entry)
        return true
    end
    return false
end

function LibraryListItem:onHoldSelect()
    if self.menu and self.menu.onMenuHold then
        self.menu:onMenuHold(self.entry)
        return true
    end
    return false
end

--------------------------------------------------------------------------------
-- Unified LibraryGridMenu (supports Grid + List + Top Banner)
--------------------------------------------------------------------------------
local LibraryGridMenu = Menu:extend{
    view_mode = "grid", -- "grid" | "list"
    columns = 3,
    grid_rows = 3,
    list_rows = 7,
    top_banner_builder = nil,
    empty_message = nil,
}

function LibraryGridMenu:_recalculateDimen()
    local available_width = self.inner_dimen.w
    local available_height = self.inner_dimen.h

    if not self.is_borderless then available_height = available_height - 2 end
    if not self.no_title and self.title_bar then
        available_height = available_height - self.title_bar.dimen.h
    end
    if self.page_info then
        available_height = available_height - self.page_info:getSize().h
    end

    self._active_banner = nil
    if type(self.top_banner_builder) == "function" then
        self._active_banner = self.top_banner_builder(available_width)
        if self._active_banner then
            available_height = available_height - self._active_banner:getSize().h
        end
    end

    local is_grid = self.view_mode == "grid"
    local rows_per_page = is_grid and (self.grid_rows or 3) or (self.list_rows or 7)
    local cols = is_grid and (self.columns or 3) or 1

    self.item_height = math.max(40, math.floor(available_height / rows_per_page))
    self.perpage = rows_per_page

    local logical_per_page = rows_per_page * cols
    self.page_num = math.max(1, math.ceil(math.max(1, #self.item_table) / logical_per_page))
    if self.page > self.page_num then
        self.page = self.page_num
    end

    self.item_width = available_width
    self.item_dimen = Geom:new{ x = 0, y = 0, w = self.item_width, h = self.item_height }
end

function LibraryGridMenu:getPageNumber(item_number)
    local is_grid = self.view_mode == "grid"
    local cols = is_grid and (self.columns or 3) or 1
    local per_page = math.max(1, (self.perpage or 1) * cols)
    local idx = math.max(1, tonumber(item_number) or 1)
    return math.ceil(idx / per_page)
end

function LibraryGridMenu:updateItems(select_number)
    self.layout = {}
    self.item_group:clear()

    local old_dimen = self.dimen and self.dimen:copy()
    if self.content_group then self.content_group:resetLayout() end
    self:_recalculateDimen()

    if self.page_info then self.page_info:resetLayout() end
    if self.return_button then self.return_button:resetLayout() end

    if self._active_banner then
        table.insert(self.item_group, self._active_banner)
    end

    local is_grid = self.view_mode == "grid"
    local cols = is_grid and (self.columns or 3) or 1
    local logical_per_page = self.perpage * cols
    local idx_offset = (self.page - 1) * logical_per_page

    if #self.item_table == 0 then
        local empty_h = math.max(80, self.item_height * self.perpage)
        table.insert(self.item_group, CenterContainer:new{
            dimen = Geom:new{ w = self.item_width, h = empty_h },
            TextBoxWidget:new{
                text = self.empty_message or _("No items match the current filter."),
                face = Font:getFace("cfont", 18),
                width = math.floor(self.item_width * 0.8),
                alignment = "center",
            },
        })
    elseif is_grid then
        local col_w = math.floor(self.item_width / cols)
        for row = 1, self.perpage do
            local row_elements = { align = "center" }
            local layout_row = {}
            for col = 1, cols do
                local entry_idx = idx_offset + (row - 1) * cols + col
                local entry = self.item_table[entry_idx]
                if entry then
                    local grid_item = LibraryGridItem:new{
                        entry = entry,
                        width = col_w,
                        height = self.item_height,
                        menu = self,
                    }
                    row_elements[#row_elements + 1] = grid_item
                    layout_row[#layout_row + 1] = grid_item
                else
                    row_elements[#row_elements + 1] = HorizontalSpan:new{ width = col_w }
                end
            end
            table.insert(self.item_group, HorizontalGroup:new(row_elements))
            if #layout_row > 0 then
                self.layout[#self.layout + 1] = layout_row
            end
        end
    else
        for row = 1, self.perpage do
            local entry_idx = idx_offset + row
            local entry = self.item_table[entry_idx]
            if entry then
                local list_item = LibraryListItem:new{
                    entry = entry,
                    width = self.item_width,
                    height = self.item_height,
                    menu = self,
                }
                table.insert(self.item_group, list_item)
                self.layout[#self.layout + 1] = { list_item }
            end
        end
    end

    self:updatePageInfo(select_number)
    UIManager:setDirty(self.show_parent, function()
        local refresh_dimen = old_dimen and old_dimen:combine(self.dimen) or self.dimen
        return "ui", refresh_dimen
    end)
end

function LibraryGridMenu:onMenuSelect(item)
    if item and item.callback then
        item.callback(item)
    end
end

function LibraryGridMenu:onMenuHold(item)
    if item and item.hold_callback then
        item.hold_callback(item)
    end
end

return LibraryGridMenu
