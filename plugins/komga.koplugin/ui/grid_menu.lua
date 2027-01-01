-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Cover Grid (3x2 by default on a 1072x1448 screen)
-- Covers fill the width of their cell (cropped, never deformed); titles use one fixed, crisp size and
-- end in "…" when they do not fit in two lines.

local Blitbuffer = require("ffi/blitbuffer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local CoverMenu = require("ui/cover_menu")
local Widgets = require("ui/widgets")

local scale = Widgets.scale
local TITLE_SIZE = 16
local TITLE_LINES = 2

local KomgaGridItem = InputContainer:extend{
    entry = nil,
    width = nil,
    height = nil,
    menu = nil,
}

function KomgaGridItem:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }

    local entry = self.entry
    local menu = self.menu
    local side = scale(7)
    local top = scale(8)
    local gap = scale(4)
    local face = Widgets.face(TITLE_SIZE)
    local title_h = Widgets.textHeight(face, TITLE_LINES)
    local inner_w = self.width - 2 * side

    local cover_h = math.min(math.floor(inner_w * 3 / 2), self.height - top - gap - title_h)
    cover_h = math.max(scale(40), cover_h)
    local cover_w = math.min(inner_w, math.floor(cover_h * 3 / 4))

    local key = entry.select_id or entry.cover_id
    local selected = menu.selected_ids and key and menu.selected_ids[key] == true
    local top_left
    if selected then
        top_left = Widgets.badge("✓", { inverted = true, font_size = 18 })
    elseif entry.subscribed then
        top_left = Widgets.badge(nil, { icon = "star.full" })
    end

    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        padding = 0,
        padding_top = top,
        padding_left = side,
        padding_right = side,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "center",
            VerticalSpan:new{ width = 0 },
            Widgets.Cover:new{
                path = entry.cover_path,
                title = entry.text or "",
                width = cover_w,
                height = cover_h,
                selected = selected,
                progress = entry.progress_ratio,
                top_left = top_left,
                top_right = entry.status_badge and Widgets.badge(entry.status_badge) or nil,
                bottom_left = entry.downloaded_badge and Widgets.badge(entry.downloaded_badge) or nil,
            },
            VerticalSpan:new{ width = gap },
            Widgets.clampedText(entry.text or "", face, inner_w, TITLE_LINES, { alignment = "center", bold = true }),
        },
    }
end

function KomgaGridItem:onTapSelect()
    self.menu:onMenuSelect(self.entry)
    return true
end

function KomgaGridItem:onHoldSelect()
    self.menu:onMenuHold(self.entry)
    return true
end

local renderer = {
    getLayout = function(menu, width, height)
        local rows, columns = menu.grid_rows or 2, menu.grid_columns or 3
        if width > height then
            -- Landscape: same rows, and as many columns as fit covers of that height (2:3 plus title).
            columns = math.max(columns, math.floor(width / (height / rows * 0.62)))
        end
        return rows, columns
    end,
    buildItem = function(menu, entry, width, height)
        return KomgaGridItem:new{ entry = entry, width = width, height = height, menu = menu }
    end,
}

local KomgaGridMenu = CoverMenu:extend{
    renderer = renderer,
    grid_columns = 3,
    grid_rows = 2,
}

return KomgaGridMenu
