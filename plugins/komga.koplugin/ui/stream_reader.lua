-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — On-Demand Fullscreen Page Stream Reader
-- Streams manga pages directly from Komga without downloading the full CBZ:
--   - Bounded LRU disk page cache via PageStreamer (32 MB / 40 pages default)
--   - Non-blocking next-2/3 page prefetch
--   - RTL / LTR tap & swipe navigation + page jump + HUD menu
--   - Two-way Komga read-progress sync (PATCH /api/v1/books/{id}/read-progress) on page turn & close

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
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local SpinWidget = require("ui/widget/spinwidget")
local TextWidget = require("ui/widget/textwidget")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template

local L10n = require("common/l10n")
local _ = L10n.t

local StreamReader = InputContainer:extend{
    plugin = nil,
    book = nil,
    series = nil,
    all_books = nil,
    pages = nil,
    current_page = 1,
    is_rtl = true,
    on_close = nil,
}

function StreamReader:init()
    self.dimen = Device.screen:getSize()
    self.covers_fullscreen = true
    self.total_pages = type(self.pages) == "table" and #self.pages or 0
    self.current_page = math.max(1, math.min(self.total_pages, tonumber(self.current_page) or 1))
    self._closed = false
    self._last_synced_page = 0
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

    self:showPage(self.current_page, true)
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
    self._closed = true
    self:_cancelPrefetch()
    self:_syncCurrentProgress(true)
    UIManager:close(self)
    if type(self.on_close) == "function" then
        pcall(self.on_close)
    end
end

function StreamReader:onCloseWidget()
    self._closed = true
    self:_cancelPrefetch()
    self:_syncCurrentProgress(true)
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

function StreamReader:_syncCurrentProgress(force)
    if not self.plugin or not self.plugin.page_streamer or not self.book then return end
    if self.plugin.settings and not self.plugin.settings:get("use_komga_sync", true) then return end
    if not force and self._last_synced_page == self.current_page then return end

    local completed = (self.total_pages > 0 and self.current_page >= self.total_pages) or false
    self._last_synced_page = self.current_page
    pcall(self.plugin.page_streamer.syncProgress, self.plugin.page_streamer,
        self.book.id, self.current_page, self.total_pages, { completed = completed })
end

function StreamReader:showPage(page_num, is_initial)
    if self._closed or self.total_pages <= 0 then return end
    local target = math.max(1, math.min(self.total_pages, math.floor(tonumber(page_num) or 1)))
    local streamer = self.plugin.page_streamer
    local page_path, meta_or_err = streamer:getPagePath(self.book.id, target, { pages = self.pages })

    if not page_path then
        UIManager:show(InfoMessage:new{
            text = T(_("Failed to stream page %1: %2"), target, tostring(meta_or_err)),
            timeout = 3,
        })
        return
    end

    self.current_page = target
    local Screen = Device.screen
    local sw, sh = Screen:getWidth(), Screen:getHeight()

    local img = ImageWidget:new{
        file = page_path,
        width = sw,
        height = sh,
        scale_factor = 0,
        autoscale = true,
    }

    local dir_tag = self.is_rtl and "RTL" or "LTR"
    local pill_text = string.format(" %d/%d • %s ", self.current_page, self.total_pages, dir_tag)
    local pill = FrameContainer:new{
        bordersize = math.max(1, Screen:scaleBySize(1)),
        padding = Screen:scaleBySize(2),
        background = Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = pill_text,
            face = Font:getFace("smallinfofont", 11),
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
            img,
        },
    }

    local orig_paint = frame.paintTo
    frame.paintTo = function(this, bb, x, y)
        orig_paint(this, bb, x, y)
        local psz = pill:getSize()
        local margin = Screen:scaleBySize(6)
        pill:paintTo(bb, x + sw - psz.w - margin, y + sh - psz.h - margin)
    end

    self[1] = frame
    self._page_turns_since_gc = self._page_turns_since_gc + 1
    local refresh_mode = (is_initial or self._page_turns_since_gc >= 8) and "full" or "partial"
    if self._page_turns_since_gc >= 8 then
        self._page_turns_since_gc = 0
    end
    UIManager:setDirty(self, refresh_mode)

    -- Sync progress on page turn (always on last page or every page)
    self:_syncCurrentProgress(self.current_page >= self.total_pages)
    self:_schedulePrefetch()
end

function StreamReader:nextPage()
    if self.current_page < self.total_pages then
        self:showPage(self.current_page + 1)
        return
    end

    -- Reached end of chapter: mark completed and offer next chapter stream!
    self:_syncCurrentProgress(true)
    local next_book = self.plugin.reader_bridge and self.plugin.reader_bridge:resolveNextBook(self.book.id, true)
    if next_book then
        UIManager:show(ConfirmBox:new{
            text = T(_("Open next chapter: %1?"), next_book.title or ("#" .. tostring(next_book.number))),
            ok_text = _("Next Chapter (Stream)"),
            ok_callback = function()
                local plugin = self.plugin
                local series = self.series
                local all_books = self.all_books
                local on_close = self.on_close
                self:closeReader()
                StreamReader.open(plugin, next_book, {
                    series = series,
                    all_books = all_books,
                    is_rtl = self.is_rtl,
                    on_close = on_close,
                })
            end,
        })
    else
        UIManager:show(InfoMessage:new{
            text = _("No next chapter available."),
            timeout = 2,
        })
    end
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
    local spin = SpinWidget:new{
        title_text = _("Jump to Page"),
        value = self.current_page,
        value_min = 1,
        value_max = math.max(1, self.total_pages),
        value_step = 1,
        ok_text = _("Jump"),
        callback = function(w)
            self:showPage(w.value)
        end,
    }
    UIManager:show(spin)
end

function StreamReader:showHudMenu()
    local dlg
    local title_str = string.format("%s — %s",
        (self.book.title ~= "" and self.book.title) or ("#" .. tostring(self.book.number)),
        T(_("Page %1 / %2"), self.current_page, self.total_pages))

    local rows = {
        {{
            text = _("Jump to Page…"),
            callback = function()
                UIManager:close(dlg)
                self:promptJumpPage()
            end,
        }},
        {{
            text = self.is_rtl and _("Switch to Left-to-Right") or _("Switch to Right-to-Left (Manga)"),
            callback = function()
                UIManager:close(dlg)
                self.is_rtl = not self.is_rtl
                self:showPage(self.current_page)
            end,
        }},
        {{
            text = _("Next Chapter (Stream)"),
            callback = function()
                UIManager:close(dlg)
                local next_book = self.plugin.reader_bridge
                    and self.plugin.reader_bridge:resolveNextBook(self.book.id, true)
                if not next_book then
                    UIManager:show(InfoMessage:new{ text = _("No next chapter available."), timeout = 2 })
                    return
                end
                local plugin = self.plugin
                local series = self.series
                local all_books = self.all_books
                local is_rtl = self.is_rtl
                local on_close = self.on_close
                self:closeReader()
                StreamReader.open(plugin, next_book, {
                    series = series,
                    all_books = all_books,
                    is_rtl = is_rtl,
                    on_close = on_close,
                })
            end,
        }},
        {{
            text = _("Download Full Chapter Locally"),
            callback = function()
                UIManager:close(dlg)
                local plugin = self.plugin
                local book = self.book
                local all_books = self.all_books or { book }
                self:closeReader()
                local summary, err = plugin.queue:enqueueBooks({ book }, all_books)
                if not summary then
                    UIManager:show(InfoMessage:new{ text = T(_("Error: %1"), tostring(err)), timeout = 3 })
                    return
                end
                plugin:startQueueRunner(nil, { open_book_id = book.id })
            end,
        }},
        {{
            text = _("Close Stream Reader"),
            callback = function()
                UIManager:close(dlg)
                self:closeReader()
            end,
        }},
        {{
            text = _("Cancel"),
            callback = function() UIManager:close(dlg) end,
        }},
    }

    dlg = ButtonDialog:new{
        title = title_str,
        buttons = rows,
    }
    UIManager:show(dlg)
end

-- Open a Komga book directly in fullscreen On-Demand StreamReader!
function StreamReader.open(plugin, book, opts)
    opts = opts or {}
    if not plugin or not plugin.client or not plugin.page_streamer then
        UIManager:show(InfoMessage:new{ text = _("Komga server not configured."), timeout = 3 })
        return
    end
    if type(book) ~= "table" or type(book.id) ~= "string" or book.id == "" then
        return
    end

    Trapper:wrap(function()
        Trapper:info(T(_("Streaming page %1/%2…"), 1, math.max(1, tonumber(book.pagesCount) or 1)))
        local pages, err = plugin.page_streamer:loadBookPages(book.id)
        Trapper:clear()
        if not pages then
            UIManager:show(InfoMessage:new{
                text = T(_("Failed to load page list: %1"), tostring(err)),
                timeout = 4,
            })
            return
        end
        if #pages == 0 then
            UIManager:show(InfoMessage:new{
                text = _("This book has no streamable image pages."),
                timeout = 3,
            })
            return
        end

        local start_page = tonumber(opts.page)
        if not start_page then
            if book.inProgress and tonumber(book.page) and book.page > 0 and book.page <= #pages then
                start_page = book.page
            else
                start_page = 1
            end
        end

        local is_rtl = opts.is_rtl
        if is_rtl == nil then
            is_rtl = plugin.reader_bridge and plugin.reader_bridge:shouldUseMangaMode(book.id) or false
        end

        local reader = StreamReader:new{
            plugin = plugin,
            book = book,
            series = opts.series,
            all_books = opts.all_books,
            pages = pages,
            current_page = start_page,
            is_rtl = is_rtl,
            on_close = opts.on_close,
        }
        UIManager:show(reader)
    end)
end

return StreamReader
