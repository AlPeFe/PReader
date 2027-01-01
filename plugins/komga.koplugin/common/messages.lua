-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Plain-language status & error messages
-- Domain/API modules return terse technical English strings (kept for the log and for long-press details).
-- Everything the reader sees goes through here first.

local L10n = require("common/l10n")
local _ = L10n.t

local Messages = {}

local function has(text, ...)
    for i = 1, select("#", ...) do
        if text:find((select(i, ...)), 1, true) then return true end
    end
    return false
end

-- Turn a raw error into one short sentence that says what happened and, when possible, what to do.
function Messages.error(raw)
    if raw == nil or raw == "" then return _("Something went wrong.") end
    local text = tostring(raw)
    local low = text:lower()

    local free_mb, need_mb = text:match("[Ll]ow storage: ([%d%.]+) MB available, need at least (%d+) MB")
    if free_mb then
        return L10n.f("Not enough free space: %1 MB left, at least %2 MB needed.", L10n.num(free_mb), need_mb)
    end
    if has(low, "cloudflare") then
        return _("The server asks for a Cloudflare Access login. Set the CF-Access Client ID and Secret in Settings.")
    end
    if has(low, "https-to-http") then return _("The server tried to switch to an insecure connection. Blocked.") end
    if has(low, "cancel") then return _("Cancelled") end
    if low == "offline" or has(low, "queued_offline") then return _("No connection to the server.") end
    if has(low, "not configured") then
        if has(low, "directory") then return _("The download folder is not set. Choose it in Settings.") end
        return _("Configure the Komga server first.")
    end
    if has(low, "page_streaming") then return _("Your Komga user is not allowed to read pages online.") end

    local code = tonumber(low:match("http (%d%d%d)"))
    if code == 401 then return _("The API key is not valid.") end
    if code == 403 then return _("Your Komga user does not have access to this.") end
    if code == 404 then return _("Not found on the server.") end
    if code == 429 then return _("The server is busy. Try again in a while.") end
    if code and code >= 500 then return L10n.f("The server failed (error %1). Try again in a while.", code) end
    if code then return L10n.f("The server rejected the request (error %1).", code) end

    if has(low, "timeout", "timed out", "wantread", "wantwrite", "stall") then
        return _("The server took too long to answer.")
    end
    if has(low, "certificate", "tls", "ssl", "handshake") then
        return _("The server's security certificate is not valid.")
    end
    if has(low, "refused") then return _("The server is not accepting connections. Is Komga running?") end
    if has(low, "host", "resolution", "unreachable", "no address", "network", "closed", "reset by peer", "wi-fi") then
        return _("Can't reach the server. Check the Wi-Fi and the server address.")
    end
    if has(low, "no space left") then return _("The device is full.") end
    if has(low, "magic", "truncated", "file is empty", "archive") then
        return _("The downloaded file is damaged or incomplete.")
    end
    if has(low, "create directory", "destination", "rename", "disk write", "permission denied", "read-only") then
        return _("Can't write to the download folder.")
    end
    if has(low, "storage") then return _("Can't check the free space on the device.") end
    if has(low, "json") then return _("The server sent an unexpected answer. Check the server address.") end
    if has(low, "redirect") then return _("The server address redirects too many times.") end
    return _("Something went wrong.")
end

local STATUS_TEXT = {
    pending = function() return _("Waiting") end,
    running = function() return _("Downloading") end,
    paused = function() return _("Paused") end,
    done = function() return _("Downloaded") end,
    skipped = function() return _("Already on the device") end,
    failed = function() return _("Failed") end,
    cancelled = function() return _("Cancelled") end,
}

function Messages.queueStatus(status)
    local fn = STATUS_TEXT[status or "pending"]
    return fn and fn() or _("Waiting")
end

local SERIES_STATUS_TEXT = {
    ONGOING = function() return _("Ongoing") end,
    ENDED = function() return _("Ended") end,
    ABANDONED = function() return _("Abandoned") end,
    HIATUS = function() return _("On hiatus") end,
}

function Messages.seriesStatus(status)
    local fn = SERIES_STATUS_TEXT[tostring(status or ""):upper()]
    return fn and fn() or _("Unknown")
end

local DIRECTION_TEXT = {
    RIGHT_TO_LEFT = function() return _("Right to left") end,
    LEFT_TO_RIGHT = function() return _("Left to right") end,
    VERTICAL = function() return _("Vertical") end,
    WEBTOON = function() return _("Webtoon") end,
}

function Messages.readingDirection(direction)
    local fn = DIRECTION_TEXT[tostring(direction or ""):upper()]
    return fn and fn() or _("Unknown")
end

-- "Cap. 12" for numbered chapters; the title itself when there is no number.
function Messages.chapterLabel(book)
    if type(book) ~= "table" then return _("Chapter") end
    local number = book.number ~= nil and tostring(book.number) or ""
    if number ~= "" then return L10n.f("Ch. %1", number) end
    if type(book.title) == "string" and book.title ~= "" then return book.title end
    return _("Chapter")
end

-- Cut `text` to `max` characters (never in the middle of a UTF-8 one) so popups keep their height.
function Messages.shorten(text, max)
    local out, count = {}, 0
    for ch in tostring(text or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        count = count + 1
        if count > max then
            out[#out] = "…"
            break
        end
        out[#out + 1] = ch
    end
    return table.concat(out)
end

function Messages.size(bytes)
    local b = tonumber(bytes) or 0
    if b >= 1024 * 1024 * 1024 then
        return L10n.num(string.format("%.1f GB", b / (1024 * 1024 * 1024)))
    elseif b >= 1024 * 1024 then
        return L10n.num(string.format("%.1f MB", b / (1024 * 1024)))
    end
    return string.format("%d KB", math.floor(b / 1024 + 0.5))
end

return Messages
