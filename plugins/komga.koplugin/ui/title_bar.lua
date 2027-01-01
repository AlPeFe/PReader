-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Title Bar with Search Button, Subtitle and Filter Chip
--   [menu]  Title                 [search] [close]
--           subtitle
--   ( Filter: «text» · 3 of 124                x )
-- Implements what ui/widget/menu needs from a `custom_title_bar`.

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconButton = require("ui/widget/iconbutton")
local IconWidget = require("ui/widget/iconwidget")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local TextWidget = require("ui/widget/textwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Widgets = require("ui/widgets")

local scale = Widgets.scale

local KomgaTitleBar = WidgetContainer:extend{
    width = nil,
    title = "",
    subtitle = nil,
    left_icon = "appbar.menu",
    left_callback = nil,
    search_callback = nil,
    close_callback = nil,
    chip_text = nil,
    chip_callback = nil,
    extra_widget = nil, -- shown under the title (e.g. the queue's buttons)
    show_parent = nil,
}

function KomgaTitleBar:_iconButton(icon, callback)
    return IconButton:new{
        icon = icon,
        width = scale(28),
        height = scale(28),
        padding = scale(9),
        callback = callback,
        allow_flash = false,
        show_parent = self.show_parent,
    }
end

function KomgaTitleBar:init()
    self.width = self.width or Device.screen:getWidth()
    self:_build()
end

function KomgaTitleBar:_build()
    local buttons = {}
    local row = HorizontalGroup:new{ align = "center" }

    if self.left_callback then
        self.left_button = self:_iconButton(self.left_icon, function() self.left_callback() end)
        row[#row + 1] = self.left_button
        buttons[#buttons + 1] = self.left_button
    else
        row[#row + 1] = HorizontalSpan:new{ width = scale(16) }
    end

    local right = HorizontalGroup:new{ align = "center" }
    if self.search_callback then
        self.search_button = self:_iconButton("appbar.search", function() self.search_callback() end)
        right[#right + 1] = self.search_button
        buttons[#buttons + 1] = self.search_button
    end
    if self.close_callback then
        self.close_button = self:_iconButton("close", function() self.close_callback() end)
        right[#right + 1] = self.close_button
        buttons[#buttons + 1] = self.close_button
    end

    local text_w = math.max(1, self.width - row:getSize().w - right:getSize().w)
    self.title_widget = TextWidget:new{
        text = self.title,
        face = Widgets.face(21),
        bold = true,
        max_width = text_w,
        padding = 0,
    }
    local texts = VerticalGroup:new{ align = "left", self.title_widget }
    if self.subtitle and self.subtitle ~= "" then
        self.subtitle_widget = TextWidget:new{
            text = self.subtitle,
            face = Widgets.face(14),
            max_width = text_w,
            padding = 0,
        }
        texts[#texts + 1] = self.subtitle_widget
    end
    local row_h = math.max(scale(48), texts:getSize().h + scale(6))
    row[#row + 1] = LeftContainer:new{ dimen = Geom:new{ w = text_w, h = row_h }, texts }
    row[#row + 1] = right
    row:resetLayout() -- it was measured before the title was added

    local column = VerticalGroup:new{
        align = "left",
        row,
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = math.max(1, scale(1)) },
            background = Blitbuffer.COLOR_BLACK,
        },
    }
    if self.extra_widget then
        column[#column + 1] = self.extra_widget
    end
    if self.chip_text then
        column[#column + 1] = VerticalSpan:new{ width = scale(5) }
        column[#column + 1] = self:_buildChip()
        column[#column + 1] = VerticalSpan:new{ width = scale(2) }
    end

    self[1] = column
    self._buttons = buttons
    local size = column:getSize()
    if self.dimen then
        self.dimen.w, self.dimen.h = self.width, size.h
    else
        self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = size.h }
    end
end

function KomgaTitleBar:_buildChip()
    local side = scale(12)
    local icon_size = scale(16)
    local pad = scale(8)
    local inner_w = self.width - 2 * side - 2 * pad - 2 * math.max(1, scale(1))
    local label = TextWidget:new{
        text = self.chip_text,
        face = Widgets.face(15),
        max_width = inner_w - icon_size - pad,
        padding = 0,
    }
    local h = math.max(label:getSize().h, icon_size) + scale(4)
    local chip = FrameContainer:new{
        bordersize = math.max(1, scale(1)),
        radius = scale(5),
        margin = 0,
        padding = 0,
        padding_left = pad,
        padding_right = pad,
        background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            LeftContainer:new{ dimen = Geom:new{ w = inner_w - icon_size, h = h }, label },
            IconWidget:new{ icon = "close", width = icon_size, height = icon_size },
        },
    }
    self.chip_area = Widgets.tapArea(chip, function()
        if self.chip_callback then self.chip_callback() end
    end)
    return HorizontalGroup:new{ HorizontalSpan:new{ width = side }, self.chip_area }
end

-- Change any of title / subtitle / chip_text / chip_callback / extra_widget and rebuild.
function KomgaTitleBar:update(fields)
    if self[1] and self[1].free then self[1]:free() end
    self.subtitle, self.chip_text = nil, nil
    for k, v in pairs(fields) do self[k] = v end
    self.left_button, self.search_button, self.close_button = nil, nil, nil
    self.subtitle_widget, self.chip_area = nil, nil
    self:_build()
end

function KomgaTitleBar:getHeight()
    return self.dimen.h
end

function KomgaTitleBar:getSize()
    return Geom:new{ w = self.dimen.w, h = self.dimen.h }
end

function KomgaTitleBar:setTitle(title)
    self.title = title
    self.title_widget:setText(title)
end

function KomgaTitleBar:setSubTitle(subtitle)
    self.subtitle = subtitle
    if self.subtitle_widget then self.subtitle_widget:setText(subtitle) end
end

function KomgaTitleBar:generateHorizontalLayout()
    return #self._buttons > 0 and { self._buttons } or {}
end

function KomgaTitleBar:generateVerticalLayout()
    local layout = {}
    for i, b in ipairs(self._buttons) do layout[i] = { b } end
    return layout
end

return KomgaTitleBar
