-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Paged Menu Base (grid, list and queue share it)
-- The renderer decides how many rows/columns fit and draws one entry; this class owns paging, the
-- live text filter, empty states and the background loading of covers (ONE per UI tick, so a slow
-- server never blocks taps).

local CenterContainer = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local Menu = require("ui/widget/menu")
local TextFilter = require("common/textfilter")
local UIManager = require("ui/uimanager")
local VerticalSpan = require("ui/widget/verticalspan")
local Widgets = require("ui/widgets")

-- After this many covers in a row fail (server gone), stop asking until the page is visited again.
local MAX_CONSECUTIVE_FAILURES = 2

local CoverMenu = Menu:extend{
    renderer = nil,            -- { getLayout(menu, width, height) -> rows, columns ; buildItem(menu, entry, w, h) }
    cover_cache = nil,
    selected_ids = nil,
    select_mode = false,
    never_update_covers = false,
    on_page_changed = nil,     -- function({ entry }, index, index, attempted) -> covers fetched
    empty_text = nil,
    all_items = nil,           -- every entry of the view, before the text filter
    filter_text = nil,
}

-- Replace the entries. The text filter is applied here, so it survives rebuilds, page turns,
-- selection and grid/list switches. `reset_page` goes back to page 1; otherwise the page is kept.
function CoverMenu:setItems(all_items, reset_page)
    self.all_items = all_items
    local visible = TextFilter.apply(all_items, self.filter_text)
    if reset_page then self._cover_visit = nil end
    self:switchItemTable(nil, visible, reset_page and 1 or -1)
end

function CoverMenu:_updateGeometry()
    local width = self.inner_dimen.w
    local height = self.inner_dimen.h
    if self.title_bar and not self.no_title then
        height = height - (self.title_bar.getHeight and self.title_bar:getHeight() or self.title_bar.dimen.h)
    end
    if self.page_info then
        height = height - math.max(self.page_info:getSize().h,
            self.page_return_arrow and self.page_return_arrow:getSize().h or 0)
    end
    local rows, columns = self.renderer.getLayout(self, width, height)
    self.perpage = math.max(1, rows)
    self.columns = math.max(1, columns)
    self.available_height = height
    self.item_width = math.floor(width / self.columns)
    self.item_height = math.floor(height / self.perpage)
    self.item_dimen = Geom:new{ x = 0, y = 0, w = self.item_width, h = self.item_height }
end

function CoverMenu:_recalculateDimen()
    self:_updateGeometry()
    self.page_num = math.max(1, math.ceil(#self.item_table / (self.perpage * self.columns)))
    self.page = math.max(1, math.min(self.page or 1, self.page_num))
end

function CoverMenu:getPageNumber(item_number)
    local per_page = math.max(1, (self.perpage or self.grid_rows or 1) * (self.columns or 1))
    return math.max(1, math.ceil((tonumber(item_number) or 1) / per_page))
end

function CoverMenu:_buildItem(entry)
    return self.renderer.buildItem(self, entry, self.item_width, self.item_height)
end

function CoverMenu:updateItems(select_number)
    local old_dimen = self.dimen and self.dimen:copy()
    self.layout = {}
    self.item_group:clear()
    if self.page_info then self.page_info:resetLayout() end
    if self.return_button then self.return_button:resetLayout() end
    if self.content_group then self.content_group:resetLayout() end
    self:_recalculateDimen()

    self:_beginCoverVisit()
    local missing = {}
    local has_covers = false

    if #self.item_table == 0 then
        table.insert(self.item_group, CenterContainer:new{
            dimen = Geom:new{ w = self.inner_dimen.w, h = self.available_height },
            Widgets.clampedText(self.empty_text or "", Widgets.face(20),
                math.floor(self.inner_dimen.w * 0.8), 8, { alignment = "center" }),
        })
    else
        local first = (self.page - 1) * self.perpage * self.columns
        for row = 1, self.perpage do
            local group = HorizontalGroup:new{ align = "top" }
            local layout_row = {}
            for col = 1, self.columns do
                local index = first + (row - 1) * self.columns + col
                local entry = self.item_table[index]
                if entry then
                    entry.idx = index
                    if entry.cover_id and entry.cover_type then
                        has_covers = true
                        if self:_resolveCover(entry) then
                            missing[#missing + 1] = { entry = entry, index = index, group = group, position = col, layout_row = layout_row }
                        end
                    end
                    local item = self:_buildItem(entry)
                    group[#group + 1] = item
                    layout_row[#layout_row + 1] = item
                elseif col > 1 then
                    group[#group + 1] = HorizontalSpan:new{ width = self.item_width }
                end
            end
            if #layout_row == 0 then
                table.insert(self.item_group, VerticalSpan:new{ width = self.item_height })
            else
                table.insert(self.item_group, group)
                self.layout[#self.layout + 1] = layout_row
            end
        end
    end

    if self.show_parent then self.show_parent.dithered = has_covers or nil end
    self:updatePageInfo(select_number)
    if self.mergeTitleBarIntoLayout then self:mergeTitleBarIntoLayout() end
    UIManager:setDirty(self.show_parent, function()
        local region = old_dimen and old_dimen:combine(self.dimen) or self.dimen
        return "ui", region, has_covers
    end)

    self:_scheduleCoverFetch(missing)
end

-- A "visit" is one page of one view. Covers that failed for a passing reason (Wi-Fi hiccup, busy
-- server) are asked for again on the next visit; covers the server does not have (404) are not.
function CoverMenu:_beginCoverVisit()
    self._attempted_cover_keys = self._attempted_cover_keys or {}
    local visit = tostring(self._view_token or "") .. "#" .. tostring(self.page)
    if self._cover_visit ~= visit then
        self._cover_visit = visit
        for key, state in pairs(self._attempted_cover_keys) do
            if state == "failed" then self._attempted_cover_keys[key] = nil end
        end
    end
end

-- Fill `entry.cover_path` from disk. Returns true when the cover still has to be fetched.
function CoverMenu:_resolveCover(entry)
    local cache = self.cover_cache
    if not cache then return false end
    entry.cover_path = cache:getCoverPath(entry.cover_type, entry.cover_id)
    if self._attempted_cover_keys[cache.entryKey(entry)] then return false end
    if not entry.cover_path then return true end
    return not self.never_update_covers
        and not cache:isFresh(entry.cover_type, entry.cover_id, entry.last_modified)
end

function CoverMenu:_cancelCoverFetch()
    if self._cover_fetch_task then
        UIManager:unschedule(self._cover_fetch_task)
        self._cover_fetch_task = nil
    end
end

function CoverMenu:_scheduleCoverFetch(missing)
    self:_cancelCoverFetch()
    if #missing == 0 or type(self.on_page_changed) ~= "function" or self._closed then return end
    local visit = self._cover_visit
    local position, failures = 0, 0

    local function step()
        self._cover_fetch_task = nil
        if self._closed or self._cover_visit ~= visit then return end
        position = position + 1
        local slot = missing[position]
        if not slot then return end
        local ok, fetched = pcall(self.on_page_changed, { slot.entry }, slot.index, slot.index, self._attempted_cover_keys)
        if not ok or fetched == false then return end
        if (tonumber(fetched) or 0) > 0 then
            failures = 0
            self:_replaceItem(slot)
        else
            failures = failures + 1
        end
        if position < #missing and failures < MAX_CONSECUTIVE_FAILURES then
            self._cover_fetch_task = step
            UIManager:scheduleIn(0.02, step)
        end
    end
    self._cover_fetch_task = step
    UIManager:scheduleIn(0.1, step)
end

-- Redraw a single tile once its cover has arrived instead of rebuilding the whole page.
function CoverMenu:_replaceItem(slot)
    local old = slot.group[slot.position]
    local item = self:_buildItem(slot.entry)
    slot.group[slot.position] = item
    slot.group:resetLayout()
    for i, w in ipairs(slot.layout_row) do
        if w == old then slot.layout_row[i] = item end
    end
    local region = old and old.dimen
    if old and old.free then old:free() end
    UIManager:setDirty(self.show_parent, function()
        return "ui", region or self.dimen, true
    end)
end

function CoverMenu:onCloseWidget()
    self._closed = true
    self:_cancelCoverFetch()
    if self.cover_cache and self.cover_cache.flushIndex then
        pcall(self.cover_cache.flushIndex, self.cover_cache)
    end
    if Menu.onCloseWidget then Menu.onCloseWidget(self) end
end

function CoverMenu:onMenuSelect(item)
    if item and item.callback then item.callback(item) end
    return true
end

function CoverMenu:onMenuHold(item)
    if item and item.hold_callback then item.hold_callback(item) end
    return true
end

return CoverMenu
