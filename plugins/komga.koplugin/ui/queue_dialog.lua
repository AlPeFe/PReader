-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Live Download Queue UI Dialog
-- Shows active/pending/done/failed counts, per-item progress & status, and Pause/Resume/Retry/Clear/Cancel.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template
local L10n = require("common/l10n")
local _ = L10n.t

local Screen = Device.screen

local QueueDialog = {}

local function formatBytes(bytes)
    bytes = tonumber(bytes) or 0
    if bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.0f KB", bytes / 1024)
    end
    return tostring(bytes) .. " B"
end

local function statusLabel(item)
    local st = item.status or "pending"
    if st == "running" then
        local speed_part = (type(item.speed_text) == "string" and item.speed_text ~= "")
            and (" • " .. item.speed_text) or ""
        local eta_part = (type(item.eta_text) == "string" and item.eta_text ~= "" and item.eta_text ~= "--")
            and (" • ETA " .. item.eta_text) or ""
        if item.bytes_total and item.bytes_total > 0 then
            local pct = math.min(100, math.floor((item.bytes_downloaded or 0) * 100 / item.bytes_total))
            return string.format("⬇ %d%% (%s)%s%s", pct, formatBytes(item.bytes_downloaded), speed_part, eta_part)
        end
        return "⬇ " .. formatBytes(item.bytes_downloaded) .. speed_part
    elseif st == "pending" then
        return _("Queued")
    elseif st == "paused" then
        return _("Paused")
    elseif st == "done" then
        return "✓ " .. _("Done")
    elseif st == "skipped" then
        return "✓ " .. _("Exists")
    elseif st == "failed" then
        return "✗ " .. _("Failed")
    elseif st == "cancelled" then
        return "⊘ " .. _("Cancelled")
    end
    return st
end

function QueueDialog.show(plugin)
    local queue = plugin.queue
    local menu

    local function buildTitle()
        local s = queue:getStats()
        return T(_("Download Queue (%1 active • %2 done • %3 failed)"), s.active, s.done + s.skipped, s.failed)
    end

    local function buildItems()
        local items = {}
        local q_items = queue:getItems()
        if #q_items == 0 then
            items[1] = { text = _("Download queue is empty.") }
            return items
        end
        for _, it in ipairs(q_items) do
            local label = string.format("[%s] %s #%s",
                it.series_title ~= "" and it.series_title or "?",
                it.title ~= "" and it.title or _("Chapter"),
                it.number ~= "" and it.number or "?")
            if it.status == "failed" and it.error then
                label = label .. " — " .. tostring(it.error)
            end
            items[#items + 1] = {
                text = label,
                mandatory = statusLabel(it),
                queue_item = it,
            }
        end
        return items
    end

    local function refresh()
        if menu then
            menu:switchItemTable(buildTitle(), buildItems(), 1)
        end
    end

    local function showItemActions(it)
        local dlg
        local rows = {}
        if it.status == "pending" or it.status == "paused" or it.status == "running" then
            rows[#rows + 1] = {{
                text = _("Cancel this chapter"),
                callback = function()
                    UIManager:close(dlg)
                    queue:cancelItem(it.book_id)
                    refresh()
                end,
            }}
        elseif it.status == "failed" or it.status == "cancelled" then
            rows[#rows + 1] = {{
                text = _("Retry this chapter"),
                callback = function()
                    UIManager:close(dlg)
                    it.status = "pending"
                    it.error = nil
                    it._cancel_requested = nil
                    queue:_persist()
                    refresh()
                    plugin:startQueueRunner(refresh)
                end,
            }}
        end
        rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}
        dlg = ButtonDialog:new{
            title = it.series_title .. " — " .. it.title,
            buttons = rows,
        }
        UIManager:show(dlg)
    end

    local function showActions()
        local dlg
        local s = queue:getStats()
        local rows = {}

        if queue.paused or (s.pending > 0 and not queue.running) then
            rows[#rows + 1] = {{
                text = queue.paused and _("▶ Resume Queue") or _("▶ Start Downloads"),
                callback = function()
                    UIManager:close(dlg)
                    queue:resume()
                    refresh()
                    plugin:startQueueRunner(refresh)
                end,
            }}
        end

        if queue.running or s.pending > 0 then
            rows[#rows + 1] = {{
                text = _("⏸ Pause Queue"),
                callback = function()
                    UIManager:close(dlg)
                    queue:pause()
                    refresh()
                end,
            }}
        end

        if s.failed > 0 or s.cancelled > 0 then
            rows[#rows + 1] = {{
                text = T(_("↻ Retry Failed (%1)"), s.failed + s.cancelled),
                callback = function()
                    UIManager:close(dlg)
                    local n = queue:retryFailed()
                    refresh()
                    if n > 0 then
                        plugin:startQueueRunner(refresh)
                    end
                end,
            }}
        end

        if s.done + s.skipped + s.cancelled > 0 then
            rows[#rows + 1] = {{
                text = _("Clear Completed"),
                callback = function()
                    UIManager:close(dlg)
                    queue:clearCompleted()
                    refresh()
                end,
            }}
        end

        if s.active > 0 then
            rows[#rows + 1] = {{
                text = _("Cancel All"),
                callback = function()
                    UIManager:close(dlg)
                    queue:cancelAll()
                    refresh()
                    UIManager:show(InfoMessage:new{ text = _("Download queue cancelled."), timeout = 2 })
                end,
            }}
        end

        rows[#rows + 1] = {{
            text = _("↻ Refresh"),
            callback = function()
                UIManager:close(dlg)
                refresh()
            end,
        }}
        rows[#rows + 1] = {{ text = _("Close"), callback = function() UIManager:close(dlg) end }}

        dlg = ButtonDialog:new{ title = _("Queue Actions"), buttons = rows }
        UIManager:show(dlg)
    end

    menu = Menu:new{
        title = buildTitle(),
        item_table = buildItems(),
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        title_bar_left_icon = "appbar.menu",
        onLeftButtonTap = showActions,
        onMenuSelect = function(_self, item)
            if item and item.queue_item then
                showItemActions(item.queue_item)
            end
        end,
    }
    UIManager:show(menu)
    return menu
end

return QueueDialog
