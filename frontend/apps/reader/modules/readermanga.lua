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
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InputContainer = require("ui/widget/container/inputcontainer")
local KaleidoManga = require("ui/kaleido_manga")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local ReaderManga = InputContainer:extend{
    manga_mode = false,
    DERAINBOW_MODES = { "off", "balanced", "strong" },
    DERAINBOW_LABELS = {
        off = _("Off"),
        balanced = _("Balanced"),
        strong = _("Strong"),
    },
    CONTRAST_PRESETS = { "off", "subtle", "crisp", "deep_ink" },
    CONTRAST_LABELS = {
        off = _("Off"),
        subtle = _("Subtle"),
        crisp = _("Crisp"),
        deep_ink = _("Deep Ink"),
    },
    SPREAD_MODES = { "split", "rotate" },
    SPREAD_MODE_LABELS = {
        split = _("Split in Portrait"),
        rotate = _("Auto-rotate to Landscape"),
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
end

function ReaderManga:onReadSettings(config)
    self.manga_mode = config:isTrue("manga_mode")
    local split_spreads
    if config:has("manga_split_spreads") then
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

function ReaderManga:onSaveSettings()
    if self.ui and self.ui.doc_settings then
        self.ui.doc_settings:saveSetting("manga_mode", self.manga_mode)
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
    self.manga_mode = enabled

    if enabled then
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
            self.ui.doc_settings:saveSetting("inverse_reading_order", true)
            self.ui.doc_settings:saveSetting("kopt_zoom_direction", 0)
            self.ui.doc_settings:saveSetting("kopt_page_scroll", 0)
            self.ui.doc_settings:saveSetting("zoom_mode", "page")
            self.ui.doc_settings:saveSetting("kopt_trim_page", 3)
            self.ui.doc_settings:saveSetting("manga_split_spreads", true)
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
        if self.ui.paging and self.ui.paging.setMangaSplitSpreads then
            self.ui.paging:setMangaSplitSpreads(false)
        end
        if self.ui.doc_settings then
            self.ui.doc_settings:saveSetting("manga_mode", false)
            self.ui.doc_settings:saveSetting("inverse_reading_order", false)
            self.ui.doc_settings:saveSetting("kopt_zoom_direction", 7)
            self.ui.doc_settings:saveSetting("manga_split_spreads", false)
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
    Notification:notify(T(_("Anti-Rainbow Screentone Filter: %1"), self.DERAINBOW_LABELS[mode]))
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
    Notification:notify(T(_("Manga Contrast LUT: %1"), self.CONTRAST_LABELS[preset]))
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
    Notification:notify(T(_("Wide spread mode: %1"), self.SPREAD_MODE_LABELS[mode]))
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
    for _, mode in ipairs(self.DERAINBOW_MODES) do
        table.insert(items, {
            text = self.DERAINBOW_LABELS[mode],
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
    for _, preset in ipairs(self.CONTRAST_PRESETS) do
        local label = (preset == KaleidoManga.DEFAULT_CONTRAST_PRESET)
            and (self.CONTRAST_LABELS[preset] .. " (" .. _("Default") .. ")")
            or self.CONTRAST_LABELS[preset]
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
    for _, mode in ipairs(self.SPREAD_MODES) do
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
    for _, factor in ipairs(self.SATURATION_PRESETS) do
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
                return T(_("Wide spread mode: %1"), self.SPREAD_MODE_LABELS[self:getSpreadMode()])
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
            text = _("Show spread half indicator (1/2 \u{25C0})"),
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
                return T(_("Manga Contrast LUT: %1"), self.CONTRAST_LABELS[self:getMangaContrastPreset()])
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
                return T(_("Anti-Rainbow Screentone Filter: %1"), self.DERAINBOW_LABELS[self:getDerainbowMode()])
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
