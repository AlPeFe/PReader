-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Main Entry Point & KOReader Lifecycle Hooks
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local L10n = require("common/l10n")
local _ = L10n.t
local Messages = require("common/messages")
local Settings = require("common/settings")
local KomgaClient = require("api/komga_client")
local CacheStore = require("storage/cache_store")
local CoverCache = require("storage/cover_cache")
local SyncEngine = require("domain/sync_engine")
local DownloadQueue = require("domain/download_queue")
local PageStreamer = require("domain/page_streamer")
local ReaderBridge = require("domain/reader_bridge")
local Browser = require("ui/browser")
local Feedback = require("ui/feedback")
local Hub = require("ui/hub")
local Navigator = require("ui/navigator")
local QueueDialog = require("ui/queue_dialog")
local SettingsMenu = require("ui/settings_menu")
local StreamReader = require("ui/stream_reader")

local KomgaPlugin = WidgetContainer:extend{
    name = "komga",
    is_doc_only = false,
}

-- KOReader creates this plugin once for the file manager and again for every opened book. These
-- objects outlive each instance, so both sides always see the same queue, covers and cache.
local shared = {
    queue = nil,
    cover_cache = nil,
    quiet = false,           -- the current run was not asked for by the reader: no messages
    orphans_cleaned = false, -- the download folder is swept once per session
    return_to = nil,         -- book opened from the Komga screens: { file, active }. Closing it leads back to them
}

-- Queue being drained chapter by chapter from UIManager ticks: { batch, on_update, last_update }
local background_run = nil

-- Seconds between screen updates while a chapter is downloading.
local POPUP_UPDATE_EVERY = 1
local SCREEN_UPDATE_EVERY = 2

function KomgaPlugin:init()
    self.settings = Settings.open()
    self.cache = CacheStore.shared()
    shared.cover_cache = shared.cover_cache or CoverCache.new{
        max_mb = self.settings:get("cover_cache_max_mb", 64),
        max_files = self.settings:get("cover_cache_max_files", 500),
    }
    self.cover_cache = shared.cover_cache

    -- Only sweep orphan `.part` files once per session and only when Komga has an explicit download folder
    -- (prevents walking the entire `/mnt/onboard` storage tree on boot before Komga is configured).
    local explicit_dl_dir = self.settings:get("download_dir", "")
    local should_clean_orphans = (not shared.orphans_cleaned)
        and self.settings:isConfigured()
        and type(explicit_dl_dir) == "string" and explicit_dl_dir ~= ""
    if should_clean_orphans then
        shared.orphans_cleaned = true
    end

    self.client = nil
    self.sync_engine = SyncEngine.new{
        cache = self.cache,
        settings = self.settings,
    }
    if not shared.queue then
        shared.queue = DownloadQueue.new{
            cache = self.cache,
            cover_cache = self.cover_cache,
            cleanup_orphans = false,
            on_prevent_standby = function()
                if UIManager.preventStandby then pcall(UIManager.preventStandby, UIManager) end
            end,
            on_allow_standby = function()
                if UIManager.allowStandby then pcall(UIManager.allowStandby, UIManager) end
            end,
            on_wifi_disable = function()
                if NetworkMgr.turnOffWifi then
                    NetworkMgr:turnOffWifi()
                    if not shared.quiet then Feedback.info(_("Downloads finished. Wi-Fi is off.")) end
                end
            end,
        }
    end
    self.queue = shared.queue
    self.queue.settings = self.settings
    self.queue.sync_engine = self.sync_engine
    if should_clean_orphans and not self.queue.running then
        self.queue.orphans_cleaned = DownloadQueue.cleanupOrphanParts(explicit_dl_dir)
    end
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
    self.page_turned = false

    if self.ui and self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:onDispatcherRegisterActions()

    if self.ui and self.ui.document then
        self:_initInReader()
    else
        self:_initInFileManager()
    end

    logger.info("KomgaPlugin: initialized (orphans cleaned:", tostring(self.queue.orphans_cleaned or 0), ")")
end

-- The way back to Komga is kept from one of its chapters to the next, and dropped for any other book.
function KomgaPlugin:_initInReader()
    local pending, file = shared.return_to, self.ui.document.file
    if not pending then return end
    if pending.file == file or (pending.active and self.sync_engine:getBookIdForFile(file)) then
        pending.active = true
    else
        shared.return_to = nil
    end
end

-- A new file manager right after a book opened from Komga: show the hub again.
function KomgaPlugin:_initInFileManager()
    if not shared.return_to then return end
    shared.return_to = nil
    -- The file manager is not on screen yet. One tick more than the Visual Library, which may be coming
    -- back as well: Komga goes on top of it, as when it was opened from there.
    local function open()
        UIManager:nextTick(function()
            UIManager:nextTick(function()
                if not (self.closed or self.hub or self.navigator) then self:showBrowser() end
            end)
        end)
    end
    if self.ui and self.ui.registerPostInitCallback then
        self.ui:registerPostInitCallback(open)
    else
        open()
    end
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
        title = _("Komga: open"),
        general = true,
    })
    Dispatcher:registerAction("komga_offline_library", {
        category = "none",
        event = "KomgaOfflineLibrary",
        title = _("Komga: downloaded manga"),
        general = true,
    })
    Dispatcher:registerAction("komga_download_queue", {
        category = "none",
        event = "KomgaDownloadQueue",
        title = _("Komga: download queue"),
        general = true,
    })
    Dispatcher:registerAction("komga_sync_subscriptions", {
        category = "none",
        event = "KomgaSyncSubscriptions",
        title = _("Komga: sync subscriptions"),
        general = true,
    })
    Dispatcher:registerAction("komga_sync_push", {
        category = "none",
        event = "KomgaPushProgress",
        title = _("Komga: upload the reading position"),
        reader = true,
    })
    Dispatcher:registerAction("komga_sync_pull", {
        category = "none",
        event = "KomgaPullProgress",
        title = _("Komga: get the reading position"),
        reader = true,
    })
end

-- Backwards-compatible alias
KomgaPlugin.registerDispatcherActions = KomgaPlugin.onDispatcherRegisterActions

-- One tap opens the hub; long-press goes straight to the settings.
function KomgaPlugin:addToMainMenu(menu_items)
    menu_items.komga = {
        text = _("Komga Manga"),
        sorting_hint = "search",
        callback = function()
            self:showBrowser()
        end,
        hold_keep_menu_open = false,
        hold_callback = function()
            SettingsMenu.show(self)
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

-- "Connected" means joined to a network. A home server works without internet, so `isOnline` (which
-- resolves a public host name) is only a fallback for old KOReader versions.
function KomgaPlugin:isConnected()
    if NetworkMgr.isConnected then return NetworkMgr:isConnected() == true end
    if NetworkMgr.isOnline then return NetworkMgr:isOnline() == true end
    return true
end

-- Run `fn` with a network connection, turning the Wi-Fi on (or asking to) when needed.
-- Offline screens (hub, downloaded manga, local continue reading) never call this.
function KomgaPlugin:runOnline(fn)
    if type(fn) ~= "function" then return end
    if self:isConnected() then
        fn()
    elseif NetworkMgr.runWhenConnected then
        NetworkMgr:runWhenConnected(fn)
    elseif NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(fn)
    else
        fn()
    end
end

function KomgaPlugin:openBookFile(filepath)
    if type(filepath) ~= "string" or filepath == "" then return end
    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI and ReaderUI.showReader then
        -- "Continue with the next chapter" inside a book opened elsewhere must not lead to Komga later.
        local in_reader = self.ui and self.ui.document
        if self.hub or self.navigator or not in_reader or shared.return_to then
            shared.return_to = { file = filepath, active = false }
        end
        -- The Komga screens would stay on top of the book.
        Hub.closeFor(self)
        Navigator.closeFor(self)
        ReaderUI:showReader(filepath)
    end
end

function KomgaPlugin:openStreamReader(book, opts)
    self:runOnline(function()
        StreamReader.open(self, book, opts)
    end)
end

-- Popup text while downloading. Always four short lines, so the popup keeps its size.
function KomgaPlugin.downloadPopupText(item, metrics)
    local index = metrics and metrics.current_index or 1
    local total = metrics and metrics.total_items or 1
    local state
    if metrics and (metrics.item_bytes or 0) > 0 then
        local parts = {}
        if (metrics.item_total or 0) > 0 then
            parts[1] = string.format("%d %%", math.min(100, math.floor(metrics.item_bytes * 100 / metrics.item_total)))
        else
            parts[1] = Messages.size(metrics.item_bytes)
        end
        parts[2] = metrics.speed_text
        state = table.concat(parts, " · ")
    else
        state = _("Connecting…")
    end
    return table.concat({
        L10n.f("Downloading %1 of %2", index, total),
        Messages.shorten(QueueDialog.itemTitle(item), 30),
        state,
        _("Tap to stop after this chapter"),
    }, "\n")
end

-- Download what is pending.
-- opts:
--   open_book_id  download only this chapter and open it
--   background    no popup: one chapter per UI tick, `on_update` redraws the queue screen
--   quiet         like background and without any message at all (chapters downloaded ahead)
function KomgaPlugin:startQueueRunner(on_update, opts)
    opts = opts or {}
    if not opts.skip_space_check then
        local space_ok, _avail_mb, space_err = self.queue:checkStorageSpace()
        if not space_ok then
            if not opts.quiet then Feedback.error(space_err, 6) end
            return
        end
    end
    if opts.quiet then
        -- Never restart a queue the reader paused on purpose.
        if self:isConnected() and not self.queue.paused then self:_runInBackground(on_update, true) end
    elseif opts.background then
        self:runOnline(function() self:_runInBackground(on_update, false) end)
    else
        self:runOnline(function() self:_runWithPopup(on_update, opts) end)
    end
end

-- Let `on_update` follow a download that is already running in the background.
function KomgaPlugin:followQueue(on_update)
    if background_run then background_run.on_update = on_update end
end

function KomgaPlugin:_runInBackground(on_update, quiet)
    if background_run then
        background_run.on_update = on_update or background_run.on_update
        return
    end
    local queue = self.queue
    local run = { on_update = on_update, last_update = 0 }
    local function update()
        if run.on_update then pcall(run.on_update) end
    end
    run.batch = queue:beginBatch{
        on_item_start = update,
        -- Called from inside LuaSocket's C code: repaint directly, never yield.
        on_progress = function()
            local now = os.time()
            if run.on_update and now - run.last_update >= SCREEN_UPDATE_EVERY then
                run.last_update = now
                update()
                UIManager:forceRePaint()
            end
            return true
        end,
    }
    if not run.batch then return end
    background_run = run
    shared.quiet = quiet

    local function step()
        if background_run ~= run then return end -- a popup download took over
        local more = self:isConnected() and queue:stepBatch(run.batch)
        if more then
            update()
            UIManager:scheduleIn(0.2, step)
            return
        end
        background_run = nil
        local stats = queue:finishBatch(run.batch)
        update()
        self:_refreshHub()
        if stats.error and not quiet then Feedback.error(stats.error, 6) end
    end
    UIManager:scheduleIn(0.1, step)
end

function KomgaPlugin:_runWithPopup(on_update, opts)
    local queue = self.queue
    if background_run then
        -- Between ticks nothing is being transferred, so the batch can be handed over safely.
        local batch = background_run.batch
        background_run = nil
        queue:finishBatch(batch)
    end
    if queue.running then return end
    shared.quiet = false

    Trapper:wrap(function()
        local only_id = opts.open_book_id
        local last_update, last_metrics = os.time(), nil
        local stopped_item

        -- Between chapters: these two may yield, which is when a tap on the popup is noticed.
        local function checkTap(item, metrics)
            if stopped_item then return end
            if Trapper:info(KomgaPlugin.downloadPopupText(item, metrics)) == false then
                stopped_item = item
                queue:cancelItem(item.book_id)
                if not only_id then queue:pause() end
            end
        end

        Trapper:setPausedText(only_id and _("Stop this download?")
            or _("Stop downloading?\nWhat is left stays in the queue."), _("Stop"), _("Continue"))
        local stats = queue:runAll({
            on_item_start = function(item)
                local previous = last_metrics
                checkTap(item, {
                    current_index = previous and previous.current_index + 1 or 1,
                    total_items = previous and previous.total_items or (only_id and 1 or queue:getStats().active),
                })
                if on_update then pcall(on_update) end
            end,
            -- Called from inside LuaSocket's C code: skip the dismiss check, it would yield and crash.
            on_progress = function(item, _bytes, _total, metrics)
                last_metrics = metrics or last_metrics
                local now = os.time()
                if now - last_update >= POPUP_UPDATE_EVERY then
                    last_update = now
                    Trapper:info(KomgaPlugin.downloadPopupText(item, metrics), true, true)
                end
                return true
            end,
            on_item_done = function(item)
                if not only_id then checkTap(item, last_metrics) end
                if on_update then pcall(on_update) end
            end,
        }, only_id)
        Trapper:reset()

        -- Stopping keeps the interrupted chapter in line with the rest.
        if stopped_item and stopped_item.status == "cancelled" and not only_id then
            stopped_item.status = "paused"
            stopped_item.error = nil
            queue:_persist()
        end
        if on_update then pcall(on_update) end
        self:_refreshHub()
        self:_reportDownload(stats, stopped_item ~= nil, only_id)
    end)
end

-- The hub shows the state of the queue: redraw it once a run is over.
function KomgaPlugin:_refreshHub()
    if self.hub then self.hub:refresh() end
end

function KomgaPlugin:_reportDownload(stats, stopped, only_id)
    if only_id then
        local path = self.cache:getLocalPath(only_id)
        if path then
            self:openBookFile(path)
        elseif not stopped then
            local item = self.queue:getItem(only_id)
            Feedback.error(item and item.error or stats.error)
        end
        return
    end
    local done = (stats.outcome.done or 0) + (stats.outcome.skipped or 0)
    local failed = stats.outcome.failed or 0
    if stats.error then
        Feedback.error(stats.error, 6)
    elseif stopped then
        Feedback.info(L10n.f("Downloads paused. Left in the queue: %1", stats.active))
    elseif failed > 0 then
        Feedback.info(L10n.f("Downloaded: %1 · Failed: %2\nOpen the download queue to retry.", done, failed), 5)
    else
        Feedback.info(L10n.f("Downloaded: %1", done))
    end
end

-- Send reading positions saved while there was no connection.
function KomgaPlugin:uploadPendingProgress(on_done)
    if Feedback.needsServer(self) then return end
    Feedback.load(self, _("Uploading your progress…"), function()
        return self.sync_engine:flushDirtyQueue()
    end, function(res)
        if res.failed > 0 then
            Feedback.info(L10n.f("Uploaded: %1 · Pending: %2", res.flushed, res.remaining))
        else
            Feedback.info(L10n.f("Uploaded: %1", res.flushed))
        end
        if on_done then on_done() end
    end)
end

-- Look for new unread chapters of every subscribed series, tidy up old ones and download the rest.
function KomgaPlugin:syncSubscriptions(opts)
    opts = opts or {}
    if Feedback.needsServer(self) then return end
    local sub_ids = self.cache:getSubscribedSeriesIds()
    if #sub_ids == 0 then
        Feedback.info(_("You are not subscribed to any series.\nLong-press a series and choose “Subscribe”."), 4)
        return
    end
    local space_ok, _avail_mb, space_err = self.queue:checkStorageSpace()
    if not space_ok then
        Feedback.error(space_err, 6)
        return
    end

    self:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(L10n.f("Looking for new chapters\n%1 of %2 · %3", 1, #sub_ids, "…"))
            local res, err = self.queue:syncAllSubscriptions({
                enqueue_only = true,
                skip_space_check = true,
                current_book_id = self.current_book_id,
                on_series_sync = function(series, idx, total)
                    return Trapper:info(L10n.f("Looking for new chapters\n%1 of %2 · %3",
                        idx, total, Messages.shorten(series.title or "", 24)))
                end,
            })
            Trapper:clear()
            if opts.on_update then pcall(opts.on_update) end
            if not res then
                Feedback.error(err)
            elseif res.synced == 0 and res.failed > 0 then
                Feedback.error(res.errors[1])
            elseif res.added > 0 then
                UIManager:nextTick(function()
                    self:startQueueRunner(opts.on_update, { skip_space_check = true })
                end)
            elseif not res.cancelled then
                local lines = { _("There are no new chapters.") }
                if res.failed > 0 then lines[#lines + 1] = L10n.f("Series that could not be checked: %1", res.failed) end
                if res.cleaned > 0 then lines[#lines + 1] = L10n.f("Finished chapters deleted: %1", res.cleaned) end
                Feedback.info(table.concat(lines, "\n"))
            end
        end)
    end)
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
        Feedback.info(_("This book does not come from Komga."))
        return true
    end
    local page = self:_currentPage()
    local total = self:_totalPages()
    local ok, err = self.sync_engine:pushProgress(self.current_book_id, page, total)
    if ok and err == "already_completed" then
        Feedback.info(_("Komga already has this chapter as read."))
    elseif ok then
        Feedback.info(L10n.f("Position saved in Komga: page %1 of %2.", page, total), 2)
    elseif err == "queued_offline" then
        Feedback.info(_("No connection: it will be sent later."))
    else
        logger.warn("Komga: progress upload failed:", tostring(err))
        Feedback.info(Messages.error(err) .. "\n" .. _("It will be sent later."))
    end
    return true
end

function KomgaPlugin:onKomgaPullProgress()
    if not self.current_book_id then
        Feedback.info(_("This book does not come from Komga."))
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
    local res, err = self.sync_engine:pullProgress(self.current_book_id, self:_currentPage(),
        { manual = manual, quick = not manual })
    if not res then
        if manual then Feedback.error(err) end
        return
    end
    if res.action == "jump" and res.remote_page then
        UIManager:broadcastEvent(Event:new("GotoPage", res.remote_page))
        if manual then Feedback.info(L10n.f("Page %1", res.remote_page), 2) end
    elseif res.action == "prompt" and res.remote_page then
        self.pull_prompt = ConfirmBox:new{
            text = L10n.f("Komga has you on page %1 and this device on page %2.\nGo to page %1?",
                res.remote_page, res.local_page),
            ok_text = _("Go"),
            cancel_text = _("Stay here"),
            ok_callback = function()
                UIManager:broadcastEvent(Event:new("GotoPage", res.remote_page))
            end,
        }
        UIManager:show(self.pull_prompt)
    elseif manual then
        Feedback.info(_("You are already on the page saved in Komga."), 2)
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
    self.page_turned = false
    self.cache:recordLastOpened(book_id)
    self.cache:flush()

    -- 1. Auto-Manga Mode (RTL + PReader Manga Mode broadcast)
    self.reader_bridge:applyAutoMangaMode(self.ui, book_id)

    -- 2. Once the page is on screen: get the position, and download ahead for those who asked for it
    UIManager:scheduleIn(1.5, function()
        if self.current_book_id ~= book_id then return end
        local is_online = self.client ~= nil and self:isConnected()
        if is_online then
            pcall(self._pullProgress, self, false)
        end
        local prefetch_n = self.settings:get("auto_prefetch_next", 0)
        if prefetch_n > 0 then
            local pref = self.reader_bridge:prefetchNextChapters(book_id, prefetch_n, is_online)
            if pref.queued > 0 and is_online then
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
        if self.last_page and tonumber(pageno) ~= self.last_page then self.page_turned = true end
        self.last_page = tonumber(pageno)
        self.last_total_pages = self:_totalPages()
    end
end

-- Send the position, but only when pages were turned: just opening a book must not move it on the server.
function KomgaPlugin:_pushIfRead()
    if not self.current_book_id or not self.page_turned then return end
    if not self.settings:get("use_komga_sync", true) then return end
    self.page_turned = false
    pcall(self.sync_engine.pushProgress, self.sync_engine, self.current_book_id,
        self:_currentPage(), self:_totalPages(), { quick = true })
end

function KomgaPlugin:onCloseDocument()
    if not self.current_book_id then return end
    local book_id = self.current_book_id
    self:_pushIfRead()
    -- "Go to page N?" means nothing without the book.
    if self.pull_prompt then UIManager:close(self.pull_prompt) end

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

-- The file manager or reader below is going away: its Komga screens must not outlive it.
function KomgaPlugin:onCloseWidget()
    self.closed = true
    Hub.closeFor(self)
    Navigator.closeFor(self)
end

function KomgaPlugin:onSuspend()
    self:_pushIfRead()
end

function KomgaPlugin:onEndOfBook()
    if not self.current_book_id then return end
    local book_id = self.current_book_id
    local total = self:_totalPages()

    if self.settings:get("use_komga_sync", true) then
        pcall(self.sync_engine.pushProgress, self.sync_engine, book_id, math.max(1, total), total,
            { completed = true, quick = true })
        self.page_turned = false
    end

    local is_online = self.client ~= nil and self:isConnected()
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
            Feedback.info(_("The next chapter is not downloaded and there is no connection."))
        end
    end

    if self.settings:get("skip_end_of_book_prompt", false) and next_local then
        openOrDownloadNext()
        return true
    end

    UIManager:show(ConfirmBox:new{
        text = L10n.f("Chapter finished.\nContinue with “%1”?", Messages.chapterLabel(next_book)),
        ok_text = next_local and _("Continue") or _("Download and open"),
        cancel_text = _("Stay here"),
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
