-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library ("Biblioteca Visual") — Main Plugin Entry Point
-- Bundled, enabled by default in PReader v3.0 for Kobo Clara Colour.
-- ALL internal plugin require() calls are strictly at TOP LEVEL (PluginLoader safe!).

local InfoMessage = require("ui/widget/infomessage")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local L10n = require("lib_common/l10n")
local Settings = require("lib_common/settings")
local LibraryIndex = require("lib_storage/library_index")
local CoverCache = require("lib_storage/cover_cache")
local LibraryBrowser = require("lib_ui/library_browser")
local SettingsMenu = require("lib_ui/settings_menu")

local _ = L10n.t
local T = L10n.template

-- Guard so open_on_startup launches Biblioteca Visual once per app session (not on every FM reload).
local startup_auto_opened = false

local VisualLibrary = WidgetContainer:extend{
    name = "library",
    is_doc_only = false,
}

function VisualLibrary:init()
    self.settings = Settings.open()
    self.index = LibraryIndex.open()
    self.cover_cache = CoverCache.new{
        max_mb = self.settings:get("cover_cache_max_mb", 64),
        max_files = self.settings:get("cover_cache_max_files", 1000),
    }

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:onDispatcherRegisterActions()

    -- Optional launch straight into Biblioteca Visual when running in FileManager on startup
    if not startup_auto_opened
        and self.ui and self.ui.file_chooser
        and self.settings:get("open_on_startup", false) == true
    then
        startup_auto_opened = true
        UIManager:nextTick(function()
            self:showBrowser()
        end)
    end

    logger.info("VisualLibrary: initialized (indexed files:", tostring(self.index:getFileCount()), ")")
end

function VisualLibrary:onDispatcherRegisterActions()
    local ok_disp, Dispatcher = pcall(require, "dispatcher")
    if not ok_disp or not Dispatcher or not Dispatcher.registerAction then
        return
    end
    Dispatcher:registerAction("preader_open_library", {
        category = "none",
        event = "OpenVisualLibrary",
        title = _("Open Visual Library"),
        general = true,
    })
    Dispatcher:registerAction("preader_scan_library", {
        category = "none",
        event = "ScanVisualLibrary",
        title = _("Scan Visual Library"),
        general = true,
    })
end

function VisualLibrary:registerDispatcherActions()
    self:onDispatcherRegisterActions()
end

function VisualLibrary:addToMainMenu(menu_items)
    menu_items.preader_library = {
        text = _("Biblioteca Visual"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return SettingsMenu.buildMenuTable(self)
        end,
    }
end

function VisualLibrary:showBrowser()
    LibraryBrowser.show(self)
end

function VisualLibrary:scanLibrarySync(on_progress)
    local folders = self.settings:getEffectiveFolders()
    return self.index:scanFolders(folders, {
        parse_comicinfo = self.settings:get("parse_comicinfo", true),
        scan_hidden = self.settings:get("scan_hidden", false),
        on_progress = on_progress,
    })
end

function VisualLibrary:scanLibraryAsync(on_done)
    local folders = self.settings:getEffectiveFolders()
    if #folders == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No library folders configured."),
            timeout = 3,
        })
        return
    end
    Trapper:wrap(function()
        Trapper:info(_("Scanning library…"))
        local stats = self:scanLibrarySync(function(count)
            Trapper:info(string.format("%s (%d)", _("Scanning library…"), count))
        end)
        local __, series_cards, book_cards = self.index:getCatalog({
            fuzzy_grouping = self.settings:get("fuzzy_grouping", true),
            force = true,
        })
        Trapper:clear()
        UIManager:show(InfoMessage:new{
            text = T(
                "Library updated: %1 files (%2 series, %3 books) in %4 s.",
                stats.total or 0,
                series_cards and #series_cards or 0,
                book_cards and #book_cards or 0,
                string.format("%.1f", stats.elapsed or 0)
            ),
            timeout = 3,
        })
        if type(on_done) == "function" then
            pcall(on_done, stats)
        end
    end)
end

function VisualLibrary:openBookFile(filepath)
    if type(filepath) ~= "string" or filepath == "" then return end
    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI and ReaderUI.showReader then
        ReaderUI:showReader(filepath)
    end
end

function VisualLibrary:openInFileManager(dir_path)
    if type(dir_path) ~= "string" or dir_path == "" then return end
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager and FileManager.showFiles then
        FileManager:showFiles(dir_path)
    end
end

-- Event handlers for Dispatcher actions & reader lifecycle
function VisualLibrary:onOpenVisualLibrary()
    self:showBrowser()
    return true
end

function VisualLibrary:onScanVisualLibrary()
    self:scanLibraryAsync()
    return true
end

function VisualLibrary:onCloseDocument()
    if self.ui and self.ui.document and type(self.ui.document.file) == "string" and self.index then
        if self.index:refreshFileProgress(self.ui.document.file) then
            self.index:flush()
        end
    end
end

return VisualLibrary
