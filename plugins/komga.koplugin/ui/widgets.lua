-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Shared Visual Building Blocks
-- Covers (crop-to-fill or bordered placeholder with the title), measured badges and tappable areas.
-- Used by the hub, the grid, the list and the queue so every screen looks the same.

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local IconWidget = require("ui/widget/iconwidget")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Widgets = {}

function Widgets.scale(n)
    return Device.screen:scaleBySize(n)
end

local scale = Widgets.scale

function Widgets.face(size)
    return Font:getFace("smallinfofont", size)
end

-- Height of `lines` lines of text in `face` (same rounding as TextBoxWidget's default line height).
function Widgets.textHeight(face, lines)
    return math.floor(1.3 * (face.size or 20) + 0.5) * lines
end

-- Text that never grows past `lines` lines: what does not fit ends in "…".
function Widgets.clampedText(text, face, width, lines, opts)
    opts = opts or {}
    return TextBoxWidget:new{
        text = text,
        face = face,
        width = math.max(1, width),
        height = Widgets.textHeight(face, lines),
        height_adjust = true,
        height_overflow_show_ellipsis = true,
        alignment = opts.alignment or "left",
        bold = opts.bold == true,
        fgcolor = opts.fgcolor or Blitbuffer.COLOR_BLACK,
        bgcolor = opts.bgcolor or Blitbuffer.COLOR_WHITE,
    }
end

-- Small label whose box is sized from the text actually drawn. opts: { icon, inverted, font_size }
function Widgets.badge(text, opts)
    opts = opts or {}
    local fg = opts.inverted and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    local bg = opts.inverted and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    local label
    if opts.icon then
        label = IconWidget:new{ icon = opts.icon, width = scale(15), height = scale(15), alpha = false }
    else
        label = TextWidget:new{
            text = tostring(text),
            face = Widgets.face(opts.font_size or 13),
            bold = true,
            fgcolor = fg,
            padding = 0,
        }
    end
    local size = label:getSize()
    local h = size.h + 2 * scale(2)
    local w = math.max(h, size.w + 2 * scale(5))
    return FrameContainer:new{
        bordersize = math.max(1, scale(1)),
        color = Blitbuffer.COLOR_BLACK,
        padding = 0,
        margin = 0,
        radius = scale(3),
        background = bg,
        CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            label,
        },
    }
end

-- Wrap any widget so a tap (or long press) on it runs a callback.
local TapArea = InputContainer:extend{
    callback = nil,
    hold_callback = nil,
}

function TapArea:init()
    local size = self[1]:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = size.w, h = size.h }
    self.ges_events = {
        TapArea = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldArea = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function TapArea:onTapArea()
    if not self.callback then return false end
    self.callback()
    return true
end

function TapArea:onHoldArea()
    local cb = self.hold_callback or self.callback
    if not cb then return false end
    cb()
    return true
end

function Widgets.tapArea(widget, callback, hold_callback)
    return TapArea:new{ widget, callback = callback, hold_callback = hold_callback }
end

-- Manga cover of an exact size. Without a picture it is a bordered card with the title.
-- Overlays: top_left / top_right / bottom_left (widgets), progress (0..1), selected.
local Cover = WidgetContainer:extend{
    path = nil,
    title = "",
    width = 0,
    height = 0,
    selected = false,
    progress = nil,
    top_left = nil,
    top_right = nil,
    bottom_left = nil,
}

function Cover:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    if self.path then
        local ok, image = pcall(ImageWidget.new, ImageWidget, {
            file = self.path,
            width = self.width,
            height = self.height,
            scale_factor = 0,
            crop_to_fit = true,
            -- The file can be replaced when the server updates a cover: never reuse an old decoded copy.
            file_do_cache = false,
        })
        if ok and image and pcall(image.getSize, image) then
            self[1] = image
        end
    end
    if not self[1] then
        local face = Widgets.face(self.width < scale(80) and 11 or 15)
        local pad = scale(self.width < scale(80) and 3 or 8)
        local lines = math.max(1, math.min(6, math.floor((self.height - 2 * pad) / Widgets.textHeight(face, 1))))
        self[1] = CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self.height },
            Widgets.clampedText(self.title, face, self.width - 2 * pad, lines, {
                alignment = "center",
                bold = true,
            }),
        }
        self.is_placeholder = true
    end
end

function Cover:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function Cover:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local w, h = self.width, self.height
    if self.is_placeholder then
        bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    end
    self[1]:paintTo(bb, x, y)

    local border = self.selected and math.max(3, scale(4)) or math.max(1, scale(1))
    if self.progress and self.progress > 0 then
        local bar_h = scale(6)
        local bar_y = y + h - border - bar_h
        bb:paintRect(x, bar_y - border, w, border, Blitbuffer.COLOR_BLACK)
        bb:paintRect(x, bar_y, w, bar_h, Blitbuffer.COLOR_WHITE)
        bb:paintRect(x, bar_y, math.floor(w * math.min(1, self.progress) + 0.5), bar_h, Blitbuffer.COLOR_BLACK)
    end
    bb:paintBorder(x, y, w, h, border, Blitbuffer.COLOR_BLACK, 0)

    local margin = scale(5)
    if self.top_left then
        self.top_left:paintTo(bb, x + margin, y + margin)
    end
    if self.top_right then
        self.top_right:paintTo(bb, x + w - margin - self.top_right:getSize().w, y + margin)
    end
    if self.bottom_left then
        local lift = self.progress and self.progress > 0 and (scale(6) + border) or 0
        self.bottom_left:paintTo(bb, x + margin, y + h - margin - lift - self.bottom_left:getSize().h)
    end
end

function Cover:free()
    for __, w in ipairs({ self.top_left or false, self.top_right or false, self.bottom_left or false }) do
        if w and w.free then w:free() end
    end
    if self[1] and self[1].free then self[1]:free() end
end

Widgets.Cover = Cover

return Widgets
