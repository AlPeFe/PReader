-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Home Screen
--   [menu] Komga                           [search] [x]
--   [cover] Continue reading: title, chapter, progress (one tap resumes)
--   Tiles: explore / to read / this device
-- Everything is drawn from the local cache first; the server is asked afterwards, in later UI ticks
-- and with short timeouts, and only then is the card redrawn.

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local ProgressWidget = require("ui/widget/progresswidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local L10n = require("common/l10n")
local _ = L10n.t
local ChapterPicker = require("ui/chapter_picker")
local KomgaTitleBar = require("ui/title_bar")
local Navigator = require("ui/navigator")
local ReaderBridge = require("domain/reader_bridge")
local SearchDialog = require("ui/search_dialog")
local SettingsMenu = require("ui/settings_menu")
local Widgets = require("ui/widgets")

local scale = Widgets.scale

-- Ask the server for reading suggestions at most this often (seconds).
local REFRESH_EVERY = 300

local Hub = InputContainer:extend{
    plugin = nil,
    browser = nil,
    covers_fullscreen = true,
}

function Hub:init()
    self.width = Device.screen:getWidth()
    self.height = Device.screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back } },
            ShowSettings = { { "Menu" } },
        }
    end
    self:_build()
end

-- What to read next, from the cache only. A chapter that needs the server is offered as well when
-- nothing is downloaded: tapping it turns the Wi-Fi on.
function Hub:_findContinue()
    local plugin = self.plugin
    local bridge = plugin.reader_bridge
    local connected = plugin.client ~= nil and plugin:isConnected()
    local ok, cand = pcall(bridge.resolveContinueReading, bridge, connected, { cache_only = true })
    if ok and not cand and plugin.client and not connected then
        ok, cand = pcall(bridge.resolveContinueReading, bridge, true, { cache_only = true })
    end
    return ok and cand or nil
end

function Hub:_card(content, height, callback, hold_callback)
    local border = math.max(1, scale(2))
    local width = self.width - 2 * self.side
    local card = FrameContainer:new{
        bordersize = border,
        radius = scale(6),
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        LeftContainer:new{
            dimen = Geom:new{ w = width - 2 * border, h = height - 2 * border },
            content,
        },
    }
    return Widgets.tapArea(card, callback, hold_callback)
end

function Hub:_buildContinueCard(cand, height)
    local hero = ReaderBridge.formatContinueReadingHero(cand)
    local book = cand.book
    local pad = scale(12)
    local cover_h = height - 2 * pad
    local cover_w = math.floor(cover_h * 2 / 3)
    local cover_path
    if self.plugin.cover_cache then
        cover_path = self.plugin.cover_cache:getCoverPath("book", book.id)
            or (book.seriesId and book.seriesId ~= "" and self.plugin.cover_cache:getCoverPath("series", book.seriesId))
            or nil
    end
    local text_w = self.width - 2 * self.side - cover_w - 3 * pad - 2 * scale(2)
    local texts = VerticalGroup:new{
        align = "left",
        TextWidget:new{ text = hero.heading, face = Widgets.face(15), max_width = text_w, padding = 0 },
        VerticalSpan:new{ width = scale(4) },
        Widgets.clampedText(hero.series_title, Widgets.face(22), text_w, 2, { bold = true }),
        VerticalSpan:new{ width = scale(2) },
        Widgets.clampedText(hero.chapter_line, Widgets.face(17), text_w, 1),
        VerticalSpan:new{ width = scale(8) },
    }
    if hero.progress then
        texts[#texts + 1] = ProgressWidget:new{
            width = text_w,
            height = scale(10),
            percentage = hero.progress,
            margin_h = 0,
            margin_v = 0,
            radius = 0,
            fillcolor = Blitbuffer.COLOR_BLACK,
        }
        texts[#texts + 1] = VerticalSpan:new{ width = scale(5) }
    end
    texts[#texts + 1] = TextWidget:new{ text = hero.badge, face = Widgets.face(15), max_width = text_w, padding = 0 }

    local row = HorizontalGroup:new{
        align = "center",
        HorizontalSpan:new{ width = pad },
        Widgets.Cover:new{
            path = cover_path,
            title = hero.series_title,
            width = cover_w,
            height = cover_h,
        },
        HorizontalSpan:new{ width = pad },
        texts,
    }
    return self:_card(row, height,
        function() self:_resume(cand) end,
        function() self:_showContinueActions(cand) end)
end

function Hub:_buildNoticeCard(title, text, height, callback)
    local pad = scale(16)
    local text_w = self.width - 2 * self.side - 2 * pad - 2 * scale(2)
    return self:_card(HorizontalGroup:new{
        HorizontalSpan:new{ width = pad },
        VerticalGroup:new{
            align = "left",
            Widgets.clampedText(title, Widgets.face(22), text_w, 1, { bold = true }),
            VerticalSpan:new{ width = scale(6) },
            Widgets.clampedText(text, Widgets.face(17), text_w, 3),
        },
    }, height, callback)
end

function Hub:_resume(cand)
    if cand.local_path then
        self.plugin:openBookFile(cand.local_path)
    else
        self.plugin:openStreamReader(cand.book, {
            series = cand.series,
            on_close = function() self:refresh() end,
        })
    end
end

function Hub:_showContinueActions(cand)
    ChapterPicker.showBookActions(self.plugin, cand.book, {
        all_books = cand.book.seriesId and self.plugin.cache:getBooksInSeries(cand.book.seriesId) or nil,
        refresh = function() self:refresh() end,
    })
end

function Hub:_buildTile(tile, width, height)
    local border = math.max(1, scale(1))
    local pad = scale(12)
    local text_w = width - 2 * border - 2 * pad
    -- A label that is slightly too long gets a smaller font before it gets an ellipsis.
    local label = TextWidget:new{ text = tile.text, face = Widgets.face(18), bold = true, padding = 0 }
    if label:getSize().w > text_w then
        label:free()
        label = TextWidget:new{ text = tile.text, face = Widgets.face(15), bold = true, max_width = text_w, padding = 0 }
    end
    local texts = VerticalGroup:new{ align = "left", label }
    if tile.detail and height >= scale(48) then
        texts[#texts + 1] = TextWidget:new{ text = tile.detail, face = Widgets.face(14), max_width = text_w, padding = 0 }
    end
    return Widgets.tapArea(FrameContainer:new{
        bordersize = border,
        radius = scale(5),
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            HorizontalSpan:new{ width = pad },
            LeftContainer:new{ dimen = Geom:new{ w = width - 2 * border - pad, h = height - 2 * border }, texts },
        },
    }, tile.callback, tile.hold_callback)
end

function Hub:_sections()
    local plugin, browser = self.plugin, self.browser
    local cache = plugin.cache
    local queue = plugin.queue:getStats()
    local subscribed = #cache:getSubscribedSeriesIds()
    local downloaded = 0
    for __ in pairs(cache:getDownloadedCounts()) do downloaded = downloaded + 1 end
    local unsynced = cache:dirtyProgressCount()

    local queue_detail
    if plugin.queue.running then
        queue_detail = _("Downloading")
    elseif queue.failed > 0 then
        queue_detail = L10n.f("Failed: %1", queue.failed)
    elseif queue.active > 0 then
        queue_detail = plugin.queue.paused and _("Paused") or _("Waiting")
    else
        queue_detail = _("Empty")
    end

    local device = {
        { text = L10n.f("Download queue (%1)", queue.active), detail = queue_detail,
            callback = function() plugin:showQueueDialog() end },
        { text = _("Sync subscriptions"), detail = _("Download new chapters"),
            callback = function() plugin:syncSubscriptions({ on_update = function() self:refresh() end }) end },
    }
    if unsynced > 0 then
        device[#device + 1] = { text = _("Upload progress"), detail = L10n.f("Pending: %1", unsynced),
            callback = function() plugin:uploadPendingProgress(function() self:refresh() end) end }
    end
    device[#device + 1] = { text = _("Settings"), detail = _("Server, downloads, reading"),
        callback = function() self:onShowSettings() end }

    return {
        { title = _("Explore"), tiles = {
            { text = _("All series"), callback = function() browser.showAllSeries(plugin) end },
            { text = _("Libraries"), callback = function() browser.showLibraries(plugin) end },
            { text = _("Collections"), callback = function() browser.showCollections(plugin) end },
            { text = _("Read lists"), callback = function() browser.showReadLists(plugin) end },
            { text = _("Recently added"), callback = function() browser.showRecentlyAdded(plugin) end },
            { text = _("One-shots"), callback = function() browser.showOneShots(plugin) end },
        } },
        { title = _("To read"), tiles = {
            { text = _("Up next"), callback = function() browser.showOnDeck(plugin) end },
            { text = _("In progress"), callback = function() browser.showInProgress(plugin) end },
            { text = _("Downloaded (offline)"), detail = L10n.f("Series: %1", downloaded),
                callback = function() browser.showOfflineLibrary(plugin) end },
            { text = _("Subscriptions"), detail = L10n.f("Series: %1", subscribed),
                callback = function() browser.showSubscribedSeries(plugin) end },
        } },
        { title = _("This device"), tiles = device },
    }
end

function Hub:_build()
    self.side = scale(14)
    local gap = scale(8)
    local landscape = self.width > self.height
    local columns = landscape and 3 or 2
    local profile = self.plugin.settings:getActiveProfileName()

    self.title_bar = KomgaTitleBar:new{
        width = self.width,
        title = "Komga",
        subtitle = profile ~= "" and profile or nil,
        show_parent = self,
        left_callback = function() self:onShowSettings() end,
        search_callback = function() self:showSearch() end,
        close_callback = function() self:onClose() end,
    }

    local sections = self:_sections()
    local rows, heading_h = 0, scale(28)
    for __, section in ipairs(sections) do
        section.rows = math.ceil(#section.tiles / columns)
        rows = rows + section.rows
    end

    self.candidate = self:_findContinue()
    local available = self.height - self.title_bar:getHeight() - 2 * gap - #sections * heading_h
    local has_card = self.candidate ~= nil or self.plugin.client == nil
    local card_h = 0
    if has_card then
        card_h = self.candidate and scale(landscape and 142 or 180) or scale(120)
        available = available - card_h
    end
    -- Tiles share the height that is left, so the whole screen fits without paging.
    local tile_h = math.floor(available / rows) - gap
    tile_h = math.max(scale(32), math.min(scale(62), tile_h))
    local tile_w = math.floor((self.width - 2 * self.side - (columns - 1) * gap) / columns)

    local column = VerticalGroup:new{ align = "left", self.title_bar, VerticalSpan:new{ width = gap } }
    local function indented(widget)
        column[#column + 1] = HorizontalGroup:new{ HorizontalSpan:new{ width = self.side }, widget }
    end

    if self.plugin.client == nil then
        indented(self:_buildNoticeCard(_("Connect your Komga server"),
            _("Tap here to enter its address and your API key. Downloaded chapters can be read without it."),
            card_h, function() self:showServerSetup() end))
    elseif self.candidate then
        indented(self:_buildContinueCard(self.candidate, card_h))
    end

    for __, section in ipairs(sections) do
        indented(LeftContainer:new{
            dimen = Geom:new{ w = self.width - 2 * self.side, h = heading_h },
            TextWidget:new{ text = section.title, face = Widgets.face(15), padding = 0 },
        })
        for row = 1, section.rows do
            local group = HorizontalGroup:new{}
            for col = 1, columns do
                local tile = section.tiles[(row - 1) * columns + col]
                if tile then
                    if col > 1 then group[#group + 1] = HorizontalSpan:new{ width = gap } end
                    group[#group + 1] = self:_buildTile(tile, tile_w, tile_h)
                end
            end
            indented(group)
            column[#column + 1] = VerticalSpan:new{ width = gap }
        end
    end

    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        bordersize = 0,
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        column,
    }
end

-- Rebuild from the cache and repaint. Never touches the network.
function Hub:refresh()
    if self.closed then return end
    local old = self[1]
    self:_build()
    if old and old.free then old:free() end
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

-- Runs after the first paint: suggestions, then the cover, each in its own tick.
function Hub:_scheduleServerRefresh()
    local plugin = self.plugin
    local function cover()
        self._refresh_task = nil
        if self.closed or not self:_canUseServer() then return end
        local book = self.candidate and self.candidate.book
        if not book or plugin.cover_cache:getCoverPath("book", book.id) then return end
        local entry = { cover_type = "book", cover_id = book.id, last_modified = book.lastModified or "" }
        self._cover_attempts = self._cover_attempts or {}
        if self._cover_attempts[book.id] then return end
        self._cover_attempts[book.id] = true
        if plugin.cover_cache:fetchOneForEntry(plugin.client:quick(), entry, {}) then
            self:refresh()
        end
    end
    local function suggestions()
        self._refresh_task = nil
        if self.closed or not self:_canUseServer() then return end
        local now = os.time()
        if now - (plugin.last_suggestions_at or 0) >= REFRESH_EVERY then
            plugin.last_suggestions_at = now
            if plugin.reader_bridge:refreshContinueReading(plugin.client:quick()) then
                self:refresh()
            end
        end
        self._refresh_task = cover
        UIManager:scheduleIn(0.2, cover)
    end
    self._refresh_task = suggestions
    UIManager:scheduleIn(0.6, suggestions)
end

function Hub:_canUseServer()
    return self.plugin.client ~= nil and self.plugin:isConnected()
end

function Hub:onShow()
    UIManager:setDirty(self, function() return "full", self.dimen end)
    self:_scheduleServerRefresh()
    return true
end

function Hub:showSearch()
    local plugin = self.plugin
    SearchDialog.show{
        title = _("Search series"),
        prefer_remote = true,
        on_filter = function(text) self.browser.filterKnownSeries(plugin, text) end,
        on_remote = plugin.client and function(text) self.browser.searchSeries(plugin, text) end or nil,
    }
end

function Hub:showServerSetup()
    SettingsMenu.showServerSetup(self.plugin, function()
        self.plugin.last_suggestions_at = nil
        self:refresh()
        self:_scheduleServerRefresh()
    end)
end

function Hub:onShowSettings()
    SettingsMenu.show(self.plugin, function() self:refresh() end)
    return true
end

function Hub:onScreenResize()
    if self.closed then return false end
    self.width = Device.screen:getWidth()
    self.height = Device.screen:getHeight()
    self.dimen.w, self.dimen.h = self.width, self.height
    self:refresh()
    return false
end

function Hub:onClose()
    UIManager:close(self)
    return true
end

function Hub:onCloseWidget()
    self.closed = true
    if self._refresh_task then
        UIManager:unschedule(self._refresh_task)
        self._refresh_task = nil
    end
    if self.plugin.hub == self then self.plugin.hub = nil end
    UIManager:setDirty(nil, "full")
end

function Hub.closeFor(plugin)
    if plugin.hub then UIManager:close(plugin.hub) end
end

function Hub.show(plugin, browser)
    Navigator.closeFor(plugin)
    Hub.closeFor(plugin)
    local hub = Hub:new{ plugin = plugin, browser = browser }
    plugin.hub = hub
    UIManager:show(hub)
    return hub
end

return Hub
