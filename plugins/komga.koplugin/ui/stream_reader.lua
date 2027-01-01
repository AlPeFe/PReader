-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Online Reader (page by page, without downloading the chapter)
--   - The first page is loaded BEFORE the reader is shown; if it fails, a dialog offers what to do.
--   - Bounded page cache on disk (PageStreamer) and next pages loaded ahead between taps.
--   - Progress is sent only after a real page turn (a few seconds after the last one) and once when
--     closing. Opening a chapter never changes anything on the server, and a chapter already read
--     never goes back to "in progress".

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local SpinWidget = require("ui/widget/spinwidget")
local TextWidget = require("ui/widget/textwidget")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local L10n = require("common/l10n")
local _ = L10n.t
local Feedback = require("ui/feedback")
local Messages = require("common/messages")

-- Seconds without turning pages before the position is sent.
local SYNC_DELAY = 3

local StreamReader = InputContainer:extend{
    plugin = nil,
    book = nil,
    series = nil,
    all_books = nil,
    pages = nil,
    first_page_path = nil, -- already loaded file of current_page
    covers_fullscreen = true,
    current_page = 1,
    is_rtl = true,
    on_close = nil,
}

function StreamReader:init()
    self.dimen = Device.screen:getSize()
    self.total_pages = type(self.pages) == "table" and #self.pages or 0
    self.current_page = math.max(1, math.min(self.total_pages, tonumber(self.current_page) or 1))
    self._closed = false
    self._page_turned = false
    self._unsent_page = nil
    self._sync_task = nil
    self._page_turns_since_gc = 0
    self._prefetch_task = nil

    self.ges_events = {
        StreamTap = {
            GestureRange:new{
                ges = "tap",
                range = self.dimen,
            },
        },
        StreamSwipe = {
            GestureRange:new{
                ges = "swipe",
                range = self.dimen,
            },
        },
    }

    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back } },
            NextPageKey = { { Device.input.group.PgFwd } },
            PrevPageKey = { { Device.input.group.PgBack } },
        }
    end

    if self.plugin and self.plugin.cache and self.book and self.book.id then
        self.plugin.cache:recordLastOpened(self.book.id)
        self.plugin.cache:flush()
    end

    self:_draw(self.first_page_path, true)
    self:_schedulePrefetch()
end

function StreamReader:onNextPageKey()
    self:nextPage()
    return true
end

function StreamReader:onPrevPageKey()
    self:prevPage()
    return true
end

function StreamReader:onClose()
    self:closeReader()
    return true
end

function StreamReader:closeReader()
    if self._closed then return end
    UIManager:close(self) -- onCloseWidget does the clean-up
    if type(self.on_close) == "function" then
        pcall(self.on_close)
    end
end

function StreamReader:onCloseWidget()
    if self._closed then return end
    self._closed = true
    self:_cancelPrefetch()
    self:_flushProgress()
    if self[1] and self[1].free then self[1]:free() end
    UIManager:setDirty(nil, "full")
end

-- The device goes to sleep: send the position now, the timer would not fire.
function StreamReader:onSuspend()
    self:_flushProgress()
end

function StreamReader:_cancelPrefetch()
    if self._prefetch_task then
        UIManager:unschedule(self._prefetch_task)
        self._prefetch_task = nil
    end
end

function StreamReader:_schedulePrefetch()
    self:_cancelPrefetch()
    if self._closed or not self.plugin or not self.plugin.page_streamer then return end
    local prefetch_n = self.plugin.settings and self.plugin.settings:get("stream_prefetch_pages", 2) or 2
    if prefetch_n <= 0 then return end

    local book_id = self.book.id
    local cur = self.current_page
    local tot = self.total_pages
    local pages = self.pages

    self._prefetch_task = function()
        self._prefetch_task = nil
        if self._closed then return end
        pcall(self.plugin.page_streamer.prefetchPages, self.plugin.page_streamer, book_id, cur, tot, prefetch_n, {
            pages = pages,
            is_cancelled = function() return self._closed end,
        })
    end
    UIManager:scheduleIn(0.15, self._prefetch_task)
end

-- Called after a real page turn: wait until the reader settles on a page.
function StreamReader:_scheduleSync()
    self._page_turned = true
    self._unsent_page = self.current_page
    if self._sync_task then UIManager:unschedule(self._sync_task) end
    self._sync_task = function()
        self._sync_task = nil
        self:_flushProgress()
    end
    UIManager:scheduleIn(SYNC_DELAY, self._sync_task)
end

-- Send the pending position, if there is one. Without page turns there is nothing to send.
function StreamReader:_flushProgress()
    if self._sync_task then
        UIManager:unschedule(self._sync_task)
        self._sync_task = nil
    end
    local page = self._unsent_page
    if not page or not self._page_turned then return end
    self._unsent_page = nil
    if not self.plugin or not self.plugin.page_streamer or not self.book then return end
    if self.plugin.settings and not self.plugin.settings:get("use_komga_sync", true) then return end

    local completed = self.total_pages > 0 and page >= self.total_pages
    if self.book.completed and not completed then return end
    if completed then self.book.completed = true end
    pcall(self.plugin.page_streamer.syncProgress, self.plugin.page_streamer,
        self.book.id, page, self.total_pages, { completed = completed, quick = true })
end

-- Go to a page. On failure the current page stays on screen.
function StreamReader:showPage(page_num)
    if self._closed or self.total_pages <= 0 then return end
    local target = math.max(1, math.min(self.total_pages, math.floor(tonumber(page_num) or 1)))
    local page_path, err = self.plugin.page_streamer:getPagePath(self.book.id, target, { pages = self.pages })
    if not page_path then
        Feedback.error(err)
        return
    end
    local turned = target ~= self.current_page
    self.current_page = target
    self:_draw(page_path, false)
    if turned then self:_scheduleSync() end
    self:_schedulePrefetch()
end

function StreamReader:_draw(page_path, is_initial)
    local Screen = Device.screen
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local previous = self[1]

    local pill = FrameContainer:new{
        bordersize = math.max(1, Screen:scaleBySize(1)),
        padding = Screen:scaleBySize(2),
        background = Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = string.format(" %d/%d ", self.current_page, self.total_pages),
            face = Font:getFace("smallinfofont", 12),
            fgcolor = Blitbuffer.COLOR_BLACK,
            bold = true,
        },
    }
    local frame = FrameContainer:new{
        width = sw,
        height = sh,
        padding = 0,
        margin = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            ImageWidget:new{
                file = page_path,
                width = sw,
                height = sh,
                scale_factor = 0,
                -- Full pages are several MB each: they must not push everything else out of the RAM cache.
                file_do_cache = false,
            },
        },
    }
    local paint_frame = frame.paintTo
    frame.paintTo = function(this, bb, x, y)
        paint_frame(this, bb, x, y)
        local size = pill:getSize()
        local margin = Screen:scaleBySize(6)
        pill:paintTo(bb, x + sw - size.w - margin, y + sh - size.h - margin)
    end

    self[1] = frame
    if previous and previous.free then previous:free() end
    self._page_turns_since_gc = self._page_turns_since_gc + 1
    local full = is_initial or self._page_turns_since_gc >= 8
    if full then self._page_turns_since_gc = 0 end
    UIManager:setDirty(self, full and "full" or "partial")
end

function StreamReader:_openNext(next_book)
    local plugin, opts = self.plugin, {
        series = self.series,
        all_books = self.all_books,
        is_rtl = self.is_rtl,
        on_close = self.on_close,
        page = 1,
    }
    if next_book.inProgress then opts.page = nil end
    self.on_close = nil -- the next chapter reports back when it is closed
    self:closeReader()
    local local_path = plugin.cache and plugin.cache:getLocalPath(next_book.id)
    if local_path then
        plugin:openBookFile(local_path)
    else
        plugin:openStreamReader(next_book, opts)
    end
end

function StreamReader:_findNext()
    local bridge = self.plugin.reader_bridge
    return bridge and bridge:resolveNextBook(self.book.id, true) or nil
end

function StreamReader:nextPage()
    if self.current_page < self.total_pages then
        self:showPage(self.current_page + 1)
        return
    end
    -- Past the last page: the chapter is finished.
    if not self.book.completed then
        self._page_turned = true
        self._unsent_page = self.current_page
        self:_flushProgress()
    end
    local next_book = self:_findNext()
    if not next_book then
        Feedback.info(_("This is the last chapter."))
        return
    end
    UIManager:show(ConfirmBox:new{
        text = L10n.f("Chapter finished.\nContinue with “%1”?", Messages.chapterLabel(next_book)),
        ok_text = _("Continue"),
        cancel_text = _("Stay here"),
        ok_callback = function() self:_openNext(next_book) end,
    })
end

function StreamReader:prevPage()
    if self.current_page > 1 then
        self:showPage(self.current_page - 1)
    end
end

function StreamReader:onStreamTap(_arg, ges)
    if not ges or not ges.pos then return false end
    local sw = Device.screen:getWidth()
    local x = ges.pos.x
    if x < sw * 0.35 then
        if self.is_rtl then self:nextPage() else self:prevPage() end
    elseif x > sw * 0.65 then
        if self.is_rtl then self:prevPage() else self:nextPage() end
    else
        self:showHudMenu()
    end
    return true
end

function StreamReader:onStreamSwipe(_arg, ges)
    if not ges or not ges.direction then return false end
    local d = ges.direction
    if d == "east" then
        if self.is_rtl then self:nextPage() else self:prevPage() end
        return true
    elseif d == "west" then
        if self.is_rtl then self:prevPage() else self:nextPage() end
        return true
    elseif d == "south" then
        self:showHudMenu()
        return true
    end
    return false
end

function StreamReader:promptJumpPage()
    UIManager:show(SpinWidget:new{
        title_text = _("Go to page"),
        value = self.current_page,
        value_min = 1,
        value_max = math.max(1, self.total_pages),
        value_step = 1,
        value_hold_step = 10,
        ok_text = _("Go"),
        callback = function(spin) self:showPage(spin.value) end,
    })
end

function StreamReader:showHudMenu()
    local title = Messages.chapterLabel(self.book) .. " · "
        .. L10n.f("Page %1 of %2", self.current_page, self.total_pages)
    Feedback.menu(title, {
        {
            { text = _("Go to page…"), callback = function() self:promptJumpPage() end },
            { text = _("Next chapter"), callback = function()
                local next_book = self:_findNext()
                if next_book then
                    self:_openNext(next_book)
                else
                    Feedback.info(_("This is the last chapter."))
                end
            end },
        },
        {
            {
                text = self.is_rtl and _("Read left to right") or _("Read right to left"),
                callback = function() self.is_rtl = not self.is_rtl end,
            },
            { text = _("Download chapter"), callback = function()
                local plugin, book, all_books = self.plugin, self.book, self.all_books
                self:closeReader()
                StreamReader.downloadInstead(plugin, book, all_books)
            end },
        },
        { { text = _("Leave the chapter"), callback = function() self:closeReader() end } },
    })
end

function StreamReader.downloadInstead(plugin, book, all_books)
    local summary, err = plugin.queue:enqueueBooks({ book }, all_books or { book })
    if not summary then
        Feedback.error(err)
        return
    end
    plugin:startQueueRunner(nil, { open_book_id = book.id })
end

-- Nothing could be shown: say why and offer a way forward instead of leaving a dead screen.
local function showOpenFailure(plugin, book, opts, reason)
    local dialog
    local function choose(callback)
        return function()
            UIManager:close(dialog)
            if callback then callback() end
        end
    end
    dialog = ButtonDialog:new{
        title = L10n.f("“%1” could not be opened.", Messages.chapterLabel(book)) .. "\n" .. reason,
        title_align = "center",
        buttons = {{
            { text = _("Retry"), callback = choose(function() plugin:openStreamReader(book, opts) end) },
            { text = _("Download"), callback = choose(function()
                StreamReader.downloadInstead(plugin, book, opts.all_books)
            end) },
            { text = _("Close"), callback = choose() },
        }},
    }
    UIManager:show(dialog)
end

local function firstPageFor(book, opts, total)
    local page = tonumber(opts.page)
    if not page and book.inProgress and not book.completed then page = tonumber(book.page) end
    if not page or page < 1 or page > total then return 1 end
    return math.floor(page)
end

-- Open a Komga chapter online. opts: { series, all_books, page, is_rtl, on_close }
function StreamReader.open(plugin, book, opts)
    opts = opts or {}
    if type(book) ~= "table" or type(book.id) ~= "string" or book.id == "" then return end
    if Feedback.needsServer(plugin) or not plugin.page_streamer then return end

    Trapper:wrap(function()
        Trapper:info(L10n.f("Opening “%1”…", Messages.chapterLabel(book)))
        local streamer = plugin.page_streamer
        local pages, err = streamer:loadBookPages(book.id)
        local start_page, first_path
        if pages and #pages > 0 then
            start_page = firstPageFor(book, opts, #pages)
            first_path, err = streamer:getPagePath(book.id, start_page, { pages = pages })
        end

        if not first_path then
            local reason
            if pages and #pages == 0 then
                reason = _("This chapter can't be read online. Download it instead.")
            else
                logger.warn("Komga: online reading failed:", tostring(err))
                reason = Messages.error(err)
            end
            Trapper:clear()
            showOpenFailure(plugin, book, opts, reason)
            return
        end

        local is_rtl = opts.is_rtl
        if is_rtl == nil then
            is_rtl = plugin.reader_bridge and plugin.reader_bridge:shouldUseMangaMode(book.id) or false
        end
        UIManager:show(StreamReader:new{
            plugin = plugin,
            book = book,
            series = opts.series,
            all_books = opts.all_books,
            pages = pages,
            current_page = start_page,
            first_page_path = first_path,
            is_rtl = is_rtl,
            on_close = opts.on_close,
        })
        Trapper:clear()
    end)
end

return StreamReader
