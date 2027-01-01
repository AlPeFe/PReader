-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Hardened HTTP/HTTPS Komga API Client
-- Strict TLS verification by default, percent-encoded URLs, stall-timeout streaming downloads,
-- exponential backoff retries, and credential-redacted logging.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local KomgaParse = require("api/komga_parse")
local L10n = require("common/l10n")
local Redact = require("common/redact")
local Retry = require("domain/retry")

local KomgaClient = {}
KomgaClient.__index = KomgaClient

local MAX_PAGES = 50
local PAGE_SIZE = 500
local RECENCY_SIZE = 200
local MAX_REDIRECTS = 5

local REDIRECT_CODES = {
    [301] = true,
    [302] = true,
    [303] = true,
    [307] = true,
    [308] = true,
}

local CROSS_ORIGIN_STRIP_HEADERS = {
    ["x-api-key"] = true,
    ["authorization"] = true,
    ["authentication"] = true,
    ["cookie"] = true,
    ["proxy-authorization"] = true,
    ["cf-access-client-id"] = true,
    ["cf-access-client-secret"] = true,
}

local DEFAULT_CA_CANDIDATES = {
    "data/ca-bundle.crt",
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/ssl/cert.pem",
    "/etc/pki/tls/certs/ca-bundle.crt",
}

local function safeLogger()
    local ok, logger = pcall(require, "logger")
    if ok and logger then return logger end
    return {
        dbg = function() end,
        info = function() end,
        warn = function() end,
        err = function() end,
    }
end

local function loadJson()
    local ok, mod = pcall(require, "rapidjson")
    if ok and mod and mod.decode and mod.encode then return mod end
    ok, mod = pcall(require, "json")
    if ok and mod and mod.decode and mod.encode then return mod end
    ok, mod = pcall(require, "dkjson")
    if ok and mod and mod.decode and mod.encode then return mod end
    return nil
end

local function encodeBase64(data)
    local b = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    return ((data:gsub(".", function(x)
        local r, byte = "", x:byte()
        for i = 8, 1, -1 do
            r = r .. (byte % 2 ^ i - byte % 2 ^ (i - 1) > 0 and "1" or "0")
        end
        return r
    end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
        if #x < 6 then return "" end
        local c = 0
        for i = 1, 6 do
            c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0)
        end
        return b:sub(c + 1, c + 1)
    end) .. ({ "", "==", "=" })[#data % 3 + 1])
end

local function fileExists(path)
    if type(path) ~= "string" or path == "" then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function resolveCaBundle(explicit_path)
    if fileExists(explicit_path) then
        return explicit_path
    end
    for _, candidate in ipairs(DEFAULT_CA_CANDIDATES) do
        if fileExists(candidate) then
            return candidate
        end
    end
    -- Fallback string even if not found locally (LuaSec / OpenSSL may still use default paths)
    return explicit_path and explicit_path ~= "" and explicit_path or DEFAULT_CA_CANDIDATES[1]
end

local function findHeaderCI(headers, target_lower)
    if type(headers) ~= "table" then return nil end
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == target_lower then
            return v
        end
    end
    return nil
end

local function parseUrlParts(u)
    if type(u) ~= "string" then return nil end
    local scheme, rest = u:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://(.+)$")
    if not scheme then return nil end
    scheme = scheme:lower()
    local authority, path_query = rest:match("^([^/%?#]*)(.*)$")
    authority = authority or ""
    path_query = path_query or ""
    -- Strip optional userinfo@
    local hostport = authority:match("@(.+)$") or authority
    local host
    if hostport:sub(1, 1) == "[" then
        host = hostport:match("^(%[[^%]]+%])") or hostport
    else
        host = hostport:match("^([^:]+)") or hostport
    end
    return {
        scheme = scheme,
        authority = authority,
        host = host:lower(),
        path_query = path_query,
    }
end

local function resolveRedirectUrl(current_url, location)
    if type(location) ~= "string" then return nil end
    local loc = location:gsub("^%s+", ""):gsub("%s+$", "")
    if loc == "" then return nil end

    local ok_su, socket_url = pcall(require, "socket.url")
    if ok_su and type(socket_url) == "table" and type(socket_url.absolute) == "function" then
        local ok_abs, resolved = pcall(socket_url.absolute, current_url, loc)
        if ok_abs and type(resolved) == "string" and resolved ~= "" then
            return resolved
        end
    end

    -- Pure-Lua RFC 3986 relative resolution fallback
    if loc:match("^[A-Za-z][A-Za-z0-9+%.%-]*://") then
        return loc
    end
    local cur = parseUrlParts(current_url)
    if not cur then return nil end
    if loc:sub(1, 2) == "//" then
        return cur.scheme .. ":" .. loc
    elseif loc:sub(1, 1) == "/" then
        return cur.scheme .. "://" .. cur.authority .. loc
    elseif loc:sub(1, 1) == "?" then
        local base_path = (cur.path_query:match("^([^%?#]*)") or "")
        return cur.scheme .. "://" .. cur.authority .. base_path .. loc
    else
        local base_path = (cur.path_query:match("^([^%?#]*)") or "")
        local dir = base_path:match("^(.*)/[^/]*$") or ""
        return cur.scheme .. "://" .. cur.authority .. dir .. "/" .. loc
    end
end

local function isCloudflareAccessLogin(url_str)
    local parts = parseUrlParts(url_str)
    if not parts then return false end
    if parts.host == "cloudflareaccess.com" or parts.host:sub(-21) == ".cloudflareaccess.com" then
        return true
    end
    local pq_lower = (parts.path_query or ""):lower()
    if pq_lower:find("/cdn%-cgi/access/login", 1) then
        return true
    end
    return false
end

local function copyHeaders(headers, strip_sensitive)
    local out = {}
    if type(headers) ~= "table" then return out end
    for k, v in pairs(headers) do
        local kl = type(k) == "string" and k:lower() or ""
        if not (strip_sensitive and CROSS_ORIGIN_STRIP_HEADERS[kl]) then
            out[k] = v
        end
    end
    return out
end

local function removeHeaderCI(headers, target_lower)
    if type(headers) ~= "table" then return end
    for k in pairs(headers) do
        if type(k) == "string" and k:lower() == target_lower then
            headers[k] = nil
        end
    end
end

function KomgaClient.new(opts)
    opts = opts or {}
    local self = setmetatable({
        base_url = KomgaParse.normalizeBase(opts.base_url or ""),
        api_key = opts.api_key or "",
        allow_insecure_tls = opts.allow_insecure_tls == true,
        ca_bundle_path = opts.ca_bundle_path or "",
        cf_access_client_id = opts.cf_access_client_id or "",
        cf_access_client_secret = opts.cf_access_client_secret or "",
        custom_headers = type(opts.custom_headers) == "table" and opts.custom_headers or nil,
        block_timeout = tonumber(opts.block_timeout) or 15,
        total_timeout = tonumber(opts.total_timeout) or -1,
        json_block_timeout = tonumber(opts.json_block_timeout) or 10,
        json_total_timeout = tonumber(opts.json_total_timeout) or 30,
        retry_attempts = tonumber(opts.retry_attempts) or Retry.DEFAULT_ATTEMPTS,
        -- Somebody is watching a list load: one retry, then say what is wrong. Files keep the full count.
        json_retry_attempts = tonumber(opts.json_retry_attempts or opts.retry_attempts) or 2,
        retry_base_delay = tonumber(opts.retry_base_delay) or Retry.DEFAULT_BASE_DELAY,
        transport = opts.transport, -- optional injectable transport for unit tests
        sleep_fn = opts.sleep_fn,   -- optional injectable sleep for unit tests
    }, KomgaClient)
    return self
end

-- Same connection with short timeouts and no retries, for unattended refreshes: an unreachable
-- server may cost a few seconds of background work, never a frozen screen.
function KomgaClient:quick()
    local copy = {}
    for k, v in pairs(self) do copy[k] = v end
    copy.json_block_timeout = 3
    copy.json_total_timeout = 6
    copy.image_block_timeout = 3
    copy.image_total_timeout = 8
    copy.retry_attempts = 1
    copy.json_retry_attempts = 1
    return setmetatable(copy, KomgaClient)
end

-- Build TLS configuration table applied to every HTTPS request.
-- Strict TLS (`verify = "peer"` + CA bundle) by default; opt-in `allow_insecure_tls` disables peer check.
function KomgaClient:buildTlsParams()
    if self.allow_insecure_tls then
        return {
            protocol = "any",
            verify = "none",
            options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
        }
    end
    return {
        protocol = "any",
        verify = "peer",
        cafile = resolveCaBundle(self.ca_bundle_path),
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
    }
end

function KomgaClient:_secrets(extra_secret)
    local s = {}
    if type(self.api_key) == "string" and #self.api_key >= 4 then
        s[#s + 1] = self.api_key
    end
    if type(self.cf_access_client_secret) == "string" and #self.cf_access_client_secret >= 4 then
        s[#s + 1] = self.cf_access_client_secret
    end
    if type(self.cf_access_client_id) == "string" and #self.cf_access_client_id >= 4 then
        s[#s + 1] = self.cf_access_client_id
    end
    if type(extra_secret) == "string" and #extra_secret >= 4 then
        s[#s + 1] = extra_secret
    end
    return s
end

function KomgaClient:_sleep(seconds)
    if self.sleep_fn then
        return self.sleep_fn(seconds)
    end
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.sleep then
        socket.sleep(seconds)
    end
end

function KomgaClient:_buildHeaders(opts)
    opts = opts or {}
    local headers = {}
    if opts.accept ~= false then
        headers["Accept"] = opts.accept or "application/json"
    end
    if opts.content_type then
        headers["Content-Type"] = opts.content_type
    end
    if opts.basic_auth_header then
        headers["Authorization"] = opts.basic_auth_header
    elseif type(self.api_key) == "string" and self.api_key ~= "" then
        headers["X-API-Key"] = self.api_key
    end
    if type(self.cf_access_client_id) == "string" and self.cf_access_client_id ~= "" then
        headers["CF-Access-Client-Id"] = self.cf_access_client_id
    end
    if type(self.cf_access_client_secret) == "string" and self.cf_access_client_secret ~= "" then
        headers["CF-Access-Client-Secret"] = self.cf_access_client_secret
    end
    if type(self.custom_headers) == "table" then
        for k, v in pairs(self.custom_headers) do
            if type(k) == "string" and k ~= "" and type(v) == "string" and v ~= "" then
                headers[k] = v
            end
        end
    end
    if type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do
            headers[k] = v
        end
    end
    return headers
end

local function isDnsResolutionError(text)
    if type(text) ~= "string" then return false end
    local low = text:lower()
    return low:find("host or service not provided", 1, true) ~= nil
        or low:find("host not found", 1, true) ~= nil
        or low:find("temporary failure in name resolution", 1, true) ~= nil
        or low:find("no address associated with hostname", 1, true) ~= nil
        or low:find("name or service not known", 1, true) ~= nil
end

function KomgaClient.formatTransportError(err_desc, secrets)
    local base = Redact.truncateError(err_desc, 160, secrets)
    if isDnsResolutionError(base) then
        return base .. " (" .. L10n.t("Check Kobo Wi-Fi connection and server URL") .. ")"
    end
    return base
end

-- Low-level HTTP/HTTPS request executor using LuaSocket/LuaSec + socketutil stall timeouts.
-- Handles HTTP 301/302/303/307/308 redirects manually (redirect = false on LuaSocket/LuaSec,
-- avoiding LuaSec's "Redirect not supported" error!) with:
--   - HTTP -> HTTPS upgrades (switching cleanly to ssl.https + strict TLS)
--   - HTTPS -> HTTP downgrade blocking
--   - Cross-origin auth header stripping (X-API-Key, Authorization, Cookie, CF-Access-*)
--   - Actionable Cloudflare Access login redirect detection
--   - Streaming sink reset on 3xx so redirect HTML never corrupts `.part` files
function KomgaClient:_performRequest(req_opts)
    local logger = safeLogger()
    local cur_url = req_opts.url
    local cur_method = req_opts.method or "GET"
    local cur_body = req_opts.body
    local cur_headers = copyHeaders(req_opts.headers or {}, false)
    local secrets = self:_secrets(req_opts.extra_secret)
    local follow_redirects = req_opts.redirect ~= false
    local max_redirects = tonumber(req_opts.max_redirects) or MAX_REDIRECTS

    local ltn12 = nil
    local ok_su, socketutil = false, nil
    if type(self.transport) ~= "function" then
        ltn12 = require("ltn12")
        ok_su, socketutil = pcall(require, "socketutil")
    end

    local block_t = req_opts.block_timeout or self.json_block_timeout
    local total_t = req_opts.total_timeout or self.json_total_timeout

    for hop = 0, max_redirects do
        local is_https = type(cur_url) == "string" and cur_url:sub(1, 8):lower() == "https://"
        local hop_headers = copyHeaders(cur_headers, false)
        if cur_body ~= nil then
            hop_headers["Content-Length"] = tostring(#cur_body)
        elseif cur_method == "POST" or cur_method == "PUT" or cur_method == "PATCH" then
            hop_headers["Content-Length"] = "0"
        end

        local hop_res, hop_err, hop_code
        if type(self.transport) == "function" then
            hop_res, hop_err, hop_code = self.transport({
                url = cur_url,
                method = cur_method,
                headers = hop_headers,
                body = cur_body,
                sink = req_opts.sink,
                redirect = false,
                block_timeout = block_t,
                total_timeout = total_t,
            }, is_https and self:buildTlsParams() or nil)
            if not hop_res then
                return nil, hop_err, hop_code
            end
        else
            local client_mod = is_https and require("ssl.https") or require("socket.http")
            local response_chunks = {}
            local params = {
                url = cur_url,
                method = cur_method,
                headers = hop_headers,
                sink = req_opts.sink or ltn12.sink.table(response_chunks),
                redirect = false,
            }

            if is_https then
                local tls = self:buildTlsParams()
                for k, v in pairs(tls) do
                    params[k] = v
                end
            end

            if cur_body ~= nil then
                params.source = ltn12.source.string(cur_body)
            end

            if ok_su and socketutil and socketutil.set_timeout then
                socketutil:set_timeout(block_t, total_t)
            end

            local ok_call, res, code, resp_headers, status = pcall(client_mod.request, params)

            if ok_su and socketutil and socketutil.reset_timeout then
                pcall(socketutil.reset_timeout, socketutil)
            end

            if not ok_call then
                local msg = Redact.truncateError(res, 200, secrets)
                logger.warn("KomgaClient: transport exception on", Redact.redactUrl(cur_url), msg)
                return nil, msg, nil
            end

            if not res then
                local err_code = code or "network error"
                local desc = (ok_su and socketutil and socketutil.describe_error and socketutil.describe_error(err_code, block_t, total_t))
                    or tostring(err_code)
                local safe_err = KomgaClient.formatTransportError(desc, secrets)
                logger.warn("KomgaClient: request failed", cur_method, Redact.redactUrl(cur_url), safe_err)
                return nil, safe_err, err_code
            end

            local num_code = tonumber(code)
            logger.dbg("KomgaClient:", cur_method, Redact.redactUrl(cur_url), "->", tostring(num_code or code))
            hop_res = {
                code = num_code or code,
                body = (req_opts.sink == nil) and table.concat(response_chunks) or nil,
                headers = resp_headers or {},
                status = status,
            }
        end

        local num_code = tonumber(hop_res.code)
        if not (follow_redirects and num_code and REDIRECT_CODES[num_code]) then
            return hop_res
        end

        local location = findHeaderCI(hop_res.headers, "location")
        if type(location) ~= "string" or location:gsub("%s+", "") == "" then
            return hop_res
        end

        if hop >= max_redirects then
            return nil, "Too many redirects", num_code
        end

        local next_url = resolveRedirectUrl(cur_url, location)
        local cur_parts = parseUrlParts(cur_url)
        local next_parts = parseUrlParts(next_url)
        if not next_url or not next_parts or (next_parts.scheme ~= "http" and next_parts.scheme ~= "https") then
            return nil, "Refused redirect to unsupported scheme", num_code
        end

        -- Actionable Cloudflare Access / Zero Trust login redirect detection
        if isCloudflareAccessLogin(next_url) then
            logger.warn("KomgaClient: Cloudflare Access login redirect detected on", Redact.redactUrl(cur_url))
            return nil, "Server redirected to Cloudflare Access login — configure CF-Access Client ID & Secret in Komga Settings", 403
        end

        -- Strictly block insecure HTTPS -> HTTP downgrades
        if cur_parts and cur_parts.scheme == "https" and next_parts.scheme == "http" then
            logger.warn("KomgaClient: blocked insecure HTTPS-to-HTTP redirect from", Redact.redactUrl(cur_url))
            return nil, "Refused insecure HTTPS-to-HTTP redirect", num_code
        end

        local same_host = (cur_parts ~= nil) and (cur_parts.host == next_parts.host)
        local is_http_to_https_upgrade = same_host and cur_parts.scheme == "http" and next_parts.scheme == "https"

        if not same_host then
            cur_headers = copyHeaders(cur_headers, true)
        end

        -- Method & body handling per RFC 9110 + safe reverse-proxy HTTP->HTTPS upgrade preservation
        if num_code == 303 then
            if cur_method ~= "GET" and cur_method ~= "HEAD" then
                cur_method = "GET"
                cur_body = nil
                removeHeaderCI(cur_headers, "content-length")
                removeHeaderCI(cur_headers, "content-type")
            end
        elseif num_code == 301 or num_code == 302 then
            if cur_method == "POST" and not is_http_to_https_upgrade then
                cur_method = "GET"
                cur_body = nil
                removeHeaderCI(cur_headers, "content-length")
                removeHeaderCI(cur_headers, "content-type")
            end
        end
        -- 307 / 308 always preserve cur_method and cur_body

        -- Reset streaming file sink so any 3xx redirect HTML body is discarded cleanly!
        if type(req_opts.on_redirect_reset) == "function" then
            local ok_reset, reset_err = req_opts.on_redirect_reset()
            if not ok_reset then
                return nil, reset_err or "failed to reset download stream after redirect", -1
            end
        end

        logger.dbg("KomgaClient: following HTTP", tostring(num_code), "redirect to", Redact.redactUrl(next_url))
        cur_url = next_url
    end

    return nil, "Too many redirects", nil
end

-- Execute a JSON API request with retry on transient network/5xx errors.
function KomgaClient:requestJson(url, opts)
    opts = opts or {}
    local method = opts.method or "GET"
    local JSON = loadJson()
    local body_str = nil
    local content_type = nil
    if opts.body ~= nil then
        if not JSON then
            return nil, "JSON encoder unavailable"
        end
        local ok_enc, encoded = pcall(JSON.encode, opts.body)
        if not ok_enc then
            return nil, "JSON encode failed"
        end
        body_str = encoded
        content_type = "application/json"
    end

    local headers = self:_buildHeaders({
        accept = "application/json",
        content_type = content_type,
        basic_auth_header = opts.basic_auth_header,
        headers = opts.headers,
    })

    local attempts = opts.no_retry and 1 or (opts.attempts or self.json_retry_attempts)
    local res, err, raw_code = Retry.run(function()
        local r, e, rc = self:_performRequest({
            url = url,
            method = method,
            headers = headers,
            body = body_str,
            block_timeout = opts.block_timeout or self.json_block_timeout,
            total_timeout = opts.total_timeout or self.json_total_timeout,
            extra_secret = opts.extra_secret,
        })
        if not r then
            return nil, e, rc or e
        end
        return r, nil, r.code
    end, {
        attempts = attempts,
        base_delay = self.retry_base_delay,
        should_retry = function(r, _e, rc)
            if not r then return Retry.transient(rc) end
            return Retry.transient(r.code)
        end,
        sleep = function(s) self:_sleep(s) end,
        on_retry = opts.on_retry,
        is_cancelled = opts.is_cancelled,
    })

    if not res then
        return nil, err or "request failed", raw_code
    end

    if type(res.code) ~= "number" or res.code < 200 or res.code >= 300 then
        local safe_err = Redact.truncateError("HTTP " .. tostring(res.code), 120, self:_secrets(opts.extra_secret))
        return nil, safe_err, res.code
    end

    if res.code == 204 or not res.body or res.body == "" then
        return true, nil, res.code
    end

    if not JSON then
        return nil, "JSON decoder unavailable", res.code
    end
    local ok_dec, decoded = pcall(JSON.decode, res.body)
    if not ok_dec or decoded == nil then
        return nil, "invalid JSON response", res.code
    end
    return decoded, nil, res.code
end

-- Fetch all pages of a paginated Komga endpoint.
function KomgaClient:_fetchAllPages(build_url, parse_fn, opts)
    local items = {}
    local page = 0
    while page < MAX_PAGES do
        local raw, err, code = self:requestJson(build_url(page, PAGE_SIZE), opts)
        if not raw then
            return nil, err, code
        end
        local parsed = parse_fn(raw)
        for _, it in ipairs(parsed.items) do
            items[#items + 1] = it
        end
        page = page + 1
        if page >= (parsed.totalPages or 1) or #parsed.items == 0 then
            break
        end
    end
    return { items = items, totalElements = #items, totalPages = 1 }
end

-- Health check & auth verification (v2 with v1 fallback).
function KomgaClient:ping()
    local res, err, code = self:requestJson(KomgaParse.buildUserMeV2Url(self.base_url), { no_retry = true })
    if res then return true, res end
    if code == 404 then
        local res1, err1 = self:requestJson(KomgaParse.buildUserMeV1Url(self.base_url), { no_retry = true })
        if res1 then return true, res1 end
        return false, err1
    end
    return false, err
end

-- Generate a Komga API key using one-shot Basic Auth. Password is NEVER stored on self!
function KomgaClient:generateApiKey(username, password, comment)
    if type(username) ~= "string" or username == "" or type(password) ~= "string" or password == "" then
        return nil, "username and password are required"
    end
    local token = encodeBase64(username .. ":" .. password)
    local auth_header = "Basic " .. token
    local res, err, code = self:requestJson(KomgaParse.buildApiKeysUrl(self.base_url), {
        method = "POST",
        body = { comment = comment or "PReader Komga Extension" },
        basic_auth_header = auth_header,
        extra_secret = password,
        no_retry = true,
    })
    if not res then
        return nil, err, code
    end
    if type(res) == "table" and type(res.key) == "string" and res.key ~= "" then
        return res.key, nil, res
    end
    return nil, "server did not return an API key"
end

-- Libraries
function KomgaClient:getLibraries()
    local raw, err, code = self:requestJson(KomgaParse.buildLibrariesUrl(self.base_url))
    if not raw then return nil, err, code end
    return KomgaParse.parseLibraries(raw)
end

-- Series
function KomgaClient:getSeries(opts)
    local raw, err, code = self:requestJson(KomgaParse.buildSeriesUrl(self.base_url, opts))
    if not raw then return nil, err, code end
    return KomgaParse.parseSeriesPage(raw)
end

function KomgaClient:getAllSeries(opts)
    opts = opts or {}
    return self:_fetchAllPages(function(page, size)
        local p = {}
        for k, v in pairs(opts) do p[k] = v end
        p.page = page
        p.size = size
        p.unpaged = nil
        return KomgaParse.buildSeriesUrl(self.base_url, p)
    end, KomgaParse.parseSeriesPage)
end

function KomgaClient:searchSeries(query)
    return self:getAllSeries({ search = query or "", sort = "metadata.titleSort,asc" })
end

function KomgaClient:getNewSeries(page, size)
    local raw, err, code = self:requestJson(KomgaParse.buildNewSeriesUrl(self.base_url, page or 0, size or RECENCY_SIZE))
    if not raw then return nil, err, code end
    return KomgaParse.parseSeriesPage(raw)
end

function KomgaClient:getSeriesDetail(seriesId)
    local raw, err, code = self:requestJson(KomgaParse.buildSeriesDetailUrl(self.base_url, seriesId))
    if not raw then return nil, err, code end
    return KomgaParse.parseSeries(raw)
end

-- Full unpaged chapter list for a series, sorted by metadata.numberSort,asc.
function KomgaClient:getBooksForSeries(seriesId, opts)
    local raw, err, code = self:requestJson(KomgaParse.buildSeriesBooksUrl(self.base_url, seriesId, opts))
    if not raw then return nil, err, code end
    return KomgaParse.parseBooksPage(raw)
end

-- Books & Discovery
-- `limit` asks for just the first N books (hub card) instead of walking every page.
function KomgaClient:getBooksInProgress(limit)
    if limit then
        local raw, err, code = self:requestJson(KomgaParse.buildBooksInProgressUrl(self.base_url, 0, limit))
        if not raw then return nil, err, code end
        return KomgaParse.parseBooksPage(raw)
    end
    return self:_fetchAllPages(function(page, size)
        return KomgaParse.buildBooksInProgressUrl(self.base_url, page, size)
    end, KomgaParse.parseBooksPage)
end

function KomgaClient:getOnDeck(limit)
    if limit then
        local raw, err, code = self:requestJson(KomgaParse.buildOnDeckUrl(self.base_url, 0, limit))
        if not raw then return nil, err, code end
        return KomgaParse.parseBooksPage(raw)
    end
    return self:_fetchAllPages(function(page, size)
        return KomgaParse.buildOnDeckUrl(self.base_url, page, size)
    end, KomgaParse.parseBooksPage)
end

function KomgaClient:getLatestBooks(page, size)
    local raw, err, code = self:requestJson(KomgaParse.buildLatestBooksUrl(self.base_url, page or 0, size or RECENCY_SIZE))
    if not raw then return nil, err, code end
    return KomgaParse.parseBooksPage(raw)
end

function KomgaClient:getOneShots()
    local raw, err, code = self:requestJson(KomgaParse.buildBooksListUrl(self.base_url), {
        method = "POST",
        body = { condition = { oneShot = { operator = "isTrue" } } },
    })
    if not raw then return nil, err, code end
    return KomgaParse.parseBooksPage(raw)
end

function KomgaClient:searchBooks(query, seriesId)
    local raw, err, code = self:requestJson(KomgaParse.buildBooksUrl(self.base_url, {
        search = query or "",
        series_id = seriesId,
        page = 0,
        size = RECENCY_SIZE,
    }))
    if not raw then return nil, err, code end
    return KomgaParse.parseBooksPage(raw)
end

function KomgaClient:getBook(bookId)
    local raw, err, code = self:requestJson(KomgaParse.buildBookUrl(self.base_url, bookId))
    if not raw then return nil, err, code end
    return KomgaParse.parseBook(raw)
end

function KomgaClient:getNextBook(bookId)
    local raw, err, code = self:requestJson(KomgaParse.buildNextBookUrl(self.base_url, bookId), { no_retry = true })
    if not raw then
        if code == 404 then return nil, nil, 404 end
        return nil, err, code
    end
    return KomgaParse.parseBook(raw)
end

-- Collections
function KomgaClient:getCollections()
    return self:_fetchAllPages(function(page, size)
        return KomgaParse.buildCollectionsUrl(self.base_url, page, size)
    end, KomgaParse.parseCollectionsPage)
end

function KomgaClient:getSeriesForCollection(collectionId)
    return self:_fetchAllPages(function(page, size)
        return KomgaParse.buildCollectionSeriesUrl(self.base_url, collectionId, page, size)
    end, KomgaParse.parseSeriesPage)
end

-- Read Lists (Listas de lectura)
function KomgaClient:getReadLists()
    return self:_fetchAllPages(function(page, size)
        return KomgaParse.buildReadListsUrl(self.base_url, page, size)
    end, KomgaParse.parseReadListsPage)
end

function KomgaClient:getReadList(readListId)
    local raw, err, code = self:requestJson(KomgaParse.buildReadListDetailUrl(self.base_url, readListId))
    if not raw then return nil, err, code end
    return KomgaParse.parseReadList(raw)
end

function KomgaClient:getBooksForReadList(readListId)
    local raw, err, code = self:requestJson(KomgaParse.buildReadListBooksUrl(self.base_url, readListId))
    if not raw then return nil, err, code end
    return KomgaParse.parseBooksPage(raw)
end

-- Read progress sync
function KomgaClient:getReadProgress(bookId)
    local book, err, code = self:getBook(bookId)
    if not book then return nil, err, code end
    return book.readProgress, nil, 200
end

function KomgaClient:patchReadProgress(bookId, page, completed)
    local payload = {
        page = math.max(1, math.floor(tonumber(page) or 1)),
        completed = completed == true,
    }
    return self:requestJson(KomgaParse.buildBookReadProgressUrl(self.base_url, bookId), {
        method = "PATCH",
        body = payload,
    })
end

function KomgaClient:markBookRead(bookId)
    return self:requestJson(KomgaParse.buildBookReadProgressUrl(self.base_url, bookId), {
        method = "PATCH",
        body = { completed = true },
    })
end

function KomgaClient:markBookUnread(bookId)
    return self:requestJson(KomgaParse.buildBookReadProgressUrl(self.base_url, bookId), {
        method = "DELETE",
    })
end

function KomgaClient:markSeriesRead(seriesId)
    return self:requestJson(KomgaParse.buildSeriesReadProgressUrl(self.base_url, seriesId), {
        method = "POST",
    })
end

function KomgaClient:markSeriesUnread(seriesId)
    return self:requestJson(KomgaParse.buildSeriesReadProgressUrl(self.base_url, seriesId), {
        method = "DELETE",
    })
end

-- Pages (for AVIF/HEIF/JXL conversion)
function KomgaClient:getBookPages(bookId)
    local raw, err, code = self:requestJson(KomgaParse.buildBookPagesUrl(self.base_url, bookId))
    if not raw then return nil, err, code end
    return KomgaParse.parsePages(raw)
end

function KomgaClient:downloadBookPage(bookId, pageNumber, convertFormat)
    local url = KomgaParse.buildBookPageUrl(self.base_url, bookId, pageNumber, convertFormat)
    local headers = self:_buildHeaders({ accept = "*/*" })
    local res, err, code = Retry.run(function()
        local r, e, rc = self:_performRequest({
            url = url,
            method = "GET",
            headers = headers,
            block_timeout = self.block_timeout,
            total_timeout = 60,
        })
        if not r then return nil, e, rc or e end
        return r, nil, r.code
    end, {
        attempts = self.retry_attempts,
        base_delay = self.retry_base_delay,
        should_retry = function(r, _e, rc)
            if not r then return Retry.transient(rc) end
            return Retry.transient(r.code)
        end,
        sleep = function(s) self:_sleep(s) end,
    })
    if not res then return nil, err or "page download failed", code end
    if res.code == 403 then
        return nil, "HTTP 403: Komga user lacks PAGE_STREAMING role", 403
    end
    if type(res.code) ~= "number" or res.code < 200 or res.code >= 300 then
        return nil, "HTTP " .. tostring(res.code), res.code
    end
    if not res.body or #res.body == 0 then
        return nil, "empty page body", res.code
    end
    local ct = findHeaderCI(res.headers, "content-type")
    return res.body, nil, ct
end

-- Thumbnails / Cover images
function KomgaClient:_downloadImage(url)
    local headers = self:_buildHeaders({ accept = "image/jpeg, image/png, image/*" })
    local res, err, code = self:_performRequest({
        url = url,
        method = "GET",
        headers = headers,
        block_timeout = self.image_block_timeout or 10,
        total_timeout = self.image_total_timeout or 20,
    })
    if not res then return nil, err, code end
    if type(res.code) ~= "number" or res.code < 200 or res.code >= 300 then
        return nil, "HTTP " .. tostring(res.code), res.code
    end
    if not res.body or #res.body == 0 then
        return nil, "empty image", res.code
    end
    return res.body, nil, res.code
end

function KomgaClient:downloadSeriesThumbnail(seriesId)
    return self:_downloadImage(KomgaParse.buildSeriesThumbnailUrl(self.base_url, seriesId))
end

function KomgaClient:downloadBookThumbnail(bookId)
    return self:_downloadImage(KomgaParse.buildBookThumbnailUrl(self.base_url, bookId))
end

function KomgaClient:downloadCollectionThumbnail(collectionId)
    return self:_downloadImage(KomgaParse.buildCollectionThumbnailUrl(self.base_url, collectionId))
end

function KomgaClient:downloadReadListThumbnail(readListId)
    return self:_downloadImage(KomgaParse.buildReadListThumbnailUrl(self.base_url, readListId))
end

-- Streaming file download to `dest_part_path` with stall timeout (`block=15, total=-1`),
-- mid-file byte progress callback, mid-file cancel support, and exponential backoff retry.
-- opts: { on_progress = fn(downloaded_bytes, content_length), is_cancelled = fn() -> bool, on_retry = fn(attempt, max, delay) }
function KomgaClient:downloadFile(bookId, dest_part_path, opts)
    opts = opts or {}
    local url = KomgaParse.buildBookFileUrl(self.base_url, bookId)
    local headers = self:_buildHeaders({ accept = false })

    local result, err, code = Retry.run(function()
        if opts.is_cancelled and opts.is_cancelled() then
            return nil, "cancelled", "cancelled"
        end

        local fh, open_err = io.open(dest_part_path, "wb")
        if not fh then
            return nil, "cannot open destination file: " .. tostring(open_err), -1
        end

        local downloaded_bytes = 0
        local cancelled = false
        local write_err = nil

        local function streaming_sink(chunk, sink_err)
            if chunk == nil then
                return 1
            end
            if opts.is_cancelled and opts.is_cancelled() then
                cancelled = true
                return nil, "cancelled"
            end
            local ok_w, w_err = fh:write(chunk)
            if not ok_w then
                write_err = w_err or "disk write failed"
                return nil, write_err
            end
            downloaded_bytes = downloaded_bytes + #chunk
            if opts.on_progress then
                local keep = opts.on_progress(downloaded_bytes, nil)
                if keep == false then
                    cancelled = true
                    return nil, "cancelled"
                end
            end
            return 1
        end

        local function reset_part_file()
            pcall(function() fh:flush() end)
            pcall(function() fh:close() end)
            local new_fh, re_err = io.open(dest_part_path, "wb")
            if not new_fh then
                write_err = "cannot reopen destination file after redirect: " .. tostring(re_err)
                return false, write_err
            end
            fh = new_fh
            downloaded_bytes = 0
            return true
        end

        local r, req_err, req_code = self:_performRequest({
            url = url,
            method = "GET",
            headers = headers,
            sink = streaming_sink,
            on_redirect_reset = reset_part_file,
            block_timeout = self.block_timeout,
            total_timeout = self.total_timeout,
        })

        pcall(function() fh:flush() end)
        pcall(function() fh:close() end)

        if cancelled or req_code == "cancelled" or req_err == "cancelled" then
            os.remove(dest_part_path)
            return nil, "cancelled", "cancelled"
        end
        if write_err then
            os.remove(dest_part_path)
            return nil, write_err, -1
        end
        if not r then
            os.remove(dest_part_path)
            return nil, req_err or "download failed", req_code or req_err
        end
        if type(r.code) ~= "number" or r.code < 200 or r.code >= 300 then
            os.remove(dest_part_path)
            return nil, "HTTP " .. tostring(r.code), r.code
        end

        local cl_header = findHeaderCI(r.headers, "content-length")
        local content_length = cl_header and tonumber(cl_header) or nil
        if opts.on_progress then
            pcall(opts.on_progress, downloaded_bytes, content_length)
        end

        return {
            ok = true,
            code = r.code,
            bytes = downloaded_bytes,
            content_length = content_length,
            headers = r.headers,
        }, nil, r.code
    end, {
        attempts = opts.attempts or self.retry_attempts,
        base_delay = self.retry_base_delay,
        should_retry = function(r, _e, rc)
            if r and r.ok then return false end
            if rc == -1 or rc == "cancelled" then return false end
            return Retry.transient(rc)
        end,
        sleep = function(s) self:_sleep(s) end,
        on_retry = opts.on_retry,
        is_cancelled = opts.is_cancelled,
    })

    if not result then
        return nil, err or "download failed", code
    end
    return result, nil, result.code
end

return KomgaClient
