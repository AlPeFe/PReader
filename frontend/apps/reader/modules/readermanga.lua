--[[--
ReaderManga: Kobo Clara Colour (Kaleido 3) Manga Mode & Display Engine UI Controller.

Provides:
- One-tap Manga Mode (RTL page turns, RTL-TB zoom direction, page view, fit-page,
  no slow Leptonica auto-trim, auto double-page spread split)
- Auto double-page spread split toggle & current-page full-spread override
- Smart Kaleido 3 Color/B&W mode, Anti-Rainbow Screentone filter,
  Color Page Saturation Boost, Smart Ghost-Busting Refresh, and 4x RAM B&W Compaction
- Dispatcher actions for gesture/tap bindings
--]]

local Device = require("device")
local Event = require("ui/event")
local InputContainer = require("ui/widget/container/inputcontainer")
local KaleidoManga = require("ui/kaleido_manga")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local ReaderManga = InputContainer:extend{
    manga_mode = false,
    webtoon_mode = false,
    _pre_webtoon_state = nil,
    _pre_manga_state = nil,
    _webtoon_override_set = false,
    DERAINBOW_MODES = { "off", "balanced", "strong" },
    DERAINBOW_LABELS = {
        off = "Off",
        balanced = "Balanced",
        strong = "Strong",
    },
    CONTRAST_PRESETS = { "off", "subtle", "crisp", "deep_ink" },
    CONTRAST_LABELS = {
        off = "Off",
        subtle = "Subtle",
        crisp = "Crisp",
        deep_ink = "Deep Ink",
    },
    SPREAD_MODES = { "split", "rotate" },
    SPREAD_MODE_LABELS = {
        split = "Split in Portrait",
        rotate = "Auto-rotate to Landscape",
    },
    SATURATION_PRESETS = { 1.0, 1.15, 1.28, 1.40, 1.55 },
}

function ReaderManga:init()
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function ReaderManga:onDispatcherRegisterActions()
    -- Require dispatcher lazily here (never at module top-level!) to avoid
    -- circular require loops during ReaderUI / FileManager startup.
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or not Dispatcher or not Dispatcher.registerAction then
        return
    end
    Dispatcher:registerAction("preader_toggle_manga_mode", {
        category = "none",
        event = "ToggleMangaMode",
        title = _("Toggle Manga Mode (Clara Colour)"),
        paging = true,
    })
    Dispatcher:registerAction("preader_toggle_spread_split", {
        category = "none",
        event = "ToggleSpreadSplit",
        title = _("Toggle auto-split double-page spreads"),
        paging = true,
    })
    Dispatcher:registerAction("preader_toggle_derainbow", {
        category = "none",
        event = "CycleDerainbowMode",
        title = _("Cycle Kaleido 3 anti-rainbow screentone filter"),
        paging = true,
    })
    Dispatcher:registerAction("preader_cycle_manga_contrast", {
        category = "none",
        event = "CycleMangaContrast",
        title = _("Cycle Manga Black/White LUT contrast"),
        paging = true,
    })
    Dispatcher:registerAction("preader_toggle_smart_margin_crop", {
        category = "none",
        event = "ToggleSmartMarginCrop",
        title = _("Toggle Fast FFI Smart Margin Auto-Crop"),
        paging = true,
    })
    Dispatcher:registerAction("preader_toggle_spread_mode", {
        category = "none",
        event = "ToggleSpreadMode",
        title = _("Toggle wide spread mode (Portrait split / Landscape auto-rotate)"),
        paging = true,
    })
    Dispatcher:registerAction("preader_toggle_webtoon_mode", {
        category = "none",
        event = "ToggleWebtoonMode",
        title = _("Toggle Webtoon Mode (Vertical Scroll)"),
        paging = true,
    })
end

function ReaderManga:onReadSettings(config)
    self.manga_mode = config:isTrue("manga_mode")
    self._pre_manga_state = config:readSetting("manga_prev_state")
    if config:has("webtoon_mode") then
        self.webtoon_mode = config:isTrue("webtoon_mode")
        self._webtoon_override_set = true
        self._pre_webtoon_state = config:readSetting("webtoon_prev_state")
    else
        self.webtoon_mode = false
        self._webtoon_override_set = false
        self._pre_webtoon_state = nil
    end
    local split_spreads
    if self.webtoon_mode then
        split_spreads = false
    elseif config:has("manga_split_spreads") then
        split_spreads = config:isTrue("manga_split_spreads")
    elseif self.manga_mode then
        split_spreads = true
    else
        split_spreads = G_reader_settings:isTrue("manga_split_spreads")
    end
    local spread_mode = config:readSetting("manga_spread_mode")
        or G_reader_settings:readSetting("manga_spread_mode")
        or "split"
    if not self.SPREAD_MODE_LABELS[spread_mode] then
        spread_mode = "split"
    end
    if self.ui.paging then
        self.ui.paging.manga_split_spreads = split_spreads
        self.ui.paging.manga_spread_mode = spread_mode
    end
end

function ReaderManga:onReaderReady()
    if self.webtoon_mode then
        if self.view and self.view.page_gap then
            if self._pre_webtoon_state and self._pre_webtoon_state.page_gap_height == nil then
                self._pre_webtoon_state.page_gap_height = self.view.page_gap.height
            end
            self.view.page_gap.height = 0
            -- The page states were already computed with the regular page gap, which would leave
            -- a strip of that height unpainted at the bottom of the screen.
            self.ui:handleEvent(Event:new("InitScrollPageStates"))
        end
        return
    end
    if self._webtoon_override_set then
        return
    end
    if not G_reader_settings:nilOrTrue("preader_auto_webtoon") then
        return
    end
    if not self.document or not self.document.info or not self.document.info.has_pages then
        return
    end
    if not self.document.getNativePageDimensions then
        return
    end
    local num_pages = tonumber(self.document.info.number_of_pages) or 0
    if num_pages <= 0 then
        return
    end
    local sample_count = math.min(num_pages, 8)
    local dims = {}
    for p = 1, sample_count do
        local ok, dim = pcall(self.document.getNativePageDimensions, self.document, p)
        if ok and dim and dim.w and dim.h then
            table.insert(dims, { w = dim.w, h = dim.h })
        end
    end
    if KaleidoManga.shouldAutoEnableWebtoon(dims) then
        self:setWebtoonMode(true, { auto_detected = true })
    end
end

function ReaderManga:onSaveSettings()
    if self.ui and self.ui.doc_settings then
        self.ui.doc_settings:saveSetting("manga_mode", self.manga_mode)
        if self._webtoon_override_set or self.webtoon_mode then
            self.ui.doc_settings:saveSetting("webtoon_mode", self.webtoon_mode)
        end
        if self._pre_webtoon_state then
            self.ui.doc_settings:saveSetting("webtoon_prev_state", self._pre_webtoon_state)
        else
            self.ui.doc_settings:delSetting("webtoon_prev_state")
        end
        if self._pre_manga_state then
            self.ui.doc_settings:saveSetting("manga_prev_state", self._pre_manga_state)
        else
            self.ui.doc_settings:delSetting("manga_prev_state")
        end
        if self.ui.paging then
            self.ui.doc_settings:saveSetting("manga_split_spreads", self.ui.paging.manga_split_spreads and true or false)
            self.ui.doc_settings:saveSetting("manga_spread_mode", self.ui.paging.manga_spread_mode or "split")
        end
    end
end

function ReaderManga:_invalidateAndRedraw()
    if self.document and self.document.resetTileCacheValidity then
        self.document:resetTileCacheValidity()
    end
    if self.view then
        self.view.state.drawn = false
        self.view._preader_last_meta = nil
    end
    self.ui:handleEvent(Event:new("RedrawCurrentPage"))
    UIManager:setDirty(self.view.dialog, "full")
end

function ReaderManga:setMangaMode(enabled)
    enabled = enabled and true or false
    local was_manga_mode = self.manga_mode
    self.manga_mode = enabled

    if enabled then
        -- Remember what to go back to. If Webtoon Mode suspended Manga Mode, we already know.
        local pre_webtoon = self.webtoon_mode and self._pre_webtoon_state
        if not was_manga_mode and not (pre_webtoon and pre_webtoon.manga_mode) then
            local split_spreads = self.ui.paging and self.ui.paging.manga_split_spreads
            if pre_webtoon then
                split_spreads = pre_webtoon.manga_split_spreads
            end
            self._pre_manga_state = { manga_split_spreads = split_spreads and true or false }
        end

        -- Exiting Webtoon Mode cleanly if it was active
        if self.webtoon_mode then
            if self.view and self.view.page_gap and self._pre_webtoon_state
                    and self._pre_webtoon_state.page_gap_height ~= nil then
                self.view.page_gap.height = self._pre_webtoon_state.page_gap_height
            end
            self.webtoon_mode = false
            self._pre_webtoon_state = nil
            self._webtoon_override_set = true
        end

        -- 1. RTL page turns (taps & swipes)
        self.ui:handleEvent(Event:new("ToggleReadingOrder", true))

        -- 2. RTL-TB zoom direction (0 = right-to-left, top-to-bottom)
        if self.document and self.document.configurable then
            self.document.configurable.zoom_direction = 0
            self.document.configurable.writing_direction = 1
            self.document.configurable.page_scroll = 0
            -- Avoid slow Leptonica auto-bbox trim on every manga page
            self.document.configurable.trim_page = 3
        end
        if self.ui.zooming then
            self.ui.zooming.zoom_bottom_to_top = false
            self.ui.zooming.zoom_direction_vertical = false
        end

        -- 3. Disable continuous scroll and switch to fit-page
        self.ui:handleEvent(Event:new("SetScrollMode", false))
        if self.ui.zooming then
            self.ui.zooming:setZoomMode("page", true)
        end

        -- 4. Enable auto double-page spread split
        if self.ui.paging and self.ui.paging.setMangaSplitSpreads then
            self.ui.paging:setMangaSplitSpreads(true)
        end

        -- Persist doc settings immediately
        if self.ui.doc_settings then
            self.ui.doc_settings:saveSetting("manga_mode", true)
            self.ui.doc_settings:saveSetting("webtoon_mode", false)
            self.ui.doc_settings:delSetting("webtoon_prev_state")
            self.ui.doc_settings:saveSetting("inverse_reading_order", true)
            self.ui.doc_settings:saveSetting("kopt_zoom_direction", 0)
            self.ui.doc_settings:saveSetting("kopt_page_scroll", 0)
            self.ui.doc_settings:saveSetting("zoom_mode", "page")
            self.ui.doc_settings:saveSetting("kopt_trim_page", 3)
            self.ui.doc_settings:saveSetting("manga_split_spreads", true)
            self.ui.doc_settings:saveSetting("manga_prev_state", self._pre_manga_state)
        end

        Notification:notify(_("Manga Mode enabled (RTL + Spread Split)."))
    else
        -- Restore standard LTR defaults
        self.ui:handleEvent(Event:new("ToggleReadingOrder", false))
        if self.document and self.document.configurable then
            self.document.configurable.zoom_direction = 7
            self.document.configurable.writing_direction = 0
        end
        if self.ui.zooming then
            self.ui.zooming.zoom_bottom_to_top = false
            self.ui.zooming.zoom_direction_vertical = false
        end
        local restore_split = self.ui.paging and self.ui.paging.manga_split_spreads
        if was_manga_mode then
            if self._pre_manga_state then
                restore_split = self._pre_manga_state.manga_split_spreads
            else
                restore_split = G_reader_settings:isTrue("manga_split_spreads")
            end
        end
        restore_split = restore_split and true or false
        self._pre_manga_state = nil
        if self.ui.paging and self.ui.paging.setMangaSplitSpreads then
            self.ui.paging:setMangaSplitSpreads(restore_split)
        end
        if self.ui.doc_settings then
            self.ui.doc_settings:saveSetting("manga_mode", false)
            self.ui.doc_settings:delSetting("manga_prev_state")
            self.ui.doc_settings:saveSetting("inverse_reading_order", false)
            self.ui.doc_settings:saveSetting("kopt_zoom_direction", 7)
            self.ui.doc_settings:saveSetting("manga_split_spreads", restore_split)
        end
        Notification:notify(_("Manga Mode disabled."))
    end
end

function ReaderManga:onToggleMangaMode(toggle)
    if toggle == nil then
        toggle = not self.manga_mode
    end
    self:setMangaMode(toggle)
    return true
end

function ReaderManga:setWebtoonMode(enabled, opts)
    enabled = enabled and true or false
    opts = opts or {}

    if enabled then
        if not self.webtoon_mode then
            self._pre_webtoon_state = {
                manga_mode = self.manga_mode and true or false,
                manga_split_spreads = (self.ui.paging and self.ui.paging.manga_split_spreads) and true or false,
                zoom_mode = (self.ui.zooming and self.ui.zooming.zoom_mode)
                    or (self.view and self.view.zoom_mode) or "page",
                page_scroll = (self.view and self.view.page_scroll) and true or false,
                inverse_reading_order = (self.view and self.view.inverse_reading_order) and true or false,
                trim_page = self.document and self.document.configurable and self.document.configurable.trim_page,
                page_gap_height = self.view and self.view.page_gap and self.view.page_gap.height or nil,
            }
        end

        self.webtoon_mode = true
        self.manga_mode = false
        if not opts.auto_detected then
            self._webtoon_override_set = true
        end

        -- Disable double-spread split while scrolling vertical strips
        if self.ui.paging and self.ui.paging.setMangaSplitSpreads then
            self.ui.paging:setMangaSplitSpreads(false)
        end

        -- Vertical strips have no right-to-left order, don't keep the tap zones of Manga Mode mirrored
        self.ui:handleEvent(Event:new("ToggleReadingOrder", false))

        -- Seamless strip-to-strip vertical flow (zero gray gap bar)
        if self.view and self.view.page_gap then
            self.view.page_gap.height = 0
        end

        if self.document and self.document.configurable then
            self.document.configurable.page_scroll = 1
            self.document.configurable.trim_page = 3
        end

        -- Set fit-width BEFORE enabling scroll mode to avoid paged-mode warning popup
        if self.ui.zooming and self.ui.zooming.setZoomMode then
            self.ui.zooming:setZoomMode("pagewidth", true)
        end
        self.ui:handleEvent(Event:new("SetScrollMode", true))

        -- Ensure Kaleido 3 color saturation boost stays >= default (1.28x) on color strips
        local cur_sat = G_reader_settings:readSetting("preader_kaleido_saturation_boost")
        if cur_sat == nil then
            G_reader_settings:saveSetting("preader_kaleido_saturation_boost", KaleidoManga.DEFAULT_SATURATION_BOOST)
        end

        if self.ui.doc_settings then
            self.ui.doc_settings:saveSetting("webtoon_mode", true)
            self.ui.doc_settings:saveSetting("webtoon_prev_state", self._pre_webtoon_state)
            self.ui.doc_settings:saveSetting("inverse_reading_order", false)
            self.ui.doc_settings:saveSetting("manga_mode", false)
            self.ui.doc_settings:saveSetting("manga_split_spreads", false)
            self.ui.doc_settings:saveSetting("kopt_page_scroll", 1)
            self.ui.doc_settings:saveSetting("zoom_mode", "pagewidth")
            self.ui.doc_settings:saveSetting("kopt_trim_page", 3)
        end

        if not opts.silent then
            Notification:notify(opts.auto_detected
                and _("Webtoon Mode auto-enabled (Vertical Scroll).")
                or _("Webtoon Mode enabled (Vertical Scroll)."))
        end
    else
        local prev = self._pre_webtoon_state
        self.webtoon_mode = false
        self._pre_webtoon_state = nil
        self._webtoon_override_set = true

        local restore_manga = prev and prev.manga_mode and true or false
        local restore_split
        if prev and prev.manga_split_spreads ~= nil then
            restore_split = prev.manga_split_spreads and true or false
        else
            restore_split = G_reader_settings:isTrue("manga_split_spreads")
        end
        local restore_scroll = prev and prev.page_scroll and true or false
        local restore_zoom = (prev and prev.zoom_mode) or "page"
        local restore_trim = (prev and prev.trim_page ~= nil) and prev.trim_page or 3

        -- States saved by older versions don't have it, but Manga Mode always implies it
        local restore_rtl = restore_manga
        if prev and prev.inverse_reading_order ~= nil then
            restore_rtl = prev.inverse_reading_order
        end

        self.manga_mode = restore_manga
        self.ui:handleEvent(Event:new("ToggleReadingOrder", restore_rtl))

        if self.view and self.view.page_gap and prev and prev.page_gap_height ~= nil then
            self.view.page_gap.height = prev.page_gap_height
        end

        if self.document and self.document.configurable then
            self.document.configurable.page_scroll = restore_scroll and 1 or 0
            self.document.configurable.trim_page = restore_trim
        end

        self.ui:handleEvent(Event:new("SetScrollMode", restore_scroll))
        if self.ui.zooming and self.ui.zooming.setZoomMode then
            self.ui.zooming:setZoomMode(restore_zoom, true)
        end
        if self.ui.paging and self.ui.paging.setMangaSplitSpreads then
            self.ui.paging:setMangaSplitSpreads(restore_split)
        end

        if self.ui.doc_settings then
            self.ui.doc_settings:saveSetting("webtoon_mode", false)
            self.ui.doc_settings:delSetting("webtoon_prev_state")
            self.ui.doc_settings:saveSetting("inverse_reading_order", restore_rtl)
            self.ui.doc_settings:saveSetting("manga_mode", restore_manga)
            self.ui.doc_settings:saveSetting("manga_split_spreads", restore_split)
            self.ui.doc_settings:saveSetting("kopt_page_scroll", restore_scroll and 1 or 0)
            self.ui.doc_settings:saveSetting("zoom_mode", restore_zoom)
            self.ui.doc_settings:saveSetting("kopt_trim_page", restore_trim)
        end

        if not opts.silent then
            Notification:notify(_("Webtoon Mode disabled."))
        end
    end
end

function ReaderManga:onToggleWebtoonMode(toggle)
    if toggle == nil then
        toggle = not self.webtoon_mode
    end
    self:setWebtoonMode(toggle)
    return true
end

function ReaderManga:onToggleSpreadSplit(toggle)
    if not self.ui.paging then
        return true
    end
    if toggle == nil then
        toggle = not self.ui.paging.manga_split_spreads
    end
    self.ui.paging:setMangaSplitSpreads(toggle)
    if self.ui.doc_settings then
        self.ui.doc_settings:saveSetting("manga_split_spreads", toggle and true or false)
    end
    Notification:notify(toggle and _("Auto-split double-page spreads: ON") or _("Auto-split double-page spreads: OFF"))
    return true
end

function ReaderManga:getDerainbowMode()
    local mode = G_reader_settings:readSetting("preader_kaleido_derainbow_mode") or "balanced"
    if not self.DERAINBOW_LABELS[mode] then
        mode = "balanced"
    end
    return mode
end

function ReaderManga:setDerainbowMode(mode)
    if not self.DERAINBOW_LABELS[mode] then
        mode = "balanced"
    end
    G_reader_settings:saveSetting("preader_kaleido_derainbow_mode", mode)
    self:_invalidateAndRedraw()
    Notification:notify(T(_("Anti-Rainbow Screentone Filter: %1"), _(self.DERAINBOW_LABELS[mode])))
end

function ReaderManga:onCycleDerainbowMode()
    local current = self:getDerainbowMode()
    local next_mode = self.DERAINBOW_MODES[1]
    for i, m in ipairs(self.DERAINBOW_MODES) do
        if m == current then
            next_mode = self.DERAINBOW_MODES[(i % #self.DERAINBOW_MODES) + 1]
            break
        end
    end
    self:setDerainbowMode(next_mode)
    return true
end

function ReaderManga:getMangaContrastPreset()
    local preset = G_reader_settings:readSetting("preader_manga_contrast_preset")
        or KaleidoManga.DEFAULT_CONTRAST_PRESET
    if not self.CONTRAST_LABELS[preset] then
        preset = KaleidoManga.DEFAULT_CONTRAST_PRESET
    end
    return preset
end

function ReaderManga:setMangaContrastPreset(preset)
    if not self.CONTRAST_LABELS[preset] then
        preset = KaleidoManga.DEFAULT_CONTRAST_PRESET
    end
    G_reader_settings:saveSetting("preader_manga_contrast_preset", preset)
    self:_invalidateAndRedraw()
    Notification:notify(T(_("Manga Contrast LUT: %1"), _(self.CONTRAST_LABELS[preset])))
end

function ReaderManga:onCycleMangaContrast()
    local current = self:getMangaContrastPreset()
    local next_preset = self.CONTRAST_PRESETS[1]
    for i, p in ipairs(self.CONTRAST_PRESETS) do
        if p == current then
            next_preset = self.CONTRAST_PRESETS[(i % #self.CONTRAST_PRESETS) + 1]
            break
        end
    end
    self:setMangaContrastPreset(next_preset)
    return true
end

function ReaderManga:onToggleSmartMarginCrop(toggle)
    if toggle == nil then
        toggle = not G_reader_settings:isTrue("preader_smart_margin_crop")
    end
    toggle = toggle and true or false
    G_reader_settings:saveSetting("preader_smart_margin_crop", toggle)
    self.ui:handleEvent(Event:new("ReZoom"))
    self:_invalidateAndRedraw()
    Notification:notify(toggle and _("Smart Margin Auto-Crop (Fast FFI): ON") or _("Smart Margin Auto-Crop (Fast FFI): OFF"))
    return true
end

function ReaderManga:getSpreadMode()
    local mode = (self.ui.paging and self.ui.paging.manga_spread_mode)
        or G_reader_settings:readSetting("manga_spread_mode")
        or "split"
    if not self.SPREAD_MODE_LABELS[mode] then
        mode = "split"
    end
    return mode
end

function ReaderManga:setSpreadMode(mode)
    if not self.SPREAD_MODE_LABELS[mode] then
        mode = "split"
    end
    G_reader_settings:saveSetting("manga_spread_mode", mode)
    if self.ui.doc_settings then
        self.ui.doc_settings:saveSetting("manga_spread_mode", mode)
    end
    if self.ui.paging and self.ui.paging.setMangaSpreadMode then
        self.ui.paging:setMangaSpreadMode(mode)
    end
    Notification:notify(T(_("Wide spread mode: %1"), _(self.SPREAD_MODE_LABELS[mode])))
end

function ReaderManga:onToggleSpreadMode()
    local next_mode = (self:getSpreadMode() == "split") and "rotate" or "split"
    self:setSpreadMode(next_mode)
    return true
end

function ReaderManga:getSaturationBoost()
    return G_reader_settings:readSetting("preader_kaleido_saturation_boost")
        or KaleidoManga.DEFAULT_SATURATION_BOOST
end

function ReaderManga:setSaturationBoost(factor)
    G_reader_settings:saveSetting("preader_kaleido_saturation_boost", factor)
    self:_invalidateAndRedraw()
    Notification:notify(T(_("Color Page Saturation Boost: %1×"), string.format("%.2f", factor)))
end

function ReaderManga:_buildDerainbowSubmenu()
    local items = {}
    for __, mode in ipairs(self.DERAINBOW_MODES) do
        table.insert(items, {
            text = _(self.DERAINBOW_LABELS[mode]),
            checked_func = function()
                return self:getDerainbowMode() == mode
            end,
            callback = function()
                self:setDerainbowMode(mode)
            end,
            keep_menu_open = true,
        })
    end
    return items
end

function ReaderManga:_buildContrastSubmenu()
    local items = {}
    for __, preset in ipairs(self.CONTRAST_PRESETS) do
        local label = (preset == KaleidoManga.DEFAULT_CONTRAST_PRESET)
            and (_(self.CONTRAST_LABELS[preset]) .. " (" .. _("Default") .. ")")
            or _(self.CONTRAST_LABELS[preset])
        table.insert(items, {
            text = label,
            checked_func = function()
                return self:getMangaContrastPreset() == preset
            end,
            callback = function()
                self:setMangaContrastPreset(preset)
            end,
            keep_menu_open = true,
        })
    end
    return items
end

function ReaderManga:_buildSpreadModeSubmenu()
    local items = {}
    for __, mode in ipairs(self.SPREAD_MODES) do
        local label = (mode == "split")
            and _("Split wide spreads in Portrait (Default)")
            or _("Auto-rotate wide spreads to Landscape")
        table.insert(items, {
            text = label,
            checked_func = function()
                return self:getSpreadMode() == mode
            end,
            callback = function()
                self:setSpreadMode(mode)
            end,
            keep_menu_open = true,
        })
    end
    return items
end

function ReaderManga:_buildSaturationSubmenu()
    local items = {}
    for __, factor in ipairs(self.SATURATION_PRESETS) do
        local label = (factor == 1.0)
            and _("1.00× (Original)")
            or string.format("%.2f×%s", factor, factor == KaleidoManga.DEFAULT_SATURATION_BOOST and " (" .. _("Default") .. ")" or "")
        table.insert(items, {
            text = label,
            checked_func = function()
                return math.abs(self:getSaturationBoost() - factor) < 0.01
            end,
            callback = function()
                self:setSaturationBoost(factor)
            end,
            keep_menu_open = true,
        })
    end
    return items
end

function ReaderManga:addToMainMenu(menu_items)
    local is_color_device = Device:hasColorScreen() or Device:hasKaleidoWfm()

    local sub_items = {
        {
            text = _("One-Tap Manga Mode (RTL + Spread Split)"),
            checked_func = function()
                return self.manga_mode
            end,
            callback = function()
                self:onToggleMangaMode()
            end,
            keep_menu_open = true,
        },
        {
            text = _("Webtoon Mode (Vertical Scroll)"),
            checked_func = function()
                return self.webtoon_mode
            end,
            callback = function()
                self:onToggleWebtoonMode()
            end,
            keep_menu_open = true,
        },
        {
            text = _("Auto-detect Webtoons"),
            checked_func = function()
                return G_reader_settings:nilOrTrue("preader_auto_webtoon")
            end,
            callback = function()
                local next_val = not G_reader_settings:nilOrTrue("preader_auto_webtoon")
                G_reader_settings:saveSetting("preader_auto_webtoon", next_val)
            end,
            keep_menu_open = true,
            separator = true,
        },
        {
            text = _("Auto-split double-page spreads"),
            checked_func = function()
                return self.ui.paging and self.ui.paging.manga_split_spreads
            end,
            callback = function()
                self:onToggleSpreadSplit()
            end,
            keep_menu_open = true,
        },
        {
            text_func = function()
                return T(_("Wide spread mode: %1"), _(self.SPREAD_MODE_LABELS[self:getSpreadMode()]))
            end,
            enabled_func = function()
                return self.ui.paging and self.ui.paging.manga_split_spreads
            end,
            sub_item_table = self:_buildSpreadModeSubmenu(),
        },
        {
            text = _("View full spread (current page)"),
            enabled_func = function()
                return self.ui.paging
                    and self.ui.paging.manga_split_spreads
                    and self:getSpreadMode() == "split"
                    and self.ui.paging:isPageDoubleSpread(self.ui.paging.current_page)
            end,
            checked_func = function()
                return self.ui.paging
                    and self.ui.paging._full_spread_override_page == self.ui.paging.current_page
            end,
            callback = function()
                if self.ui.paging then
                    self.ui.paging:toggleFullSpreadForCurrentPage()
                end
            end,
        },
        {
            text = _("Show spread half indicator (1/2 ◀)"),
            enabled_func = function()
                return self.ui.paging
                    and self.ui.paging.manga_split_spreads
                    and self:getSpreadMode() == "split"
            end,
            checked_func = function()
                return G_reader_settings:nilOrTrue("preader_spread_indicator")
            end,
            callback = function()
                local next_val = not G_reader_settings:nilOrTrue("preader_spread_indicator")
                G_reader_settings:saveSetting("preader_spread_indicator", next_val)
                UIManager:setDirty(self.view.dialog, "partial")
            end,
            keep_menu_open = true,
            separator = true,
        },
        {
            text = _("Smart Margin Auto-Crop (Fast FFI)"),
            checked_func = function()
                return G_reader_settings:isTrue("preader_smart_margin_crop")
            end,
            callback = function()
                self:onToggleSmartMarginCrop()
            end,
            keep_menu_open = true,
            separator = true,
        },
        {
            text = _("Smart Kaleido 3 Color/B&W Mode"),
            enabled_func = function()
                return is_color_device
            end,
            checked_func = function()
                return G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
            end,
            callback = function()
                local next_val = not G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
                G_reader_settings:saveSetting("preader_kaleido_smart_mode", next_val)
                self:_invalidateAndRedraw()
            end,
            keep_menu_open = true,
        },
        {
            text_func = function()
                return T(_("Manga Contrast LUT: %1"), _(self.CONTRAST_LABELS[self:getMangaContrastPreset()]))
            end,
            enabled_func = function()
                return is_color_device
                    and G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
                    and G_reader_settings:nilOrTrue("preader_kaleido_compact_bw")
            end,
            sub_item_table = self:_buildContrastSubmenu(),
        },
        {
            text_func = function()
                return T(_("Anti-Rainbow Screentone Filter: %1"), _(self.DERAINBOW_LABELS[self:getDerainbowMode()]))
            end,
            enabled_func = function()
                return is_color_device and G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
            end,
            sub_item_table = self:_buildDerainbowSubmenu(),
        },
        {
            text_func = function()
                return T(_("Color Page Saturation Boost: %1×"), string.format("%.2f", self:getSaturationBoost()))
            end,
            enabled_func = function()
                return is_color_device and G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
            end,
            sub_item_table = self:_buildSaturationSubmenu(),
        },
        {
            text = _("Smart Ghost-Busting Refresh"),
            enabled_func = function()
                return is_color_device and G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
            end,
            checked_func = function()
                return G_reader_settings:nilOrTrue("preader_kaleido_ghost_busting")
            end,
            callback = function()
                local next_val = not G_reader_settings:nilOrTrue("preader_kaleido_ghost_busting")
                G_reader_settings:saveSetting("preader_kaleido_ghost_busting", next_val)
            end,
            keep_menu_open = true,
        },
        {
            text = _("4× RAM B&W Cache Compaction"),
            enabled_func = function()
                return is_color_device and G_reader_settings:nilOrTrue("preader_kaleido_smart_mode")
            end,
            checked_func = function()
                return G_reader_settings:nilOrTrue("preader_kaleido_compact_bw")
            end,
            callback = function()
                local next_val = not G_reader_settings:nilOrTrue("preader_kaleido_compact_bw")
                G_reader_settings:saveSetting("preader_kaleido_compact_bw", next_val)
                self:_invalidateAndRedraw()
            end,
            keep_menu_open = true,
        },
    }

    menu_items.preader_manga = {
        text = _("Manga Mode (Clara Colour)"),
        sorting_hint = "typeset",
        sub_item_table = sub_items,
    }
end

return ReaderManga
