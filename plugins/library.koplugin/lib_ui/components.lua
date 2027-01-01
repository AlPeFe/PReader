-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Shared UI Pieces (tab strip, filter chip, badges, card wording)

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")

local L10n = require("lib_common/l10n")

local _ = L10n.t
local T = L10n.template
local Screen = Device.screen

local Components = {}

Components.SEPARATOR = " • "

--------------------------------------------------------------------------------
-- Wording shared by the browser, the series view and the details dialogs
--------------------------------------------------------------------------------
function Components.percent(ratio)
    return math.floor((tonumber(ratio) or 0) * 100 + 0.5)
end

function Components.statusText(status)
    if status == "complete" then
        return _("Finished")
    elseif status == "reading" then
        return _("In progress")
    end
    return _("Not started")
end

-- "1 volume", "12 chapters"
function Components.seriesSize(card)
    local n = card.total_count or 0
    if card.all_volumes then
        return n == 1 and _("1 volume") or T("%1 volumes", n)
    end
    return n == 1 and _("1 chapter") or T("%1 chapters", n)
end

-- One line that never says the same thing twice.
function Components.seriesSummary(card)
    if card.status == "complete" then
        return Components.seriesSize(card) .. Components.SEPARATOR .. _("Finished")
    elseif card.status == "reading" then
        if (card.completed_count or 0) > 0 then
            return T("%1/%2 read", card.completed_count, card.total_count or 0)
        end
        return Components.seriesSize(card) .. Components.SEPARATOR .. _("In progress")
    end
    return Components.seriesSize(card)
end

function Components.bookSummary(card)
    local parts = { card.format_badge }
    if card.author and card.author ~= "" then parts[#parts + 1] = card.author end
    if card.status == "complete" then
        parts[#parts + 1] = _("Finished")
    elseif (card.progress_ratio or 0) > 0 then
        parts[#parts + 1] = T("%1% read", Components.percent(card.progress_ratio))
    end
    return table.concat(parts, Components.SEPARATOR)
end

--------------------------------------------------------------------------------
-- Tappable box: the base of tabs and chips
--------------------------------------------------------------------------------
local TapBox = InputContainer:extend{
    width = nil,
    height = nil,
    background = nil,
    bordersize = 0,
    callback = nil,
}

function TapBox:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapBox = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
    self[1] = FrameContainer:new{
        bordersize = self.bordersize,
        padding = 0,
        margin = 0,
        radius = 0,
        background = self.background or Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = self.width - 2 * self.bordersize, h = self.height - 2 * self.bordersize },
            self.content,
        },
    }
end

function TapBox:onTapBox()
    if self.callback then self.callback() end
    return true
end

-- Horizontal strip of tabs. The active one is solid black with white text: no grey fill, which
-- turns into dirty corners on E-Ink.
-- tabs: { { id, text } }
function Components.tabStrip(tabs, active_id, width, on_select)
    local gap = Screen:scaleBySize(4)
    local height = Screen:scaleBySize(34)
    local tab_w = math.floor((width - gap * (#tabs - 1)) / #tabs)
    local row = { align = "center" }
    for i, tab in ipairs(tabs) do
        local id = tab.id
        local active = id == active_id
        if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
        row[#row + 1] = TapBox:new{
            width = tab_w,
            height = height,
            bordersize = Screen:scaleBySize(1),
            background = active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
            callback = function()
                if not active then on_select(id) end
            end,
            content = TextWidget:new{
                text = tab.text,
                face = Font:getFace("cfont", 14),
                bold = true,
                fgcolor = active and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
                max_width = tab_w - Screen:scaleBySize(6),
            },
        }
    end
    return HorizontalGroup:new(row)
end

-- Active search filter, with a close icon. Tapping anywhere on it clears the filter.
function Components.filterChip(text, width, on_clear)
    local icon_size = Screen:scaleBySize(16)
    local pad = Screen:scaleBySize(12)
    local label = TextWidget:new{
        text = text,
        face = Font:getFace("cfont", 16),
        bold = true,
        max_width = width - icon_size - 3 * pad,
    }
    return TapBox:new{
        width = width,
        height = Screen:scaleBySize(38),
        bordersize = Screen:scaleBySize(2),
        callback = on_clear,
        content = HorizontalGroup:new{
            align = "center",
            label,
            HorizontalSpan:new{ width = pad },
            IconWidget:new{ icon = "close", width = icon_size, height = icon_size },
        },
    }
end

-- Small label painted over a cover, sized from the measured text.
function Components.badge(text, inverted)
    return FrameContainer:new{
        bordersize = math.max(1, Screen:scaleBySize(1)),
        margin = 0,
        radius = 0,
        padding = 0,
        padding_left = Screen:scaleBySize(5),
        padding_right = Screen:scaleBySize(5),
        padding_top = Screen:scaleBySize(1),
        padding_bottom = Screen:scaleBySize(1),
        background = inverted and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = tostring(text),
            face = Font:getFace("cfont", 12),
            bold = true,
            fgcolor = inverted and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
        },
    }
end

return Components
