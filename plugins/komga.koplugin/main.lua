-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Main Entry Point & KOReader Lifecycle Hooks
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local T = require("ffi/util").template

local L10n = require("common/l10n")
local _ = L10n.t
local Settings = require("common/settings")
local KomgaClient = require("api/komga_client")
local CacheStore = require("storage/cache_store")
local CoverCache = require("storage/cover_cache")
local SyncEngine = require("domain/sync_engine")
local DownloadQueue = require("domain/download_queue")
local PageStreamer = require("domain/page_streamer")
local ReaderBridge = require("domain/reader_bridge")
local Browser = require("ui/browser")
local QueueDialog = require("ui/queue_dialog")
local SettingsMenu = require("ui/settings_menu")
local StreamReader = require("ui/stream_reader")

local KomgaPlugin = WidgetContainer:extend{
    name = "komga",
    is_doc_only = false,
}

-- Avoid re-scanning the download directory on every FileManager / ReaderUI instantiation.
local _orphans_cleaned_this_session = false

function KomgaPlugin:init()
    self.settings = Settings.open()
    self.cache = CacheStore.open()
    self.cover_cache = CoverCache.new{
        max_mb = self.settings:get("cover_cache_max_mb", 64),
        max_files = self.settings:get("cover_cache_max_files", 500),
    }

    -- Only sweep orphan `.part` files once per session and only when Komga has an explicit download folder
    -- (prevents walking the entire `/mnt/onboard` storage tree on boot before Komga is configured).
    local explicit_dl_dir = self.settings:get("download_dir", "")
    local should_clean_orphans = (not _orphans_cleaned_this_session)
        and self.settings:isConfigured()
        and type(explicit_dl_dir) == "string" and explicit_dl_dir ~= ""
    if should_clean_orphans then
        _orphans_cleaned_this_session = true
    end

    self.client = nil
    self.sync_engine = SyncEngine.new{
        cache = self.cache,
        settings = self.settings,
    }
    self.queue = DownloadQueue.new{
        cache = self.cache,
        cover_cache = self.cover_cache,
        sync_engine = self.sync_engine,
        settings = self.settings,
        cleanup_orphans = should_clean_orphans,
        on_prevent_standby = function()
            if UIManager.preventStandby then pcall(UIManager.preventStandby, UIManager) end
        end,
        on_allow_standby = function()
            if UIManager.allowStandby then pcall(UIManager.allowStandby, UIManager) end
        end,
        on_wifi_disable = function()
            pcall(function()
                if NetworkMgr and NetworkMgr.turnOffWifi then
                    NetworkMgr:turnOffWifi()
                    UIManager:show(InfoMessage:new{
                        text = _("Komga batch download finished. Wi-Fi turned off."),
                        timeout = 3,
                    })
                end
            end)
        end,
    }
    self.reader_bridge = ReaderBridge.new{
        cache = self.cache,
        queue = self.queue,
        settings = self.settings,
        sync_engine = self.sync_engine,
    }
    self.queue:setReaderBridge(self.reader_bridge)
    self.page_streamer = PageStreamer.new{
        cache = self.cache,
        sync_engine = self.sync_engine,
        settings = self.settings,
        max_mb = self.settings:get("stream_cache_max_mb", 32),
        max_pages = self.settings:get("stream_cache_max_pages", 40),
    }

    self:rebuildClient()

    self.current_book_id = nil
    self.last_page = nil
    self.last_total_pages = nil

    if self.ui and self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:onDispatcherRegisterActions()

    logger.info("KomgaPlugin: initialized (orphans cleaned:", tostring(self.queue.orphans_cleaned or 0), ")")
end

function KomgaPlugin:rebuildClient()
    if self.settings:isConfigured() then
        self.client = KomgaClient.new{
            base_url = self.settings:get("server_url", "https://"),
            api_key = self.settings:get("api_key", ""),
            allow_insecure_tls = self.settings:get("allow_insecure_tls", false),
            ca_bundle_path = self.settings:get("ca_bundle_path", ""),
            cf_access_client_id = self.settings:get("cf_access_client_id", ""),
            cf_access_client_secret = self.settings:get("cf_access_client_secret", ""),
            block_timeout = self.settings:get("block_timeout", 15),
            total_timeout = self.settings:get("total_timeout", -1),
        }
    else
        self.client = nil
    end
    self.sync_engine:setClient(self.client)
    self.queue:setClient(self.client)
    self.reader_bridge:setClient(self.client)
    if self.page_streamer then
        self.page_streamer:setClient(self.client)
    end
end

function KomgaPlugin:onDispatcherRegisterActions()
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or type(Dispatcher) ~= "table" or type(Dispatcher.registerAction) ~= "function" then
        return
    end
    Dispatcher:registerAction("komga_browse", {
        category = "none",
        event = "KomgaBrowse",
        title = _("Komga: Open Manga Hub"),
        general = true,
    })
    Dispatcher:registerAction("komga_offline_library", {
        category = "none",
        event = "KomgaOfflineLibrary",
        title = _("Komga: Downloaded / Offline Library"),
        general = true,
    })
    Dispatcher:registerAction("komga_download_queue", {
        category = "none",
        event = "KomgaDownloadQueue",
        title = _("Komga: Download Queue"),
        general = true,
    })
    Dispatcher:registerAction("komga_sync_subscriptions", {
        category = "none",
        event = "KomgaSyncSubscriptions",
        title = _("Komga: Sync Subscribed Series"),
        general = true,
    })
    Dispatcher:registerAction("komga_sync_push", {
        category = "none",
        event = "KomgaPushProgress",
        title = _("Komga: Push Reading Progress"),
        reader = true,
    })
    Dispatcher:registerAction("komga_sync_pull", {
        category = "none",
        event = "KomgaPullProgress",
        title = _("Komga: Pull Reading Progress"),
        reader = true,
    })
end

-- Backwards-compatible alias
KomgaPlugin.registerDispatcherActions = KomgaPlugin.onDispatcherRegisterActions

function KomgaPlugin:addToMainMenu(menu_items)
    menu_items.komga = {
        text = _("Komga Manga"),
        sorting_hint = "search",
        sub_item_table_func = function()
            return SettingsMenu.buildMenuTable(self)
        end,
    }
end

function KomgaPlugin:showBrowser()
    Browser.showHub(self)
end

function KomgaPlugin:showOfflineLibrary()
    Browser.showOfflineLibrary(self)
end

function KomgaPlugin:showQueueDialog()
    QueueDialog.show(self)
end

-- Ensure Wi-Fi + DHCP/DNS are up on Kobo before executing any online-only Komga action.
-- Offline actions (Hub, Offline Library, local Continue Reading) never call this!
function KomgaPlugin:runOnline(fn)
    if type(fn) ~= "function" then return end
    if NetworkMgr and NetworkMgr.isOnline and not NetworkMgr:isOnline() then
        if NetworkMgr.runWhenOnline then
            NetworkMgr:runWhenOnline(fn)
            return
        end
    end
    fn()
end

function KomgaPlugin:openBookFile(filepath)
    if type(filepath) ~= "string" or filepath == "" then return end
    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI and ReaderUI.showReader then
        ReaderUI:showReader(filepath)
    end
end

function KomgaPlugin:openStreamReader(book, opts)
    self:runOnline(function()
        StreamReader.open(self, book, opts)
    end)
end

-- Run pending queue items interactively inside Trapper (cancellable on tap, standby prevented!).
function KomgaPlugin:startQueueRunner(on_update, opts)
    opts = opts or {}
    if self.queue.running then return end

    if not opts.skip_space_check then
        local space_ok, _avail_mb, space_err = self.queue:checkStorageSpace()
        if not space_ok then
            UIManager:show(InfoMessage:new{
                text = T(_("Download blocked by storage guardrail:\n%1"), tostring(space_err)),
                timeout = 5,
            })
            return
        end
    end

    local function runBatch()
        Trapper:wrap(function()
            local total_to_run = math.max(1, self.queue:getStats().pending)
            local completed_now = 0
            local last_ui_tick = 0

            local stats = self.queue:runAll({
                on_item_start = function(item)
                    local s_title = item.series_title ~= "" and item.series_title or "Komga"
                    local go = Trapper:info(T(_("[%1] Ch %2/%3 — Starting…\nTap to cancel"),
                        s_title, completed_now + 1, total_to_run))
                    if go == false then
                        self.queue:cancelAll()
                    end
                    if on_update then pcall(on_update) end
                end,
                on_progress = function(item, bytes, total, metrics)
                    local now = os.time()
                    if now - last_ui_tick >= 1 then
                        last_ui_tick = now
                        local line = (type(metrics) == "table" and metrics.line)
                            or DownloadQueue.formatProgressLine({
                                series_title = item.series_title,
                                current_index = completed_now + 1,
                                total_items = total_to_run,
                                bytes_done = bytes,
                                bytes_total = total or item.bytes_total or 0,
                                elapsed_sec = 1,
                            })
                        local go = Trapper:info(line .. "\n" .. _("Tap to cancel"))
                        if go == false then
                            self.queue:cancelAll()
                            return false
                        end
                    end
                    return true
                end,
                on_item_done = function()
                    completed_now = completed_now + 1
                    if on_update then pcall(on_update) end
                end,
            })

            Trapper:clear()
            if on_update then pcall(on_update) end

            if opts.open_book_id then
                local lp = self.cache:getLocalPath(opts.open_book_id)
                if lp then
                    self:openBookFile(lp)
                    return
                end
            end

            if not opts.quiet then
                UIManager:show(InfoMessage:new{
                    text = T(_("Komga Batch Complete\nDownloaded: %1 • Skipped: %2 • Failed: %3"),
                        stats.done, stats.skipped, stats.failed),
                    timeout = 3,
                })
            end
        end)
    end

    self:runOnline(runBatch)
end

-- 1-Tap "Sync All Subscriptions": pulls latest chapters for every subscribed series,
-- runs storage guardrail + optional finished-chapter cleanup, and downloads all new unread chapters.
function KomgaPlugin:syncSubscriptions(opts)
    opts = opts or {}
    if not self.client then
        UIManager:show(InfoMessage:new{ text = _("Configure Komga server first."), timeout = 3 })
        return
    end
    local sub_ids = self.cache:getSubscribedSeriesIds()
    if #sub_ids == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No subscribed series yet.\nLong-press any manga series and choose 'Subscribe to Series'."),
            timeout = 4,
        })
        return
    end

    local space_ok, _avail_mb, space_err = self.queue:checkStorageSpace()
    if not space_ok then
        UIManager:show(InfoMessage:new{
            text = T(_("Sync blocked by storage guardrail:\n%1"), tostring(space_err)),
            timeout = 5,
        })
        return
    end

    local function runSync()
        Trapper:wrap(function()
            Trapper:info(T(_("Checking %1 subscribed series for new chapters…"), #sub_ids))
            local res, err = self.queue:syncAllSubscriptions({
                enqueue_only = true,
                skip_space_check = true,
                current_book_id = self.current_book_id,
                on_series_sync = function(series, idx, total)
                    Trapper:info(T(_("Syncing subscriptions (%1/%2): %3…"), idx, total, series.title or series.id))
                end,
            })
            Trapper:clear()
            if not res then
                UIManager:show(InfoMessage:new{
                    text = T(_("Subscription sync failed: %1"), tostring(err)),
                    timeout = 4,
                })
                return
            end
            if res.added == 0 then
                local msg = T(_("Subscriptions up to date (%1 series checked)."), res.synced)
                if res.cleaned and res.cleaned > 0 then
                    msg = msg .. "\n" .. T(_("Cleaned %1 older finished chapter(s)."), res.cleaned)
                end
                UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
                if opts.on_update then pcall(opts.on_update) end
                return
            end
            UIManager:show(InfoMessage:new{
                text = T(_("Found %1 new chapter(s) across %2 subscribed series. Downloading…"),
                    res.added, res.synced),
                timeout = 2,
            })
            self:startQueueRunner(opts.on_update, { skip_space_check = true })
        end)
    end

    self:runOnline(runSync)
end

-- Dispatcher event handlers
function KomgaPlugin:onKomgaBrowse()
    self:showBrowser()
    return true
end

function KomgaPlugin:onKomgaOfflineLibrary()
    self:showOfflineLibrary()
    return true
end

function KomgaPlugin:onKomgaDownloadQueue()
    self:showQueueDialog()
    return true
end

function KomgaPlugin:onKomgaSyncSubscriptions()
    self:syncSubscriptions()
    return true
end

function KomgaPlugin:onKomgaPushProgress()
    if not self.current_book_id then
        UIManager:show(InfoMessage:new{ text = _("This document is not linked to Komga."), timeout = 2 })
        return true
    end
    local page = self:_currentPage()
    local total = self:_totalPages()
    local ok, err = self.sync_engine:pushProgress(self.current_book_id, page, total)
    if ok then
        UIManager:show(InfoMessage:new{ text = T(_("Komga progress saved (page %1/%2)."), page, total), timeout = 2 })
    elseif err == "queued_offline" then
        UIManager:show(InfoMessage:new{ text = _("Offline: progress queued to sync on reconnect."), timeout = 2 })
    else
        UIManager:show(InfoMessage:new{ text = T(_("Progress sync queued (%1)."), tostring(err)), timeout = 3 })
    end
    return true
end

function KomgaPlugin:onKomgaPullProgress()
    if not self.current_book_id then
        UIManager:show(InfoMessage:new{ text = _("This document is not linked to Komga."), timeout = 2 })
        return true
    end
    self:runOnline(function()
        self:_pullProgress(true)
    end)
    return true
end

function KomgaPlugin:_currentPage()
    if self.ui and self.ui.view and self.ui.view.state and self.ui.view.state.page then
        return self.ui.view.state.page
    end
    return self.last_page or 1
end

function KomgaPlugin:_totalPages()
    if self.ui and self.ui.document and self.ui.document.getPageCount then
        local ok, cnt = pcall(self.ui.document.getPageCount, self.ui.document)
        if ok and tonumber(cnt) then return tonumber(cnt) end
    end
    return self.last_total_pages or 0
end

function KomgaPlugin:_pullProgress(manual)
    if not self.current_book_id or not self.settings:get("use_komga_sync", true) then return end
    local res, err = self.sync_engine:pullProgress(self.current_book_id, self:_currentPage(), { manual = manual })
    if not res then
        if manual then
            UIManager:show(InfoMessage:new{ text = T(_("Komga pull failed: %1"), tostring(err)), timeout = 3 })
        end
        return
    end
    if res.action == "jump" and res.remote_page then
        UIManager:broadcastEvent(Event:new("GotoPage", res.remote_page))
        if manual then
            UIManager:show(InfoMessage:new{ text = T(_("Jumped to Komga page %1."), res.remote_page), timeout = 2 })
        end
    elseif res.action == "prompt" and res.remote_page then
        UIManager:show(ConfirmBox:new{
            text = res.remote_ahead
                and T(_("Komga server is ahead at page %1. Jump there?"), res.remote_page)
                or T(_("Komga server is at page %1. Jump there?"), res.remote_page),
            ok_text = _("Jump"),
            ok_callback = function()
                UIManager:broadcastEvent(Event:new("GotoPage", res.remote_page))
            end,
        })
    elseif manual then
        UIManager:show(InfoMessage:new{ text = _("Already in sync with Komga."), timeout = 2 })
    end
end

-- Reader Lifecycle Hooks
function KomgaPlugin:onReaderReady()
    local filepath = self.ui and self.ui.document and self.ui.document.file
    if not filepath then return end

    local book_id = self.sync_engine:getBookIdForFile(filepath)
    self.current_book_id = book_id
    if not book_id then return end

    self.last_page = self:_currentPage()
    self.last_total_pages = self:_totalPages()
    self.cache:recordLastOpened(book_id)
    self.cache:flush()

    -- 1. Auto-Manga Mode (RTL + PReader Manga Mode broadcast)
    self.reader_bridge:applyAutoMangaMode(self.ui, book_id)

    -- 2. Deferred progress pull + non-blocking next-N prefetch so opening stays instant!
    UIManager:scheduleIn(1.5, function()
        if self.current_book_id ~= book_id then return end
        local is_online = NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline()
        if is_online then
            pcall(self._pullProgress, self, false)
        end
        local prefetch_n = self.settings:get("auto_prefetch_next", 2)
        if prefetch_n > 0 then
            local pref = self.reader_bridge:prefetchNextChapters(book_id, prefetch_n, is_online)
            if pref.queued > 0 and is_online and not self.queue.running then
                -- Drain prefetched chapters quietly in the background
                UIManager:scheduleIn(0.5, function()
                    self:startQueueRunner(nil, { quiet = true })
                end)
            end
        end
    end)
end

function KomgaPlugin:onPageUpdate(pageno)
    if self.current_book_id and tonumber(pageno) then
        self.last_page = tonumber(pageno)
        self.last_total_pages = self:_totalPages()
    end
end

function KomgaPlugin:onCloseDocument()
    if not self.current_book_id then return end
    local book_id = self.current_book_id
    local page = self:_currentPage()
    local total = self:_totalPages()

    if self.settings:get("use_komga_sync", true) then
        pcall(self.sync_engine.pushProgress, self.sync_engine, book_id, page, total)
    end

    -- Optional finished-chapter cleanup (keeps .sdr sidecars!)
    local keep_recent = self.settings:get("keep_recent_chapters", 0)
    if keep_recent > 0 then
        local book = self.cache:getBook(book_id)
        if book and book.seriesId and book.seriesId ~= "" then
            pcall(self.reader_bridge.cleanupFinishedChapters, self.reader_bridge, book.seriesId, book_id, keep_recent)
        end
    end

    self.current_book_id = nil
end

function KomgaPlugin:onSuspend()
    if self.current_book_id and self.settings:get("use_komga_sync", true) then
        pcall(self.sync_engine.pushProgress, self.sync_engine, self.current_book_id, self:_currentPage(), self:_totalPages())
    end
end

function KomgaPlugin:onEndOfBook()
    if not self.current_book_id then return end
    local book_id = self.current_book_id
    local total = self:_totalPages()

    if self.settings:get("use_komga_sync", true) then
        pcall(self.sync_engine.pushProgress, self.sync_engine, book_id, math.max(1, total), total, { completed = true })
    end

    local is_online = NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline()
    local next_book = self.reader_bridge:resolveNextBook(book_id, is_online)
    if not next_book then return end

    local next_local = self.cache:getLocalPath(next_book.id)
    local function openOrDownloadNext()
        if next_local then
            self:openBookFile(next_local)
        elseif is_online and self.client then
            local series_books = next_book.seriesId and self.cache:getBooksInSeries(next_book.seriesId) or { next_book }
            self.queue:enqueueBooks({ next_book }, series_books)
            self:startQueueRunner(nil, { open_book_id = next_book.id })
        else
            UIManager:show(InfoMessage:new{
                text = _("Next chapter is not downloaded and device is offline."),
                timeout = 3,
            })
        end
    end

    if self.settings:get("skip_end_of_book_prompt", false) and next_local then
        openOrDownloadNext()
        return true
    end

    UIManager:show(ConfirmBox:new{
        text = next_local
            and T(_("Open next chapter: %1?"), next_book.title or ("#" .. tostring(next_book.number)))
            or T(_("Download & open next chapter: %1?"), next_book.title or ("#" .. tostring(next_book.number))),
        ok_text = next_local and _("Open Next") or _("Download & Open"),
        ok_callback = openOrDownloadNext,
    })
    return true
end

function KomgaPlugin:onNetworkConnected()
    if self.settings:get("use_komga_sync", true) and self.cache:dirtyProgressCount() > 0 then
        UIManager:scheduleIn(2, function()
            local res = self.sync_engine:flushDirtyQueue()
            if res.flushed > 0 then
                logger.info("KomgaPlugin: flushed", res.flushed, "offline progress update(s) on reconnect")
            end
        end)
    end
end

return KomgaPlugin
