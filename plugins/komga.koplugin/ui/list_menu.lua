-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Cover List
-- One row per entry: thumbnail, title, plain-language details and a reading progress bar.

local Blitbuffer = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local CoverMenu = require("ui/cover_menu")
local Widgets = require("ui/widgets")

local scale = Widgets.scale

local KomgaListItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
}

function KomgaListItem:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }

    local entry = self.entry
    local menu = self.menu
    local side = scale(14)
    local gap = scale(12)
    local line_h = math.max(1, scale(1))
    local row_h = self.height - line_h
    local key = entry.select_id or entry.cover_id
    local selected = menu.selected_ids and key and menu.selected_ids[key] == true

    local row = HorizontalGroup:new{ align = "center", HorizontalSpan:new{ width = side } }
    local text_w = self.width - 2 * side

    if entry.cover_id and entry.cover_type then
        local cover_h = row_h - 2 * scale(5)
        local cover_w = math.floor(cover_h * 2 / 3)
        row[#row + 1] = Widgets.Cover:new{
            path = entry.cover_path,
            title = entry.text or "",
            width = cover_w,
            height = cover_h,
            selected = selected,
            top_left = selected and Widgets.badge("✓", { inverted = true, font_size = 16 }) or nil,
        }
        row[#row + 1] = HorizontalSpan:new{ width = gap }
        text_w = text_w - cover_w - gap
    end

    local tail = HorizontalGroup:new{ align = "center" }
    if entry.subscribed then
        tail[#tail + 1] = IconWidget:new{ icon = "star.full", width = scale(20), height = scale(20) }
    end
    if entry.status_badge then
        if #tail > 0 then tail[#tail + 1] = HorizontalSpan:new{ width = scale(6) } end
        tail[#tail + 1] = Widgets.badge(entry.status_badge, { font_size = 14 })
    end
    local tail_w = #tail > 0 and (tail:getSize().w + gap) or 0
    text_w = text_w - tail_w

    local texts = VerticalGroup:new{
        align = "left",
        Widgets.clampedText(entry.text or "", Widgets.face(19), text_w, entry.cover_id and 2 or 1, { bold = true }),
    }
    if entry.subtitle and entry.subtitle ~= "" then
        texts[#texts + 1] = VerticalSpan:new{ width = scale(2) }
        texts[#texts + 1] = Widgets.clampedText(entry.subtitle, Widgets.face(15), text_w, 1)
    end
    if entry.progress_ratio and entry.progress_ratio > 0 then
        texts[#texts + 1] = VerticalSpan:new{ width = scale(5) }
        texts[#texts + 1] = ProgressWidget:new{
            width = math.min(text_w, scale(260)),
            height = scale(9),
            percentage = math.min(1, entry.progress_ratio),
            margin_h = 0,
            margin_v = 0,
            radius = 0,
            fillcolor = Blitbuffer.COLOR_BLACK,
        }
    end

    row[#row + 1] = LeftContainer:new{ dimen = Geom:new{ w = text_w, h = row_h }, texts }
    if #tail > 0 then
        row[#row + 1] = HorizontalSpan:new{ width = gap }
        row[#row + 1] = tail
    end

    self[1] = VerticalGroup:new{
        align = "left",
        LeftContainer:new{ dimen = Geom:new{ w = self.width, h = row_h }, row },
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = line_h },
            background = Blitbuffer.COLOR_GRAY,
        },
    }
end

function KomgaListItem:onTapSelect()
    self.menu:onMenuSelect(self.entry)
    return true
end

function KomgaListItem:onHoldSelect()
    self.menu:onMenuHold(self.entry)
    return true
end

local renderer = {
    getLayout = function(menu, width, height)
        if menu.plain_rows then
            return math.max(1, math.floor(height / scale(62))), 1
        end
        local rows = menu.list_rows or 6
        if width > height then rows = math.max(1, math.floor(rows * height / width)) end
        return rows, 1
    end,
    buildItem = function(menu, entry, width, height)
        return KomgaListItem:new{ entry = entry, width = width, height = height, menu = menu }
    end,
}

local KomgaListMenu = CoverMenu:extend{
    renderer = renderer,
    list_rows = 6,
    plain_rows = false, -- short rows for entries without covers (libraries)
}

return KomgaListMenu
