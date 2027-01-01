-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Download Queue Screen
--   Descargando 2 de 14 · 4,1 MB/s
--   [Pausar] [Reintentar fallidos (1)] [Limpiar completados] [Cancelar todo]
--   Cap. 12 — One Piece            Descargando 45 %
--   ==========----------
-- While this screen is open the queue advances one chapter per UI tick, so the buttons work between
-- chapters. Tap a failed chapter to retry it; long-press any row for its details.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ConfirmBox = require("ui/widget/confirmbox")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local ProgressWidget = require("ui/widget/progresswidget")
local TextViewer = require("ui/widget/textviewer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local L10n = require("common/l10n")
local _ = L10n.t
local Feedback = require("ui/feedback")
local Messages = require("common/messages")
local Navigator = require("ui/navigator")
local Widgets = require("ui/widgets")

local scale = Widgets.scale

local QueueDialog = {}

-- "Cap. 12 — One Piece": the chapter first, because the series repeats in every row.
function QueueDialog.itemTitle(item)
    local label = Messages.chapterLabel(item)
    if item.series_title and item.series_title ~= "" then
        return label .. " — " .. item.series_title
    end
    return label
end

local function itemPercent(item)
    local total = tonumber(item.bytes_total) or 0
    if item.status ~= "running" or total <= 0 then return nil end
    return math.min(100, math.floor((tonumber(item.bytes_downloaded) or 0) * 100 / total))
end

function QueueDialog.itemStatus(item)
    if item.status == "running" then
        local percent = itemPercent(item)
        if percent then return L10n.f("Downloading · %1 %", percent) end
        return L10n.f("Downloading · %1", Messages.size(item.bytes_downloaded))
    elseif item.status == "failed" then
        return Messages.error(item.error)
    elseif item.status == "done" and (tonumber(item.bytes_total) or 0) > 0 then
        return Messages.queueStatus("done") .. " · " .. Messages.size(item.bytes_total)
    end
    return Messages.queueStatus(item.status)
end

-- One line that always fits: what is going on right now.
function QueueDialog.summary(queue)
    local s = queue:getStats()
    if s.total == 0 then return _("The queue is empty") end
    if queue.running then
        local metrics = queue.live_metrics
        if metrics then
            return L10n.f("Downloading %1 of %2 · %3", metrics.current_index, metrics.total_items, metrics.speed_text)
        end
        return L10n.f("Downloading · %1 left", s.active)
    end
    if queue.paused and s.active > 0 then return L10n.f("Paused · %1 left", s.active) end
    if s.active > 0 then return L10n.f("Waiting: %1", s.active) end
    if s.failed > 0 then return L10n.f("Finished · failed: %1", s.failed) end
    return _("Finished")
end

local QueueRow = InputContainer:extend{ entry = nil, width = nil, height = nil, menu = nil }

function QueueRow:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
    local item = self.entry.queue_item
    local side = scale(14)
    local line_h = math.max(1, scale(1))
    local text_w = self.width - 2 * side
    local percent = itemPercent(item)
    local texts = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = self.entry.text,
            face = Widgets.face(18),
            bold = item.status == "running" or item.status == "failed",
            max_width = text_w,
            padding = 0,
        },
        VerticalSpan:new{ width = scale(2) },
        TextWidget:new{ text = self.entry.subtitle, face = Widgets.face(14), max_width = text_w, padding = 0 },
    }
    if percent then
        texts[#texts + 1] = VerticalSpan:new{ width = scale(4) }
        texts[#texts + 1] = ProgressWidget:new{
            width = text_w,
            height = scale(8),
            percentage = percent / 100,
            margin_h = 0,
            margin_v = 0,
            radius = 0,
            fillcolor = Blitbuffer.COLOR_BLACK,
        }
    end
    self[1] = VerticalGroup:new{
        align = "left",
        HorizontalGroup:new{
            HorizontalSpan:new{ width = side },
            LeftContainer:new{ dimen = Geom:new{ w = self.width - side, h = self.height - line_h }, texts },
        },
        LineWidget:new{
            dimen = Geom:new{ w = self.width, h = line_h },
            background = Blitbuffer.COLOR_GRAY,
        },
    }
end

function QueueRow:onTapSelect()
    self.menu:onMenuSelect(self.entry)
    return true
end

function QueueRow:onHoldSelect()
    self.menu:onMenuHold(self.entry)
    return true
end

local renderer = {
    getLayout = function(__menu, __width, height)
        return math.max(1, math.floor(height / scale(66))), 1
    end,
    buildItem = function(menu, entry, width, height)
        return QueueRow:new{ entry = entry, width = width, height = height, menu = menu }
    end,
}

function QueueDialog.show(plugin)
    local queue = plugin.queue
    local view = {}

    local function refresh()
        local nav = plugin.navigator
        if nav and nav:isTop(view) then nav:refresh() end
    end

    local function run()
        plugin:startQueueRunner(refresh, { background = true })
        refresh()
    end

    local function showDetails(item)
        local lines = { Messages.queueStatus(item.status) }
        if item.title and item.title ~= "" then lines[#lines + 1] = item.title end
        if (tonumber(item.bytes_total) or 0) > 0 then
            lines[#lines + 1] = L10n.f("Size: %1", Messages.size(item.bytes_total))
        end
        lines[#lines + 1] = L10n.f("File: %1", tostring(item.dest or ""))
        if item.error then
            lines[#lines + 1] = ""
            lines[#lines + 1] = Messages.error(item.error)
            lines[#lines + 1] = L10n.f("Technical detail: %1", tostring(item.error))
        end
        UIManager:show(TextViewer:new{ title = QueueDialog.itemTitle(item), text = table.concat(lines, "\n") })
    end

    local function tapItem(item)
        if item.status == "failed" or item.status == "cancelled" then
            queue:retryItem(item.book_id)
            run()
        elseif item.status == "pending" or item.status == "paused" or item.status == "running" then
            UIManager:show(ConfirmBox:new{
                text = L10n.f("Cancel the download of “%1”?", QueueDialog.itemTitle(item)),
                ok_text = _("Cancel download"),
                cancel_text = _("Keep it"),
                ok_callback = function()
                    queue:cancelItem(item.book_id)
                    refresh()
                end,
            })
        else
            local path = plugin.cache:getLocalPath(item.book_id)
            if path then plugin:openBookFile(path) else showDetails(item) end
        end
    end

    -- The controls are always visible; the ones that do not apply are greyed out.
    local function controls(nav, width)
        local s = queue:getStats()
        local side, gap = scale(12), scale(8)
        local button_w = math.floor((width - 2 * side - gap) / 2)
        local function button(text, enabled, callback)
            return Button:new{
                text = text,
                enabled = enabled,
                width = button_w,
                text_font_size = 16,
                radius = scale(5),
                callback = callback,
                show_parent = nav.menu,
            }
        end
        local idle = not queue.running
        local first
        local paused = queue.paused and s.active > 0
        if paused or (idle and s.pending > 0) then
            first = button(paused and _("Resume") or _("Start"), true, function()
                queue:resume()
                run()
            end)
        else
            first = button(_("Pause"), s.active > 0, function()
                queue:pause()
                refresh()
            end)
        end
        local retry = s.failed + s.cancelled
        return VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = gap },
            HorizontalGroup:new{
                HorizontalSpan:new{ width = side },
                first,
                HorizontalSpan:new{ width = gap },
                button(L10n.f("Retry failed (%1)", retry), retry > 0, function()
                    if queue:retryFailed() > 0 then run() end
                end),
            },
            VerticalSpan:new{ width = gap },
            HorizontalGroup:new{
                HorizontalSpan:new{ width = side },
                button(_("Clear finished"), s.done + s.skipped + s.cancelled > 0, function()
                    queue:clearCompleted()
                    refresh()
                end),
                HorizontalSpan:new{ width = gap },
                button(_("Cancel all"), s.active > 0, function()
                    UIManager:show(ConfirmBox:new{
                        text = L10n.f("Cancel the %1 downloads that are left?", s.active),
                        ok_text = _("Cancel all"),
                        cancel_text = _("Keep them"),
                        ok_callback = function()
                            queue:cancelAll()
                            refresh()
                        end,
                    })
                end),
            },
            VerticalSpan:new{ width = gap },
            LineWidget:new{
                dimen = Geom:new{ w = width, h = math.max(1, scale(1)) },
                background = Blitbuffer.COLOR_BLACK,
            },
        }
    end

    view.title = _("Download queue")
    view.subtitle = function() return QueueDialog.summary(queue) end
    view.renderer = renderer
    view.extra_widget = controls
    view.empty_text = _("There is nothing to download.\nLong-press a series to add its chapters.")
    view.on_menu = function()
        Feedback.menu(_("Download queue"), {
            { { text = _("See what is downloaded"), callback = function() plugin:showOfflineLibrary() end } },
        })
    end
    view.entries = function()
        local entries = {}
        for i, item in ipairs(queue:getItems()) do
            entries[i] = {
                text = QueueDialog.itemTitle(item),
                search_text = QueueDialog.itemTitle(item) .. " " .. (item.title or ""),
                subtitle = QueueDialog.itemStatus(item),
                queue_item = item,
                callback = function() tapItem(item) end,
                hold_callback = function() showDetails(item) end,
            }
        end
        return entries
    end
    local nav = Navigator.open(plugin, view)
    -- A download already running in the background reports its progress here from now on.
    plugin:followQueue(refresh)
    return nav
end

return QueueDialog
