-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Unified Color Cover Grid & List Menu
-- Tuned for Kobo Clara Colour (1072x1448 Kaleido 3, 512MB RAM):
--   - Covers fill their box and are cropped to it, never letterboxed, and never at the top (the title)
--   - Pages paint at once with title placeholders; missing covers are then extracted one per tick,
--     and that job is cancelled when the page changes or the menu closes
--   - Top banner slot (filter tabs, or the Continue Reading button) and a search button in the title bar

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconButton = require("ui/widget/iconbutton")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local ProgressWidget = require("ui/widget/progresswidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Components = require("lib_ui/components")
local L10n = require("lib_common/l10n")
local ComicInfo = require("lib_domain/comicinfo")

local _ = L10n.t
local Screen = Device.screen

-- Cover boxes stay close to a book page (2:3), however short a filter or a header leaves the rows
local MIN_COVER_RATIO, MAX_COVER_RATIO = 0.62, 0.68
local GRID_TITLE_SIZE = 16
-- Delays (s): first cover after a page is painted, between covers, and while something covers the menu
local COVER_FIRST_DELAY, COVER_NEXT_DELAY, COVER_PAUSED_DELAY = 0.15, 0.05, 0.6

local GRID = {
    padding = Screen:scaleBySize(7),
    cover_text_gap = Screen:scaleBySize(4),
    title_lines = 2,
    badge_margin = Screen:scaleBySize(5),
}

local LIST = {
    padding_v = Screen:scaleBySize(6),
    padding_h = Screen:scaleBySize(14),
    cover_text_gap = Screen:scaleBySize(14),
    delimiter_h = math.max(1, Screen:scaleBySize(1)),
}

local function gridTitleHeight()
    return math.ceil(Screen:scaleBySize(GRID_TITLE_SIZE) * 1.32) * GRID.title_lines
end

--------------------------------------------------------------------------------
-- Cover loading
--------------------------------------------------------------------------------
-- Scale factor that fills w x h, cropping what sticks out.
local function fillScale(path, w, h)
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local img_w, img_h = ComicInfo.imageDimensions(fh:read(65536) or "")
    fh:close()
    if not img_w or img_w <= 0 or img_h <= 0 then return nil end
    -- One spare pixel, so rounding never leaves a white line
    return math.max((w + 1) / img_w, (h + 1) / img_h)
end

-- Returns a rendered ImageWidget, or nil when the file is missing or damaged.
local function loadCover(path, w, h)
    local scale = fillScale(path, w, h)
    if not scale then return nil end
    local ok, img = pcall(function()
        local widget = ImageWidget:new{
            file = path,
            -- Covers must not go through ImageWidget's 8 MB cache: they evict every icon, and one
            -- that does not fit takes the application down
            file_do_cache = false,
            width = w,
            height = h,
            scale_factor = scale,
            center_y_ratio = 0, -- too tall: cut the bottom, the title is at the top
        }
        widget:getSize() -- decodes now, so a bad image fails here and not while painting
        return widget
    end)
    return ok and img or nil
end

--------------------------------------------------------------------------------
-- Cover box: image or title placeholder, border, progress bar and badges
--------------------------------------------------------------------------------
local CoverBox = WidgetContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    compact = false, -- list rows: no badges, no bar
}

function CoverBox:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.border = math.max(1, Screen:scaleBySize(1))
    if not self.compact then
        local entry = self.entry
        self.format_badge = entry.format_badge and Components.badge(entry.format_badge)
        self.count_badge = entry.count_badge and Components.badge(entry.count_badge)
        self.status_badge = entry.status_badge and Components.badge(entry.status_badge, true)
    end
    self:_buildContent()
end

function CoverBox:_buildContent()
    local entry = self.entry
    local w, h = self.width - 2 * self.border, self.height - 2 * self.border
    if entry.cover_path then
        self[1] = loadCover(entry.cover_path, w, h)
        self.has_image = self[1] ~= nil
        if self[1] then return end
        entry.cover_path = nil
    end
    self.has_image = false
    local text_w = math.floor(w * 0.84)
    self[1] = CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        self.compact and TextWidget:new{
            text = entry.placeholder or entry.format_badge or "",
            face = Font:getFace("cfont", 12),
            bold = true,
            max_width = text_w,
        } or TextBoxWidget:new{
            text = entry.title or entry.text or _("Untitled"),
            face = Font:getFace("cfont", 18),
            bold = true,
            width = text_w,
            height = math.floor(h * 0.5),
            height_adjust = true,
            height_overflow_show_ellipsis = true,
            alignment = "center",
        },
    }
end

-- Swap the placeholder for the cover once it is available.
function CoverBox:reload()
    if self[1] and self[1].free then self[1]:free() end
    self:_buildContent()
end

function CoverBox:getSize()
    return self.dimen
end

function CoverBox:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local w, h, border = self.width, self.height, self.border
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    self[1]:paintTo(bb, x + border, y + border)
    bb:paintBorder(x, y, w, h, border, Blitbuffer.COLOR_BLACK, 0)
    if self.compact then return end

    local bar_h = 0
    local ratio = math.min(1, tonumber(self.entry.progress_ratio) or 0)
    if ratio > 0 and not self.status_badge then
        bar_h = Screen:scaleBySize(8)
        local inner_w = w - 2 * border
        local bar_y = y + h - border - bar_h
        bb:paintRect(x + border, bar_y, inner_w, bar_h, Blitbuffer.COLOR_WHITE)
        bb:paintRect(x + border, bar_y, inner_w, border, Blitbuffer.COLOR_BLACK)
        bb:paintRect(x + border, bar_y, math.max(border, math.floor(inner_w * ratio + 0.5)), bar_h, Blitbuffer.COLOR_BLACK)
    end

    local m = GRID.badge_margin
    if self.format_badge then
        self.format_badge:paintTo(bb, x + m, y + m)
    end
    if self.count_badge then
        self.count_badge:paintTo(bb, x + w - self.count_badge:getSize().w - m, y + m)
    end
    if self.status_badge then
        local size = self.status_badge:getSize()
        self.status_badge:paintTo(bb, x + w - size.w - m, y + h - size.h - m)
    end
end

function CoverBox:free()
    for __, widget in ipairs({ self[1] or false, self.format_badge or false,
                               self.count_badge or false, self.status_badge or false }) do
        if widget and widget.free then widget:free() end
    end
end

--------------------------------------------------------------------------------
-- Tappable entries
--------------------------------------------------------------------------------
local LibraryItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
    cover = nil, -- CoverBox
}

function LibraryItem:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
    local entry = self.entry
    -- Cheap lookup only: thumbnails already on disk. Extraction is left to the menu's cover job.
    if entry.peek_cover and not entry.cover_path and not entry.no_cover then
        local ok, path, pending = pcall(entry.peek_cover)
        entry.cover_path = ok and path or nil
        entry.cover_pending = ok and not path and pending or false
    end
    self:build(entry)
end

function LibraryItem:onTapSelect()
    self.menu:onMenuSelect(self.entry)
    return true
end

function LibraryItem:onHoldSelect()
    self.menu:onMenuHold(self.entry)
    return true
end

local LibraryGridItem = LibraryItem:extend{}

function LibraryGridItem:build(entry)
    local text_w = self.width - 2 * GRID.padding
    local title_h = gridTitleHeight()
    local cover_w = text_w
    local cover_h = self.height - 2 * GRID.padding - GRID.cover_text_gap - title_h
    if cover_w > cover_h * MAX_COVER_RATIO then
        cover_w = math.floor(cover_h * MAX_COVER_RATIO)
    elseif cover_w < cover_h * MIN_COVER_RATIO then
        cover_h = math.floor(cover_w / MIN_COVER_RATIO)
    end
    self.cover = CoverBox:new{ entry = entry, width = cover_w, height = cover_h }

    self[1] = CenterContainer:new{
        dimen = self.dimen:copy(),
        VerticalGroup:new{
            align = "center",
            self.cover,
            VerticalSpan:new{ width = GRID.cover_text_gap },
            TopContainer:new{
                dimen = Geom:new{ w = text_w, h = title_h },
                TextBoxWidget:new{
                    text = entry.title or entry.text or _("Untitled"),
                    face = Font:getFace("cfont", GRID_TITLE_SIZE),
                    width = text_w,
                    height = title_h,
                    height_adjust = true,
                    height_overflow_show_ellipsis = true,
                    alignment = "center",
                    bold = true,
                },
            },
        },
    }
end

local LibraryListItem = LibraryItem:extend{}

function LibraryListItem:build(entry)
    local inner_h = self.height - 2 * LIST.padding_v - LIST.delimiter_h
    local row = { align = "center", HorizontalSpan:new{ width = LIST.padding_h } }
    local text_w = self.width - 2 * LIST.padding_h
    if not entry.no_cover then
        local cover_w = math.floor(inner_h * 0.68)
        self.cover = CoverBox:new{ entry = entry, width = cover_w, height = inner_h, compact = true }
        row[#row + 1] = self.cover
        row[#row + 1] = HorizontalSpan:new{ width = LIST.cover_text_gap }
        text_w = text_w - cover_w - LIST.cover_text_gap
    end

    local text_col = {
        align = "left",
        TextWidget:new{
            text = entry.title or entry.text or _("Untitled"),
            face = Font:getFace("cfont", 20),
            bold = true,
            max_width = text_w,
        },
    }
    if entry.subtitle and entry.subtitle ~= "" then
        text_col[#text_col + 1] = VerticalSpan:new{ width = Screen:scaleBySize(2) }
        text_col[#text_col + 1] = TextWidget:new{
            text = entry.subtitle,
            face = Font:getFace("cfont", 16),
            max_width = text_w,
        }
    end
    local ratio = tonumber(entry.progress_ratio) or 0
    if ratio > 0 and ratio < 1 then
        text_col[#text_col + 1] = VerticalSpan:new{ width = Screen:scaleBySize(6) }
        text_col[#text_col + 1] = ProgressWidget:new{
            width = math.min(text_w, Screen:scaleBySize(240)),
            height = Screen:scaleBySize(9),
            percentage = ratio,
            margin_h = 0,
            margin_v = 0,
            radius = 0,
            bordersize = math.max(1, Screen:scaleBySize(1)),
            bgcolor = Blitbuffer.COLOR_WHITE,
            fillcolor = Blitbuffer.COLOR_BLACK,
        }
    end
    row[#row + 1] = VerticalGroup:new(text_col)

    self[1] = VerticalGroup:new{
        align = "left",
        LeftContainer:new{
            dimen = Geom:new{ w = self.width, h = self.height - LIST.delimiter_h },
            HorizontalGroup:new(row),
        },
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = LIST.delimiter_h },
            background = Blitbuffer.COLOR_GRAY,
        },
    }
end

--------------------------------------------------------------------------------
-- Unified LibraryGridMenu (supports Grid + List + Top Banner)
--------------------------------------------------------------------------------
-- Entries: title, subtitle, format_badge, count_badge, status_badge, progress_ratio, no_cover,
--   peek_cover() -> path | nil, pending      cached covers only, called while painting
--   resolve_cover() -> path | nil            may extract, called from the cover job
--   callback(entry), hold_callback(entry)
local LibraryGridMenu = Menu:extend{
    view_mode = "grid", -- "grid" | "list"
    columns = 3,
    grid_rows = 2,
    list_rows = 7,
    start_page = nil,
    top_banner_builder = nil,
    empty_state = nil,     -- function() -> { text = , buttons = { { text, callback } } }
    on_search = nil,       -- adds a search button to the title bar
    on_covers_done = nil,  -- after the last missing cover of a page
    on_closed = nil,
    dithered = true,       -- full refreshes use the color waveform (Kaleido 3)
    is_borderless = true,
    is_popout = false,
    covers_fullscreen = true,
}

function LibraryGridMenu:init()
    self:_cancelCoverJob()
    if self.item_group then self.item_group:free() end -- init() runs again after a screen rotation
    self.start_page = self.start_page or self.page
    self.width, self.height = Screen:getWidth(), Screen:getHeight()
    if not self.no_title then self.custom_title_bar = self:_buildTitleBar() end
    if self.start_page and self.start_page > 1 and #self.item_table > 0 then
        self.item_table.current = math.min(#self.item_table, (self.start_page - 1) * self:_itemsPerPage() + 1)
    end
    self.start_page = nil
    Menu.init(self)
    self.item_table.current = nil
end

function LibraryGridMenu:_buildTitleBar()
    local bar = TitleBar:new{
        width = self.width,
        fullscreen = "true",
        align = "center",
        title = self.title or "",
        -- With this option TitleBar rebuilds itself on setTitle(), which would drop the search button
        title_shrink_font_to_fit = not self.on_search,
        subtitle = self.subtitle,
        left_icon = self.title_bar_left_icon,
        left_icon_tap_callback = function() self:onLeftButtonTap() end,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }
    if self.on_search and bar.right_button then
        -- The close button has a wide padding on its left, to be easier to hit. Give that room to search.
        local close = bar.right_button
        close.padding_left = close.padding_right
        close:update()
        local search = IconButton:new{
            icon = "appbar.search",
            width = close.width,
            height = close.height,
            padding = close.padding,
            padding_left = Screen:scaleBySize(14),
            padding_right = Screen:scaleBySize(14),
            padding_bottom = close.padding_bottom,
            callback = self.on_search,
            show_parent = self,
        }
        search.overlap_offset = { self.width - close:getSize().w - search:getSize().w, 0 }
        table.insert(bar, search)
        self.search_button = search
    end
    return bar
end

function LibraryGridMenu:_columnCount()
    return self.view_mode == "grid" and self.columns or 1
end

function LibraryGridMenu:_rowCount()
    return self.view_mode == "grid" and self.grid_rows or self.list_rows
end

function LibraryGridMenu:_itemsPerPage()
    return self:_rowCount() * self:_columnCount()
end

function LibraryGridMenu:_recalculateDimen()
    local available_height = self.inner_dimen.h
    if not self.no_title and self.title_bar then
        available_height = available_height - self.title_bar:getSize().h
    end
    if self.page_info then
        available_height = available_height - self.page_info:getSize().h
    end
    if self._active_banner then self._active_banner:free() end
    self._active_banner = self.top_banner_builder and self.top_banner_builder(self.inner_dimen.w) or nil
    if self._active_banner then
        available_height = available_height - self._active_banner:getSize().h
    end

    self.perpage = self:_rowCount()
    self.available_height = available_height
    self.item_width = self.inner_dimen.w
    self.item_height = math.max(40, math.floor(available_height / self.perpage))
    self.item_dimen = Geom:new{ x = 0, y = 0, w = self.item_width, h = self.item_height }
    self.page_num = math.max(1, math.ceil(#self.item_table / self:_itemsPerPage()))
    self.page = math.max(1, math.min(self.page, self.page_num))
end

function LibraryGridMenu:getPageNumber(item_number)
    return math.max(1, math.ceil((tonumber(item_number) or 1) / self:_itemsPerPage()))
end

function LibraryGridMenu:_buildEmptyState()
    local state = self.empty_state and self.empty_state() or {}
    local width = math.floor(self.item_width * 0.8)
    local group = VerticalGroup:new{
        align = "center",
        TextBoxWidget:new{
            text = state.text or _("There is nothing in this section yet."),
            face = Font:getFace("cfont", 20),
            width = width,
            alignment = "center",
        },
    }
    for __, spec in ipairs(state.buttons or {}) do
        table.insert(group, VerticalSpan:new{ width = Screen:scaleBySize(14) })
        table.insert(group, Button:new{
            text = spec.text,
            width = math.floor(width * 0.8),
            padding = Screen:scaleBySize(10),
            bordersize = Screen:scaleBySize(2),
            radius = 0,
            show_parent = self.show_parent,
            callback = spec.callback,
        })
    end
    return CenterContainer:new{
        dimen = Geom:new{ w = self.item_width, h = math.max(80, self.available_height) },
        group,
    }
end

function LibraryGridMenu:updateItems(select_number)
    self:_cancelCoverJob()
    local old_dimen = self.dimen and self.dimen:copy()
    self.layout = {}
    self.item_group:clear()
    self.page_info:resetLayout()
    self.return_button:resetLayout()
    self.content_group:resetLayout()
    self:_recalculateDimen()

    if self._active_banner then
        table.insert(self.item_group, self._active_banner)
    end

    local tiles = {}
    if #self.item_table == 0 then
        table.insert(self.item_group, self:_buildEmptyState())
    else
        local cols = self:_columnCount()
        local ItemClass = self.view_mode == "grid" and LibraryGridItem or LibraryListItem
        local col_w = math.floor(self.item_width / cols)
        local offset = (self.page - 1) * self:_itemsPerPage()
        for row = 1, self.perpage do
            local row_group, row_layout = { align = "top" }, {}
            for col = 1, cols do
                local entry = self.item_table[offset + (row - 1) * cols + col]
                if entry then
                    local tile = ItemClass:new{
                        entry = entry, width = col_w, height = self.item_height, menu = self,
                    }
                    row_group[#row_group + 1] = tile
                    row_layout[#row_layout + 1] = tile
                    tiles[#tiles + 1] = tile
                else
                    row_group[#row_group + 1] = HorizontalSpan:new{ width = col_w }
                end
            end
            if #row_layout == 0 then break end
            table.insert(self.item_group, HorizontalGroup:new(row_group))
            self.layout[#self.layout + 1] = row_layout
        end
    end

    self:updatePageInfo(select_number)
    self.page_info:resetLayout() -- it was measured above with the previous text
    UIManager:setDirty(self.show_parent, function()
        return "ui", old_dimen and old_dimen:combine(self.dimen) or self.dimen, self.dithered
    end)
    self:_startCoverJob(tiles)
end

--------------------------------------------------------------------------------
-- Cover job: one extraction per tick, so taps and page turns are always handled in between
--------------------------------------------------------------------------------
function LibraryGridMenu:_cancelCoverJob()
    if self._cover_step then
        UIManager:unschedule(self._cover_step)
        self._cover_step = nil
        if self.on_covers_done then self.on_covers_done() end
    end
end

function LibraryGridMenu:_startCoverJob(tiles)
    local queue = {}
    for __, tile in ipairs(tiles) do
        if tile.cover and tile.entry.cover_pending and tile.entry.resolve_cover then
            queue[#queue + 1] = tile
        end
    end
    if #queue == 0 then return end

    local pos = 1
    local function step()
        if self._cover_step ~= step then return end
        -- Do not compete with a dialog, the keyboard or the series view on top of this menu
        if UIManager.getTopmostVisibleWidget and UIManager:getTopmostVisibleWidget() ~= self then
            UIManager:scheduleIn(COVER_PAUSED_DELAY, step)
            return
        end
        local tile = queue[pos]
        pos = pos + 1
        tile.entry.cover_pending = false
        local ok, path = pcall(tile.entry.resolve_cover)
        if ok and path then
            tile.entry.cover_path = path
            tile.cover:reload()
            UIManager:setDirty(self.show_parent, function()
                return "ui", tile.cover.dimen, self.dithered
            end)
        end
        if queue[pos] then
            UIManager:scheduleIn(COVER_NEXT_DELAY, step)
        else
            self:_cancelCoverJob()
        end
    end
    self._cover_step = step
    UIManager:scheduleIn(COVER_FIRST_DELAY, step)
end

function LibraryGridMenu:onMenuSelect(item)
    if item and item.callback then
        item.callback(item)
    end
    return true
end

function LibraryGridMenu:onMenuHold(item)
    if item and item.hold_callback then
        item.hold_callback(item)
    end
    return true
end

function LibraryGridMenu:onCloseWidget()
    self:_cancelCoverJob()
    self.item_group:free()
    if self.on_closed then self.on_closed() end
    Menu.onCloseWidget(self)
end

return LibraryGridMenu
