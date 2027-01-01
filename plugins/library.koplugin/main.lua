-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library ("Biblioteca Visual") — Main Plugin Entry Point
-- Bundled, enabled by default in PReader v3.0 for Kobo Clara Colour.
-- ALL internal plugin require() calls are strictly at TOP LEVEL (PluginLoader safe!).

local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local time = require("ui/time")

local L10n = require("lib_common/l10n")
local Settings = require("lib_common/settings")
local LibraryIndex = require("lib_storage/library_index")
local CoverCache = require("lib_storage/cover_cache")
local LibraryBrowser = require("lib_ui/library_browser")
local SettingsMenu = require("lib_ui/settings_menu")

local _ = L10n.t
local T = L10n.template

-- Background scan: work this long (ms), then let the UI breathe for SCAN_PAUSE seconds
local SCAN_SLICE_MS, SCAN_PAUSE = 40, 0.03
-- Coming back from a book only scans again after this many seconds
local SCAN_INTERVAL = 300
-- Indexes larger than this leave the memory to the reader while a book is open
local RELEASE_FILE_COUNT = 20000

-- A plugin is instantiated again for every FileManager and ReaderUI. This part lives as long as the app.
local shared
local session = {
    startup_handled = false,
    pending = nil,      -- book opened from the library: { file, state, active }
    last_file = nil,    -- last book closed
    scan_job = nil,
    last_scan_at = 0,
}

local VisualLibrary = WidgetContainer:extend{
    name = "library",
    is_doc_only = false,
}

function VisualLibrary:init()
    if not shared then
        local settings = Settings.open()
        shared = {
            settings = settings,
            index = LibraryIndex.open(),
            cover_cache = CoverCache.new{
                max_mb = settings:get("cover_cache_max_mb"),
                max_files = settings:get("cover_cache_max_files"),
            },
        }
    end
    self.settings, self.index, self.cover_cache = shared.settings, shared.index, shared.cover_cache

    if self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:onDispatcherRegisterActions()

    if self.ui.document then
        self:_initInReader()
    else
        self:_initInFileManager()
    end
end

function VisualLibrary:_initInReader()
    -- The app was started on a book: closing it must lead to the file manager as usual
    session.startup_handled = true
    local pending = session.pending
    if not pending then return end
    if pending.file == self.ui.document.file then
        pending.active = true
    elseif not pending.active then
        session.pending = nil
    end
end

function VisualLibrary:_initInFileManager()
    local at_startup = not session.startup_handled
    session.startup_handled = true
    local pending = session.pending
    session.pending = nil
    if not pending and not (at_startup and self.settings:get("open_on_startup") == true) then
        return
    end
    -- Neither ui.file_chooser nor the file manager's own window exist yet at this point
    local function open()
        UIManager:nextTick(function()
            self:showBrowser(pending and pending.state)
        end)
    end
    if self.ui.registerPostInitCallback then
        self.ui:registerPostInitCallback(open)
    else
        open()
    end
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

function VisualLibrary:addToMainMenu(menu_items)
    menu_items.preader_library = {
        text = _("Visual Library"),
        sorting_hint = "tools",
        callback = function() self:showBrowser() end,
        hold_keep_menu_open = false,
        hold_callback = function() SettingsMenu.showSettingsDialog(self, LibraryBrowser.refresh) end,
    }
end

-- restore: see LibraryBrowser.captureState()
function VisualLibrary:showBrowser(restore)
    if LibraryBrowser.isShown() then return end
    self:_refreshLastBook()
    LibraryBrowser.show(self, restore)
end

--------------------------------------------------------------------------------
-- Scanning
--------------------------------------------------------------------------------
function VisualLibrary:_scanOptions(opts)
    opts.parse_comicinfo = self.settings:get("parse_comicinfo", true)
    opts.scan_hidden = self.settings:get("scan_hidden", false)
    return opts
end

function VisualLibrary:isScanDue()
    return self.index:getFileCount() == 0 or os.time() - session.last_scan_at >= SCAN_INTERVAL
end

-- Incremental scan in short slices between UI events. handlers: on_progress(total), on_done(stats)
-- Returns false when there is nothing to scan.
function VisualLibrary:startBackgroundScan(handlers)
    handlers = handlers or (session.scan_job and session.scan_job.handlers) or {}
    self:cancelBackgroundScan()
    local folders = self.settings:getEffectiveFolders()
    if #folders == 0 and self.index:getFileCount() == 0 then return false end

    local job = { handlers = handlers }
    local slice_end, last_total = 0, 0
    job.co = coroutine.create(function()
        return self.index:scanFolders(folders, self:_scanOptions{
            yield = function(total)
                if time.now() >= slice_end then coroutine.yield(total) end
                return not job.cancelled
            end,
        })
    end)
    function job.step()
        slice_end = time.now() + time.ms(SCAN_SLICE_MS)
        local ok, res = coroutine.resume(job.co)
        if coroutine.status(job.co) ~= "dead" then
            if not job.cancelled then
                if handlers.on_progress and res ~= last_total then
                    last_total = res
                    handlers.on_progress(res)
                end
                UIManager:scheduleIn(SCAN_PAUSE, job.step)
            end
            return
        end
        if session.scan_job == job then session.scan_job = nil end
        if not ok then
            logger.warn("VisualLibrary: background scan failed:", res)
            res = { changed = true }
        elseif not res.cancelled then
            session.last_scan_at = os.time()
        end
        if handlers.on_done and not job.cancelled then handlers.on_done(res) end
    end
    session.scan_job = job
    UIManager:scheduleIn(0.2, job.step)
    return true
end

-- Stop the background scan, keeping what it has found so far.
function VisualLibrary:cancelBackgroundScan()
    local job = session.scan_job
    if not job then return end
    session.scan_job = nil
    job.cancelled = true
    UIManager:unschedule(job.step)
    if coroutine.status(job.co) == "suspended" then job.step() end
end

-- Scan requested by the user: shows its progress and a summary, and can be interrupted with a tap.
function VisualLibrary:scanLibraryAsync(on_done)
    self:cancelBackgroundScan()
    local folders = self.settings:getEffectiveFolders()
    Trapper:wrap(function()
        Trapper:info(_("Scanning library…"))
        local stats = self.index:scanFolders(folders, self:_scanOptions{
            on_progress = function(count)
                return Trapper:info(T("Scanning library… (%1 files)", count))
            end,
        })
        if not stats.cancelled then session.last_scan_at = os.time() end
        local __, series_cards, book_cards = self.index:getCatalog({
            fuzzy_grouping = self.settings:get("fuzzy_grouping", true),
        })
        Trapper:clear()
        UIManager:show(InfoMessage:new{
            text = #folders == 0 and _("No library folders configured.") or T(
                "Library updated: %1 files (%2 series, %3 books) in %4 s.",
                stats.total, #series_cards, #book_cards, string.format("%.1f", stats.elapsed)
            ),
            timeout = 3,
        })
        if on_done then on_done(stats) end
    end)
end

--------------------------------------------------------------------------------
-- Opening books, and coming back from them
--------------------------------------------------------------------------------
function VisualLibrary:openBookFile(filepath)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs.attributes(filepath, "mode") ~= "file" then
        UIManager:show(InfoMessage:new{ text = T("This file no longer exists:\n%1", filepath) })
        return
    end
    local DocumentRegistry = require("document/documentregistry")
    if not DocumentRegistry:hasProvider(filepath) then
        UIManager:show(InfoMessage:new{ text = T("This file format is not supported:\n%1", filepath) })
        return
    end
    if self.ui.document and self.ui.document.file == filepath then
        LibraryBrowser.closeAll() -- already open right below
        return
    end

    session.pending = { file = filepath, state = LibraryBrowser.captureState(), active = false }
    LibraryBrowser.closeAll()
    if self.index:getFileCount() > RELEASE_FILE_COUNT then self.index:release() end
    UIManager:broadcastEvent(Event:new("SetupShowReader"))
    require("apps/reader/readerui"):showReader(filepath)
end

-- Show a file in the file manager, leaving the library (and the open book, if any).
function VisualLibrary:openInFileManager(filepath)
    local dir = filepath:match("^(.*)/[^/]+$")
    session.pending = nil
    LibraryBrowser.closeAll()
    local FileManager = require("apps/filemanager/filemanager")
    if self.ui.document then
        self.ui:onClose()
        FileManager:showFiles(dir, filepath)
    elseif FileManager.instance then
        FileManager.instance.file_chooser:changeToPath(dir, filepath)
    else
        FileManager:showFiles(dir, filepath)
    end
end

-- Reading state of the open book, from the reader itself: doc_settings (and the .sdr even more so)
-- still hold the percentage of the last save.
function VisualLibrary:_liveProgress()
    local ui = self.ui
    local doc_settings = ui.doc_settings
    local summary = doc_settings and doc_settings:readSetting("summary")
    local percent = ui.view and ui.view.footer and ui.view.footer.percent_finished
    if not percent then
        local pager = ui.paging or ui.rolling
        percent = pager and pager.getLastPercent and pager:getLastPercent()
    end
    return {
        percent = percent or (doc_settings and doc_settings:readSetting("percent_finished")) or 0,
        status = type(summary) == "table" and summary.status or nil,
        pages = doc_settings and doc_settings:readSetting("doc_pages") or nil,
    }
end

-- Catch up with books read outside of the library, without waiting for the scan.
function VisualLibrary:_refreshLastBook()
    local document = self.ui.document
    if document then
        self.index:refreshFileProgress(document.file, self:_liveProgress())
        return
    end
    local file = session.last_file
        or (G_reader_settings and G_reader_settings:readSetting("lastfile"))
    if file then self.index:refreshFileProgress(file) end
end

function VisualLibrary:onCloseDocument()
    local file = self.ui.document and self.ui.document.file
    if not file then return end
    session.last_file = file
    -- The .sdr is only written after this event
    if self.index:refreshFileProgress(file, self:_liveProgress()) then
        self.index:flush()
    end
end

-- Manga opened from the library starts right to left, unless the reader was told otherwise before.
function VisualLibrary:onReaderReady()
    local ui, pending = self.ui, session.pending
    if not (pending and pending.active and ui.manga and ui.doc_settings) then return end
    if ui.manga.manga_mode or ui.doc_settings:readSetting("manga_mode") ~= nil then return end
    local rec = self.index:getRecord(ui.document.file)
    if rec and rec.kind == "manga" then
        ui:handleEvent(Event:new("ToggleMangaMode", true))
    end
end

-- The file manager or reader below is going away (another book opened, or exiting the app). A library
-- left on the window stack would keep the app alive, or come up later under the file manager.
function VisualLibrary:onCloseWidget()
    LibraryBrowser.closeAll(self)
end

function VisualLibrary:onOpenVisualLibrary()
    self:showBrowser()
    return true
end

function VisualLibrary:onScanVisualLibrary()
    self:scanLibraryAsync(function() LibraryBrowser.refresh() end)
    return true
end

return VisualLibrary
