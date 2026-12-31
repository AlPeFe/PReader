-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Rich Cover List Menu
-- Displays crisp color thumbnails, title, subtitle, downloaded & progress badges, and selection state.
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
local LineWidget = require("ui/widget/linewidget")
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

local function getListLayout()
    local Screen = getScreen()
    return {
        padding_v = Screen:scaleBySize(4),
        padding_h = Screen:scaleBySize(18),
        cover_text_gap = Screen:scaleBySize(12),
        delimiter_h = math.max(1, Screen:scaleBySize(1)),
        badge_margin = Screen:scaleBySize(3),
    }
end

local function createBadge(text, opts)
    local Screen = getScreen()
    opts = opts or {}
    local font_size = opts.font_size or 10
    local badge_w = opts.square and Screen:scaleBySize(20)
        or math.max(Screen:scaleBySize(22), math.floor(Screen:scaleBySize(10) + #tostring(text) * Screen:scaleBySize(6)))
    local badge_h = opts.square and Screen:scaleBySize(20) or Screen:scaleBySize(17)
    local badge = FrameContainer:new{
        bordersize = math.max(1, Screen:scaleBySize(1)),
        padding = 0,
        background = opts.bg or Blitbuffer.COLOR_WHITE,
        dimen = Geom:new{ w = badge_w, h = badge_h },
        CenterContainer:new{
            dimen = Geom:new{ w = badge_w, h = badge_h },
            TextWidget:new{
                text = tostring(text),
                face = Font:getFace("smallinfofont", font_size),
                fgcolor = opts.fg or Blitbuffer.COLOR_BLACK,
                bold = opts.bold == true,
            },
        },
    }
    return badge, badge_w, badge_h
end

local KomgaListItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
}

function KomgaListItem:init()
    local Screen = getScreen()
    local LIST_LAYOUT = getListLayout()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }

    local entry = self.entry or {}
    local menu = self.menu
    local title_text = entry.text or entry.title or _("Unknown")
    local select_key = entry.select_id or entry.cover_id
    local is_selected = menu and menu.selected_ids and select_key and menu.selected_ids[select_key] == true

    if entry.subscribed then
        title_text = "★ " .. title_text
    end
    if menu and menu.select_mode then
        title_text = (is_selected and "[✓] " or "[ ] ") .. title_text
    end

    local text_width = self.width - (LIST_LAYOUT.padding_h * 2)
    local cover_widget
    local prog_ratio = tonumber(entry.progress_ratio)
    local dl_ratio = tonumber(entry.download_ratio)
    local show_bar = (prog_ratio ~= nil and prog_ratio > 0) or (dl_ratio ~= nil and dl_ratio > 0)

    if entry.cover_id and entry.cover_type then
        local cover_h = math.max(24, self.height - (LIST_LAYOUT.padding_v * 2) - LIST_LAYOUT.delimiter_h)
        local cover_w = math.floor(cover_h * 2 / 3)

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
                        face = Font:getFace("cfont", math.max(16, math.floor(cover_h / 3))),
                    },
                },
            }
        end

        local check_badge, check_w = nil, 0
        if is_selected then
            check_badge, check_w = createBadge("✓", {
                font_size = 13,
                square = true,
                bold = true,
                bg = Blitbuffer.COLOR_BLACK,
                fg = Blitbuffer.COLOR_WHITE,
            })
        end

        local sub_badge = entry.subscribed and createBadge("★", {
            font_size = 12,
            square = true,
            bold = true,
            bg = Blitbuffer.COLOR_BLACK,
            fg = Blitbuffer.COLOR_WHITE,
        }) or nil

        local dl_badge, dl_w, dl_h
        if entry.downloaded_badge and entry.downloaded_badge ~= "" then
            dl_badge, dl_w, dl_h = createBadge(entry.downloaded_badge, {
                font_size = 10,
                square = entry.downloaded_badge == "↓",
                bold = true,
            })
        end

        local orig_paintTo = cover_widget.paintTo
        cover_widget.paintTo = function(this, canvas, x, y)
            orig_paintTo(this, canvas, x, y)
            local bw = math.max(1, Screen:scaleBySize(1))
            local bc = is_selected and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY
            canvas:paintRect(x, y, cover_w, bw, bc)
            canvas:paintRect(x, y + cover_h - bw, cover_w, bw, bc)
            canvas:paintRect(x, y, bw, cover_h, bc)
            canvas:paintRect(x + cover_w - bw, y, bw, cover_h, bc)
            if check_badge then
                check_badge:paintTo(canvas, x + LIST_LAYOUT.badge_margin, y + LIST_LAYOUT.badge_margin)
            end
            if sub_badge then
                local sub_x = check_badge and (x + LIST_LAYOUT.badge_margin + check_w + math.max(2, Screen:scaleBySize(2)))
                    or (x + LIST_LAYOUT.badge_margin)
                sub_badge:paintTo(canvas, sub_x, y + LIST_LAYOUT.badge_margin)
            end
            if dl_badge then
                dl_badge:paintTo(canvas, x + cover_w - dl_w - LIST_LAYOUT.badge_margin, y + LIST_LAYOUT.badge_margin)
            end
        end

        text_width = text_width - cover_w - LIST_LAYOUT.cover_text_gap
    end

    local title_widget = TextBoxWidget:new{
        text = title_text,
        face = Font:getFace("smallinfofont", 19),
        width = math.max(40, text_width),
        alignment = "left",
        bold = true,
    }

    local text_group_elements = { align = "left", title_widget }
    if type(entry.subtitle) == "string" and entry.subtitle ~= "" then
        text_group_elements[#text_group_elements + 1] = VerticalSpan:new{ height = Screen:scaleBySize(3) }
        text_group_elements[#text_group_elements + 1] = TextBoxWidget:new{
            text = entry.subtitle,
            face = Font:getFace("smallinfofont", 15),
            width = math.max(40, text_width),
            alignment = "left",
            fgcolor = Blitbuffer.COLOR_GRAY_3 or Blitbuffer.COLOR_BLACK,
        }
    end

    -- Crisp lightweight visual completion & download progress bar below subtitle
    if show_bar then
        local bar_w = math.max(40, math.floor(text_width * 0.72))
        local bar_h = math.max(4, Screen:scaleBySize(5))
        local bar_widget = FrameContainer:new{
            bordersize = math.max(1, Screen:scaleBySize(1)),
            color = Blitbuffer.COLOR_GRAY,
            padding = 0,
            margin = 0,
            background = Blitbuffer.COLOR_WHITE,
            dimen = Geom:new{ w = bar_w, h = bar_h + math.max(2, Screen:scaleBySize(2)) },
            HorizontalSpan:new{ width = bar_w },
        }
        local orig_bar_paint = bar_widget.paintTo
        bar_widget.paintTo = function(this, canvas, x, y)
            orig_bar_paint(this, canvas, x, y)
            local bw = math.max(1, Screen:scaleBySize(1))
            local iw = math.max(0, bar_w - bw * 2)
            local ih = math.max(2, bar_h)
            if dl_ratio and dl_ratio > 0 then
                local dl_w_px = math.min(iw, math.floor(iw * math.min(1, dl_ratio) + 0.5))
                if dl_w_px > 0 then
                    canvas:paintRect(x + bw, y + bw, dl_w_px, ih, Blitbuffer.COLOR_GRAY_9 or Blitbuffer.COLOR_GRAY)
                end
            end
            if prog_ratio and prog_ratio > 0 then
                local pr_w_px = math.min(iw, math.floor(iw * math.min(1, prog_ratio) + 0.5))
                if pr_w_px > 0 then
                    canvas:paintRect(x + bw, y + bw, pr_w_px, ih, Blitbuffer.COLOR_BLACK)
                end
            end
        end
        text_group_elements[#text_group_elements + 1] = VerticalSpan:new{ height = Screen:scaleBySize(4) }
        text_group_elements[#text_group_elements + 1] = bar_widget
    end

    local row_elements = { align = "center" }
    if cover_widget then
        row_elements[#row_elements + 1] = cover_widget
        row_elements[#row_elements + 1] = HorizontalSpan:new{ width = LIST_LAYOUT.cover_text_gap }
    end
    row_elements[#row_elements + 1] = VerticalGroup:new(text_group_elements)

    local content_frame = FrameContainer:new{
        width = self.width,
        height = self.height - LIST_LAYOUT.delimiter_h,
        padding_top = LIST_LAYOUT.padding_v,
        padding_bottom = LIST_LAYOUT.padding_v,
        padding_left = LIST_LAYOUT.padding_h,
        padding_right = LIST_LAYOUT.padding_h,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{
                w = self.width - (LIST_LAYOUT.padding_h * 2),
                h = self.height - LIST_LAYOUT.delimiter_h - (LIST_LAYOUT.padding_v * 2),
            },
            HorizontalGroup:new(row_elements),
        },
    }

    local delimiter = LineWidget:new{
        dimen = Geom:new{ w = self.width, h = LIST_LAYOUT.delimiter_h },
        background = Blitbuffer.COLOR_GRAY,
    }

    self[1] = VerticalGroup:new{
        align = "left",
        content_frame,
        delimiter,
    }
end

function KomgaListItem:onTapSelect()
    if self.menu and self.menu.onMenuSelect then
        self.menu:onMenuSelect(self.entry)
        return true
    end
    return false
end

function KomgaListItem:onHoldSelect()
    if self.menu and self.menu.onMenuHold then
        self.menu:onMenuHold(self.entry)
        return true
    end
    return false
end

local KomgaListMenu = Menu:extend{
    list_rows = 6,
    cover_cache = nil,
    selected_ids = nil,
    select_mode = false,
    on_page_changed = nil,
    sync_cover_fetch = false,
}

function KomgaListMenu:_cancelCoverFetch()
    if self._cover_fetch_task then
        if UIManager and UIManager.unschedule then
            pcall(UIManager.unschedule, UIManager, self._cover_fetch_task)
        end
        self._cover_fetch_task = nil
    end
end

function KomgaListMenu:onCloseWidget()
    self._closed = true
    self:_cancelCoverFetch()
    if Menu.onCloseWidget then
        Menu.onCloseWidget(self)
    end
end

function KomgaListMenu:_recalculateDimen()
    local Screen = getScreen()
    local available_width = self.inner_dimen.w
    local available_height = self.inner_dimen.h

    if not self.is_borderless then available_height = available_height - 2 end
    if not self.no_title and self.title_bar then
        available_height = available_height - self.title_bar.dimen.h
    end
    if self.page_info then
        available_height = available_height - self.page_info:getSize().h
    end
    available_height = available_height - Screen:scaleBySize(8)

    local has_covers = false
    for __, item in ipairs(self.item_table or {}) do
        if item.cover_id then
            has_covers = true
            break
        end
    end

    if has_covers then
        self.perpage = self.list_rows or 6
    else
        local min_h = Screen:scaleBySize(52)
        self.perpage = math.max(1, math.min(self.no_cover_rows or 10, math.floor(available_height / min_h)))
    end
    self.item_height = math.floor(available_height / self.perpage)

    self.page_num = math.max(1, math.ceil(#self.item_table / self.perpage))
    if self.page > self.page_num then
        self.page = self.page_num
    end

    self.item_width = available_width
    self.item_dimen = Geom:new{ x = 0, y = 0, w = self.item_width, h = self.item_height }
end

function KomgaListMenu:updateItems(select_number)
    local LIST_LAYOUT = getListLayout()
    self.layout = {}
    self.item_group:clear()

    local old_dimen = self.dimen and self.dimen:copy()
    self:_recalculateDimen()

    if self.page_info then self.page_info:resetLayout() end
    if self.return_button then self.return_button:resetLayout() end

    table.insert(self.item_group, LineWidget:new{
        dimen = Geom:new{ w = self.item_width, h = LIST_LAYOUT.delimiter_h },
        background = Blitbuffer.COLOR_GRAY,
    })

    local idx_offset = (self.page - 1) * self.perpage
    local start_idx = idx_offset + 1
    local end_idx = math.min(#self.item_table, idx_offset + self.perpage)
    local missing_covers = {}
    self._attempted_cover_keys = self._attempted_cover_keys or {}

    for row = 1, self.perpage do
        local entry = self.item_table[idx_offset + row]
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
            local list_item = KomgaListItem:new{
                entry = entry,
                width = self.item_width,
                height = self.item_height,
                menu = self,
            }
            table.insert(self.item_group, list_item)
            self.layout[#self.layout + 1] = { list_item }
        else
            table.insert(self.item_group, VerticalSpan:new{ width = self.item_width, height = self.item_height })
        end
    end

    self:updatePageInfo(select_number)
    UIManager:setDirty(self.show_parent, function()
        local refresh_dimen = old_dimen and old_dimen:combine(self.dimen) or self.dimen
        return "ui", refresh_dimen
    end)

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

function KomgaListMenu:onMenuSelect(item)
    if item and item.callback then
        item.callback(item)
    end
end

function KomgaListMenu:onMenuHold(item)
    if item and item.hold_callback then
        item.hold_callback(item)
    end
end

return KomgaListMenu
