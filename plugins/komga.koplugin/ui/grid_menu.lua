-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Crisp 3x3 Color Cover Grid Menu
-- Tuned for Kobo Clara Colour: cached font metrics (no 5x TextBoxWidget thrashing!),
-- downloaded/unread/progress/selection badges, and bounded LRU cover cache lookup.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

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
local Menu = require("ui/widget/menu")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local L10n = require("common/l10n")
local _ = L10n.t

local function getScreen()
    return Device.screen
end

local function getGridLayout()
    local Screen = getScreen()
    return {
        padding = Screen:scaleBySize(6),
        cover_text_gap = Screen:scaleBySize(6),
        text_height = Screen:scaleBySize(44),
        badge_margin = Screen:scaleBySize(4),
    }
end

-- Cached font metric table: avoids creating 5 TextBoxWidgets per tile on every page turn!
local FONT_METRICS_CACHE = {}

local function pickTitleFace(text, box_width, max_height)
    local Screen = getScreen()
    local len = type(text) == "string" and #text or 0
    local bucket = math.floor(len / 8)
    local cache_key = string.format("%d:%d:%d", math.floor(box_width), math.floor(max_height), bucket)
    local cached_size = FONT_METRICS_CACHE[cache_key]
    if cached_size then
        return Font:getFace("smallinfofont", cached_size)
    end

    -- Fast metric estimation based on average glyph width (~0.56 * size) and line height (~1.25 * size)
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
    local Screen = getScreen()
    opts = opts or {}
    local font_size = opts.font_size or 11
    local text_len = #tostring(text)
    local badge_w
    if opts.square then
        badge_w = Screen:scaleBySize(22)
    else
        badge_w = math.max(Screen:scaleBySize(24), math.floor(Screen:scaleBySize(12) + text_len * Screen:scaleBySize(6.5)))
    end
    local badge_h = opts.square and Screen:scaleBySize(22) or Screen:scaleBySize(19)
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
                text = tostring(text),
                face = Font:getFace("smallinfofont", font_size),
                fgcolor = fg,
                bold = opts.bold == true,
            },
        },
    }
    return badge, badge_w, badge_h
end

local KomgaGridItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
}

function KomgaGridItem:init()
    local Screen = getScreen()
    local GRID_LAYOUT = getGridLayout()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }

    local entry = self.entry or {}
    local menu = self.menu
    local title_text = entry.text or entry.title or _("Unknown")
    local text_width = math.max(20, self.width - (GRID_LAYOUT.padding * 2))

    local select_key = entry.select_id or entry.cover_id
    local is_selected = menu and menu.selected_ids and select_key and menu.selected_ids[select_key] == true

    local cover_widget
    if entry.cover_id and entry.cover_type then
        local v_text_space = GRID_LAYOUT.text_height + GRID_LAYOUT.cover_text_gap
        local v_padding = GRID_LAYOUT.padding * 2
        local cover_h = math.max(30, self.height - v_text_space - v_padding)
        local cover_w = math.floor(cover_h * 2 / 3)
        local max_w = self.width - (GRID_LAYOUT.padding * 2)
        if cover_w > max_w then
            cover_w = max_w
            cover_h = math.floor(cover_w * 3 / 2)
        end

        local cover_path = entry.cover_path
        if not cover_path and menu and menu.cover_cache then
            cover_path = menu.cover_cache:getCoverPath(entry.cover_type, entry.cover_id)
        end

        if cover_path then
            local ok_img, img_w = pcall(ImageWidget.new, ImageWidget, {
                file = cover_path,
                width = cover_w,
                height = cover_h,
                scale_factor = 0,
                alpha = true,
            })
            if ok_img and img_w then
                cover_widget = img_w
            end
        end
        if not cover_widget then
            cover_widget = FrameContainer:new{
                bordersize = 0,
                padding = 0,
                background = Blitbuffer.COLOR_LIGHT_GRAY or Blitbuffer.COLOR_GRAY_E,
                dimen = Geom:new{ w = cover_w, h = cover_h },
                CenterContainer:new{
                    dimen = Geom:new{ w = cover_w, h = cover_h },
                    TextWidget:new{
                        text = entry.placeholder_icon or "📖",
                        face = Font:getFace("cfont", math.max(20, math.floor(cover_h / 4))),
                    },
                },
            }
        end

        -- Build crisp badges
        local check_badge, check_w = nil, 0
        if is_selected then
            check_badge, check_w = createBadge("✓", {
                font_size = 14,
                square = true,
                bold = true,
                bg = Blitbuffer.COLOR_BLACK,
                fg = Blitbuffer.COLOR_WHITE,
            })
        end

        local sub_badge = entry.subscribed and createBadge("★", {
            font_size = 13,
            square = true,
            bold = true,
            bg = Blitbuffer.COLOR_BLACK,
            fg = Blitbuffer.COLOR_WHITE,
        }) or nil

        local dl_badge, dl_w, dl_h
        if entry.downloaded_badge and entry.downloaded_badge ~= "" then
            local is_square = entry.downloaded_badge == "↓"
            dl_badge, dl_w, dl_h = createBadge(entry.downloaded_badge, {
                font_size = is_square and 13 or 10,
                square = is_square,
                bold = true,
            })
        end

        local status_badge, st_w, st_h
        if entry.status_badge and entry.status_badge ~= "" then
            status_badge, st_w, st_h = createBadge(entry.status_badge, {
                font_size = 10,
                bold = true,
            })
        end

        local prog_ratio = tonumber(entry.progress_ratio)
        local dl_ratio = tonumber(entry.download_ratio)
        local show_bar = (prog_ratio ~= nil and prog_ratio > 0) or (dl_ratio ~= nil and dl_ratio > 0)
        local bar_h = show_bar and math.max(4, Screen:scaleBySize(5)) or 0

        local orig_paintTo = cover_widget.paintTo
        cover_widget.paintTo = function(this, canvas, x, y)
            orig_paintTo(this, canvas, x, y)
            local bw = math.max(1, Screen:scaleBySize(1))
            local bc = is_selected and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY
            local border_thick = is_selected and math.max(2, Screen:scaleBySize(2)) or bw
            canvas:paintRect(x, y, cover_w, border_thick, bc)
            canvas:paintRect(x, y + cover_h - border_thick, cover_w, border_thick, bc)
            canvas:paintRect(x, y, border_thick, cover_h, bc)
            canvas:paintRect(x + cover_w - border_thick, y, border_thick, cover_h, bc)

            -- Crisp visual completion & download progress bar along bottom edge of cover tile
            if show_bar then
                local inner_w = math.max(0, cover_w - border_thick * 2)
                local bar_x = x + border_thick
                local bar_y = y + cover_h - border_thick - bar_h
                canvas:paintRect(bar_x, bar_y - bw, inner_w, bw, Blitbuffer.COLOR_GRAY)
                canvas:paintRect(bar_x, bar_y, inner_w, bar_h, Blitbuffer.COLOR_WHITE)
                if dl_ratio and dl_ratio > 0 then
                    local dl_fill = math.min(inner_w, math.floor(inner_w * math.min(1, dl_ratio) + 0.5))
                    if dl_fill > 0 then
                        canvas:paintRect(bar_x, bar_y, dl_fill, bar_h, Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_GRAY)
                    end
                end
                if prog_ratio and prog_ratio > 0 then
                    local pr_fill = math.min(inner_w, math.floor(inner_w * math.min(1, prog_ratio) + 0.5))
                    if pr_fill > 0 then
                        canvas:paintRect(bar_x, bar_y, pr_fill, bar_h, Blitbuffer.COLOR_BLACK)
                    end
                end
            end

            local m = GRID_LAYOUT.badge_margin
            if check_badge then
                check_badge:paintTo(canvas, x + m, y + m)
            end
            if sub_badge then
                local sub_x = check_badge and (x + m + check_w + math.max(2, Screen:scaleBySize(2))) or (x + m)
                sub_badge:paintTo(canvas, sub_x, y + m)
            end
            if dl_badge then
                dl_badge:paintTo(canvas, x + cover_w - dl_w - m, y + m)
            end
            if status_badge then
                status_badge:paintTo(canvas, x + cover_w - st_w - m, y + cover_h - st_h - m - bar_h)
            end
        end
    else
        local prefix = entry.subscribed and "★ " or ""
        if is_selected then
            title_text = "[✓] " .. prefix .. title_text
        elseif menu and menu.select_mode then
            title_text = "[ ] " .. prefix .. title_text
        elseif prefix ~= "" then
            title_text = prefix .. title_text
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

    local col_elements = { align = "center" }
    if cover_widget then
        col_elements[#col_elements + 1] = cover_widget
        col_elements[#col_elements + 1] = VerticalSpan:new{ width = GRID_LAYOUT.cover_text_gap }
    end
    col_elements[#col_elements + 1] = title_widget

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
            VerticalGroup:new(col_elements),
        },
    }
end

function KomgaGridItem:onTapSelect()
    if self.menu and self.menu.onMenuSelect then
        self.menu:onMenuSelect(self.entry)
        return true
    end
    return false
end

function KomgaGridItem:onHoldSelect()
    if self.menu and self.menu.onMenuHold then
        self.menu:onMenuHold(self.entry)
        return true
    end
    return false
end

local KomgaGridMenu = Menu:extend{
    columns = 3,
    grid_rows = 3,
    cover_cache = nil,
    selected_ids = nil,
    select_mode = false,
    on_page_changed = nil,
    sync_cover_fetch = false,
}

function KomgaGridMenu:getPageNumber(item_number)
    local logical_per_page = math.max(1, (self.perpage or self.grid_rows or 3) * (self.columns or 3))
    return math.max(1, math.ceil((tonumber(item_number) or 1) / logical_per_page))
end

function KomgaGridMenu:_cancelCoverFetch()
    if self._cover_fetch_task then
        if UIManager and UIManager.unschedule then
            pcall(UIManager.unschedule, UIManager, self._cover_fetch_task)
        end
        self._cover_fetch_task = nil
    end
end

function KomgaGridMenu:onCloseWidget()
    self._closed = true
    self:_cancelCoverFetch()
    if Menu.onCloseWidget then
        Menu.onCloseWidget(self)
    end
end

function KomgaGridMenu:_recalculateDimen()
    local available_width = self.inner_dimen.w
    local available_height = self.inner_dimen.h

    if not self.is_borderless then available_height = available_height - 2 end
    if not self.no_title and self.title_bar then
        available_height = available_height - self.title_bar.dimen.h
    end
    if self.page_info then
        available_height = available_height - self.page_info:getSize().h
    end

    local rows_per_page = self.grid_rows or 3
    self.item_height = math.floor(available_height / rows_per_page)
    self.perpage = rows_per_page

    local logical_per_page = rows_per_page * self.columns
    self.page_num = math.max(1, math.ceil(#self.item_table / logical_per_page))
    if self.page > self.page_num then
        self.page = self.page_num
    end

    self.item_width = available_width
    self.item_dimen = Geom:new{ x = 0, y = 0, w = self.item_width, h = self.item_height }
end

function KomgaGridMenu:updateItems(select_number)
    self.layout = {}
    self.item_group:clear()

    local old_dimen = self.dimen and self.dimen:copy()
    self:_recalculateDimen()

    if self.page_info then self.page_info:resetLayout() end
    if self.return_button then self.return_button:resetLayout() end

    local logical_per_page = self.perpage * self.columns
    local idx_offset = (self.page - 1) * logical_per_page
    local col_w = math.floor(self.item_width / self.columns)
    local start_idx = idx_offset + 1
    local end_idx = math.min(#self.item_table, idx_offset + logical_per_page)
    local missing_covers = {}
    self._attempted_cover_keys = self._attempted_cover_keys or {}

    for row = 1, self.perpage do
        local row_elements = { align = "center" }
        local layout_row = {}
        for col = 1, self.columns do
            local entry_idx = idx_offset + (row - 1) * self.columns + col
            local entry = self.item_table[entry_idx]
            if entry then
                if entry.cover_id and entry.cover_type then
                    local ckey = tostring(entry.cover_type) .. "_" .. tostring(entry.cover_id)
                    local has_cover = entry.cover_path
                        or (self.cover_cache and self.cover_cache:getCoverPath(entry.cover_type, entry.cover_id))
                    if has_cover then
                        entry.cover_path = has_cover
                    elseif not self._attempted_cover_keys[ckey] then
                        missing_covers[#missing_covers + 1] = entry
                    end
                end
                local grid_item = KomgaGridItem:new{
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

    self:updatePageInfo(select_number)
    UIManager:setDirty(self.show_parent, function()
        local refresh_dimen = old_dimen and old_dimen:combine(self.dimen) or self.dimen
        return "ui", refresh_dimen
    end)

    -- Fetch missing covers for the current visible page (Page 2, 3, ... N) without blocking initial draw!
    if #missing_covers > 0 and type(self.on_page_changed) == "function"
        and not self._skip_cover_fetch and not self._closed then
        self:_cancelCoverFetch()
        local target_page = self.page
        local function fetchVisible()
            self._cover_fetch_task = nil
            if self._closed or self.page ~= target_page then return end
            local ok_f, fetched = pcall(self.on_page_changed, missing_covers, start_idx, end_idx, self._attempted_cover_keys)
            if ok_f and tonumber(fetched) and tonumber(fetched) > 0
                and not self._closed and self.page == target_page then
                self._skip_cover_fetch = true
                pcall(self.updateItems, self, select_number)
                self._skip_cover_fetch = false
            end
        end
        if self.sync_cover_fetch or not (UIManager and UIManager.scheduleIn) then
            fetchVisible()
        else
            self._cover_fetch_task = fetchVisible
            UIManager:scheduleIn(0.05, fetchVisible)
        end
    end
end

function KomgaGridMenu:onMenuSelect(item)
    if item and item.callback then
        item.callback(item)
    end
end

function KomgaGridMenu:onMenuHold(item)
    if item and item.hold_callback then
        item.hold_callback(item)
    end
end

return KomgaGridMenu
