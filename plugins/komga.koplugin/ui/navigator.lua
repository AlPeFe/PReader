-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Single-Widget Navigation Stack
-- Library -> series -> chapters all live in ONE full screen menu. Going back (footer arrow, Back key,
-- swipe down) returns to the previous view with its page and filter, and rebuilds its entries so
-- read/downloaded marks are up to date. The close button leaves the whole stack.
--
-- A view is a table:
--   title         string or function
--   subtitle      function -> string or nil
--   entries       function -> list of menu entries (before the text filter)
--   on_menu       function(nav): the menu button
--   on_search     function(text): "Search Komga" (nil = not offered)
--   filter_label  function -> string or nil: extra filter shown in the chip ("Unread only")
--   clear_filter  function: called when the chip is tapped
--   empty_text    string or function
--   layout        "cover" (grid or list, as the reader prefers) | "plain" (short rows, no covers)
--   renderer      custom renderer (queue)
--   selected_ids  table [id] = true while selecting
--   extra_widget  function(nav, width) -> widget under the title
--   on_leave      function: the view was closed

local Device = require("device")
local UIManager = require("ui/uimanager")

local L10n = require("common/l10n")
local _ = L10n.t
local CoverMenu = require("ui/cover_menu")
local GridMenu = require("ui/grid_menu")
local KomgaTitleBar = require("ui/title_bar")
local ListMenu = require("ui/list_menu")
local SearchDialog = require("ui/search_dialog")
local TextFilter = require("common/textfilter")

local Navigator = {}
Navigator.__index = Navigator

local function value(v, ...)
    if type(v) == "function" then return v(...) end
    return v
end

-- Push `view` on the plugin's navigator, opening it when needed.
function Navigator.open(plugin, view)
    local nav = plugin.navigator
    if not nav or nav.closed then
        nav = setmetatable({ plugin = plugin, stack = {}, closed = false, visits = 0 }, Navigator)
        plugin.navigator = nav
    end
    nav:push(view)
    return nav
end

-- Close the navigator of `plugin`, if any.
function Navigator.closeFor(plugin)
    if plugin.navigator then plugin.navigator:close() end
end

function Navigator:top()
    return self.stack[#self.stack]
end

function Navigator:isTop(view)
    return not self.closed and self:top() == view
end

function Navigator:_createMenu()
    local nav = self
    local settings = self.plugin.settings
    self.title_bar = KomgaTitleBar:new{
        width = Device.screen:getWidth(),
        title = "",
        left_callback = function() nav:onMenuButton() end,
        search_callback = function() nav:onSearchButton() end,
        close_callback = function() nav:close() end,
    }
    self.menu = CoverMenu:new{
        renderer = GridMenu.renderer,
        custom_title_bar = self.title_bar,
        item_table = {},
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        grid_columns = settings:get("grid_columns", 3),
        grid_rows = settings:get("grid_rows", 2),
        list_rows = settings:get("list_rows", 6),
        cover_cache = self.plugin.cover_cache,
        never_update_covers = settings:get("never_update_covers", false),
        on_page_changed = function(entries, __first, __last, attempted)
            return nav:fetchCovers(entries, attempted)
        end,
        onReturn = function() nav:back() end,
        onClose = function() nav:back() return true end,
        onLeftButtonTap = function() nav:onMenuButton() return true end,
        onScreenResize = function() nav:recreate() return false end,
        is_enable_shortcut = false,
    }
    self.title_bar.show_parent = self.menu
end

-- One cover at a time, on a short leash: false tells the menu to stop asking for now.
function Navigator:fetchCovers(entries, attempted)
    local plugin = self.plugin
    if not plugin.client or not plugin.cover_cache then return false end
    if not plugin.settings:get("cache_covers", true) or not plugin:isConnected() then return false end
    local client = plugin.client.quick and plugin.client:quick() or plugin.client
    local fetched = 0
    for __, entry in ipairs(entries) do
        if plugin.cover_cache:fetchOneForEntry(client, entry, attempted, {
            never_update = plugin.settings:get("never_update_covers", false),
        }) then
            fetched = fetched + 1
        end
    end
    return fetched
end

function Navigator:push(view)
    local current = self:top()
    if current and self.menu then current.page = self.menu.page end
    self.stack[#self.stack + 1] = view
    view.page = view.page or 1
    self:_showTop(self.menu == nil)
end

function Navigator:_showTop(create)
    local view = self:top()
    if create then self:_createMenu() end
    -- A new token per visit lets covers that failed last time be asked for again.
    self.visits = self.visits + 1
    self.menu._view_token = self.visits
    self.menu.page = view.page or 1
    self:refresh(false)
    if create then UIManager:show(self.menu) end
end

-- Rebuild the entries of the current view. The page is kept unless `reset_page` (new filter/order).
function Navigator:refresh(reset_page)
    if self.closed then return end
    local view = self:top()
    local menu = self.menu
    menu.paths = self.stack
    menu.selected_ids = view.selected_ids
    menu.filter_text = view.filter_text
    menu.empty_text = nil
    menu.plain_rows = view.layout == "plain"
    menu.renderer = view.renderer
        or (view.layout == "plain" and ListMenu.renderer)
        or (self.plugin.settings:get("view_mode", "grid") == "grid" and GridMenu.renderer or ListMenu.renderer)

    local all_items = view.entries()
    local visible = TextFilter.apply(all_items, view.filter_text)
    view.visible = visible

    local filtering = TextFilter.isActive(view.filter_text)
    local label = view.filter_label and view.filter_label() or nil
    local chip
    if filtering or label then
        local parts = {}
        if label then parts[#parts + 1] = label end
        if filtering then parts[#parts + 1] = "«" .. TextFilter.trim(view.filter_text) .. "»" end
        chip = L10n.f("Filter: %1 · %2 of %3", table.concat(parts, " · "), #visible,
            view.total and view.total() or #all_items)
        menu.empty_text = _("Nothing matches this filter.\nTap the bar above to clear it.")
    else
        menu.empty_text = value(view.empty_text) or _("Nothing here yet.")
    end

    self.title_bar:update{
        title = value(view.title) or "",
        subtitle = value(view.subtitle),
        chip_text = chip,
        chip_callback = function() self:clearFilters() end,
        extra_widget = view.extra_widget and view.extra_widget(self, self.title_bar.width) or false,
    }
    menu:setItems(all_items, reset_page)
    view.page = menu.page
end

-- Switch grid <-> list for every cover view, staying on the first entry that was visible.
function Navigator:toggleLayout()
    local settings = self.plugin.settings
    local menu = self.menu
    local first = (menu.page - 1) * menu.perpage * menu.columns + 1
    local to_list = settings:get("view_mode", "grid") == "grid"
    settings:set("view_mode", to_list and "list" or "grid")
    settings:save()
    menu.renderer = to_list and ListMenu.renderer or GridMenu.renderer
    menu:_updateGeometry()
    menu.page = menu:getPageNumber(first)
    self:refresh(false)
end

function Navigator:layoutButton()
    return {
        text = self.plugin.settings:get("view_mode", "grid") == "grid" and _("Show as list") or _("Show as covers"),
        callback = function() self:toggleLayout() end,
    }
end

function Navigator:setFilter(text)
    self:top().filter_text = TextFilter.isActive(text) and text or nil
    self:refresh(true)
end

function Navigator:clearFilters()
    local view = self:top()
    view.filter_text = nil
    if view.clear_filter then view.clear_filter() end
    self:refresh(true)
end

function Navigator:onMenuButton()
    local view = self:top()
    if view.on_menu then view.on_menu(self) end
end

function Navigator:onSearchButton()
    local view = self:top()
    SearchDialog.show{
        title = L10n.f("Search in %1", value(view.title) or ""),
        text = view.filter_text,
        on_filter = function(text) self:setFilter(text) end,
        on_remote = self.plugin.client and view.on_search or nil,
        on_clear = function()
            if view.filter_text then self:setFilter(nil) end
        end,
    }
end

function Navigator:back()
    if #self.stack <= 1 then
        self:close()
        return
    end
    local left = table.remove(self.stack)
    if left.on_leave then left.on_leave() end
    self:_showTop(false)
end

-- The screen was rotated: same stack, new widget.
function Navigator:recreate()
    if self.closed then return end
    local old = self.menu
    self:_showTop(true)
    UIManager:close(old)
end

function Navigator:close()
    if self.closed then return end
    self.closed = true
    for i = #self.stack, 1, -1 do
        local view = self.stack[i]
        if view.on_leave then view.on_leave() end
    end
    if self.menu then UIManager:close(self.menu) end
    local plugin = self.plugin
    if plugin.navigator == self then plugin.navigator = nil end
    if plugin.hub and plugin.hub.refresh then plugin.hub:refresh() end
end

return Navigator
