-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Exponential Backoff Retry Helper
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local Retry = {}

Retry.DEFAULT_ATTEMPTS = 4
Retry.DEFAULT_BASE_DELAY = 1

-- Returns true for transport errors (non-number, except "cancelled"), HTTP 429, and HTTP 5xx.
function Retry.transient(code)
    if code == "cancelled" then return false end
    if type(code) ~= "number" then return true end
    return code == 429 or code >= 500
end

-- Runs `fn()` with exponential backoff up to `opts.attempts`.
-- opts:
--   attempts     = integer (default 4)
--   base_delay   = number seconds (default 1)
--   should_retry = function(a, b, c) -> boolean (default Retry.transient(a))
--   sleep        = function(seconds)
--   on_retry     = function(next_attempt, max_attempts, delay) -> false to abort
--   is_cancelled = function() -> boolean
function Retry.run(fn, opts)
    opts = opts or {}
    local attempts = math.max(1, tonumber(opts.attempts) or Retry.DEFAULT_ATTEMPTS)
    local delay = tonumber(opts.base_delay) or Retry.DEFAULT_BASE_DELAY
    local should_retry = opts.should_retry or function(code) return Retry.transient(code) end
    local sleep_fn = opts.sleep or function(_) end

    for attempt = 1, attempts do
        if opts.is_cancelled and opts.is_cancelled() then
            return nil, "cancelled"
        end
        local a, b, c = fn(attempt)
        if attempt == attempts or not should_retry(a, b, c) then
            return a, b, c
        end
        if opts.is_cancelled and opts.is_cancelled() then
            return nil, "cancelled"
        end
        if opts.on_retry and opts.on_retry(attempt + 1, attempts, delay) == false then
            return a, b, c
        end
        sleep_fn(delay)
        delay = delay * 2
    end
end

return Retry
