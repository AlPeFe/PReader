-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Bulk Download Dialogs
-- Checks free space, asks before anything big (chapter count + free space) and starts the queue.

local ConfirmBox = require("ui/widget/confirmbox")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")

local L10n = require("common/l10n")
local _ = L10n.t
local Feedback = require("ui/feedback")
local Messages = require("common/messages")
local Selection = require("domain/selection")

local Downloads = {}

-- Ask before queueing at least this many chapters at once.
Downloads.CONFIRM_FROM = 20

-- Chapters a series would add, from the counters Komga already sent (no network).
function Downloads.expectedChapters(series, mode)
    if mode == "unread" then
        return (tonumber(series.booksUnreadCount) or 0) + (tonumber(series.booksInProgressCount) or 0)
    end
    return tonumber(series.booksCount) or 0
end

-- Run `go` when there is room, asking first when `chapters` is large (or `always_ask`).
local function confirm(plugin, info, go)
    local space_ok, free_mb, space_err = plugin.queue:checkStorageSpace()
    if not space_ok then
        Feedback.error(space_err, 6)
        return
    end
    if info.chapters < Downloads.CONFIRM_FROM and not info.always_ask then
        go()
        return
    end
    local lines = { info.title, "", L10n.f("Chapters: %1", info.chapters) }
    if info.series_count then
        table.insert(lines, 3, L10n.f("Series: %1", info.series_count))
    end
    if info.bytes and info.bytes > 0 then
        lines[#lines + 1] = L10n.f("Size: %1", Messages.size(info.bytes))
    end
    if tonumber(free_mb) then
        lines[#lines + 1] = L10n.f("Free space: %1", Messages.size(tonumber(free_mb) * 1024 * 1024))
        if info.bytes and info.bytes > tonumber(free_mb) * 1024 * 1024 then
            lines[#lines + 1] = ""
            lines[#lines + 1] = _("It does not fit: downloads will stop when the space runs out.")
        end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("Chapters already on the device are skipped.")
    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n"),
        ok_text = _("Download"),
        cancel_text = _("Cancel"),
        ok_callback = go,
    })
end

local function nothingToDo()
    Feedback.info(_("Nothing new to download: everything is on the device or in the queue."))
end

-- Chapters whose data is already on screen.
function Downloads.books(plugin, books, all_books, opts)
    opts = opts or {}
    if Feedback.needsServer(plugin) then return end
    if #books == 0 then
        Feedback.info(_("There are no chapters to download."))
        return
    end
    local bytes = 0
    for __, b in ipairs(books) do bytes = bytes + (tonumber(b.sizeBytes) or 0) end
    confirm(plugin, {
        title = opts.title or _("Download chapters?"),
        chapters = #books,
        bytes = bytes,
    }, function()
        local summary, err = plugin.queue:enqueueBooks(books, all_books or books)
        if not summary then
            Feedback.error(err)
        elseif summary.added == 0 and summary.already_queued == 0 then
            nothingToDo()
            if opts.on_done then opts.on_done() end
        else
            plugin:startQueueRunner(opts.on_done, { skip_space_check = true })
        end
    end)
end

-- One series, without opening it. mode: "all" | "unread" | "next_n" | "range"
function Downloads.series(plugin, series, mode, mode_opts, on_done)
    if Feedback.needsServer(plugin) then return end
    confirm(plugin, {
        title = L10n.f("Download “%1”?", series.title or ""),
        chapters = mode == "next_n" and (mode_opts and mode_opts.n or 0)
            or mode == "range" and 0
            or Downloads.expectedChapters(series, mode),
    }, function()
        Feedback.load(plugin, L10n.f("Preparing “%1”…", series.title or ""), function()
            return plugin.queue:enqueueSeries(series, mode, mode_opts)
        end, function(res)
            if res.added == 0 and res.already_queued == 0 then
                nothingToDo()
            else
                UIManager:nextTick(function()
                    plugin:startQueueRunner(on_done, { skip_space_check = true })
                end)
            end
        end)
    end)
end

-- Several series at once: always asks, because it can be thousands of chapters.
function Downloads.manySeries(plugin, series_list, mode, title, on_done)
    if Feedback.needsServer(plugin) then return end
    local list, chapters = {}, 0
    for __, s in ipairs(series_list) do
        local n = Downloads.expectedChapters(s, mode)
        if n > 0 then
            list[#list + 1] = s
            chapters = chapters + n
        end
    end
    if #list == 0 then
        Feedback.info(_("There are no chapters to download."))
        return
    end
    confirm(plugin, {
        title = title,
        series_count = #list,
        chapters = chapters,
        always_ask = true,
    }, function()
        plugin:runOnline(function()
            Trapper:wrap(function()
                local agg = plugin.queue:enqueueMultipleSeries(list, mode, {
                    on_series_plan = function(series, idx, total)
                        return Trapper:info(L10n.f("Preparing series %1 of %2\n%3\nTap to stop",
                            idx, total, Messages.shorten(series.title or "", 32)))
                    end,
                })
                Trapper:clear()
                if agg.series_failed > 0 then
                    Feedback.error(agg.errors[1])
                end
                if agg.added == 0 and agg.already_queued == 0 then
                    if agg.series_failed == 0 and not agg.cancelled then nothingToDo() end
                    return
                end
                UIManager:nextTick(function()
                    plugin:startQueueRunner(on_done, { skip_space_check = true })
                end)
            end)
        end)
    end)
end

-- A whole read list, in its own order.
function Downloads.readList(plugin, readlist, mode, on_done)
    if Feedback.needsServer(plugin) then return end
    confirm(plugin, {
        title = L10n.f("Download “%1”?", readlist.name or ""),
        chapters = tonumber(readlist.booksCount) or 0,
    }, function()
        Feedback.load(plugin, L10n.f("Preparing “%1”…", readlist.name or ""), function()
            return plugin.queue:enqueueReadList(readlist, mode)
        end, function(res)
            if res.added == 0 and res.already_queued == 0 then
                nothingToDo()
            else
                UIManager:nextTick(function()
                    plugin:startQueueRunner(on_done, { skip_space_check = true })
                end)
            end
        end)
    end)
end

function Downloads.askNextN(plugin, on_ok)
    Feedback.prompt{
        title = _("How many unread chapters?"),
        input = tostring(plugin.settings:get("default_next_n", 10)),
        input_type = "number",
        ok_text = _("Download"),
        on_ok = function(text)
            local n = math.floor(tonumber(text) or 0)
            if n <= 0 then return false end
            on_ok(n)
        end,
    }
end

function Downloads.askRange(on_ok)
    Feedback.prompt{
        title = _("Which chapters?"),
        description = _("Examples: 1-50, 10- (from 10 on), -20 (up to 20), 5"),
        hint = "1-50",
        ok_text = _("Download"),
        on_ok = function(text)
            local from_n, to_n, err = Selection.parseRange(text)
            if err or (not from_n and not to_n) then
                Feedback.info(_("Write a range like 1-50, 10-, -20 or 5."))
                return false
            end
            on_ok(from_n, to_n)
        end,
    }
end

return Downloads
