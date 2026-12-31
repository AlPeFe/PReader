-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Sensitive Header, URL & Log Redaction
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local Redact = {}

local SENSITIVE_HEADERS = {
    ["x-api-key"] = true,
    ["authorization"] = true,
    ["proxy-authorization"] = true,
    ["cookie"] = true,
    ["set-cookie"] = true,
    ["x-auth-token"] = true,
    ["api-key"] = true,
    ["cf-access-client-id"] = true,
    ["cf-access-client-secret"] = true,
    ["cf-access-jwt-assertion"] = true,
}

local function escapePattern(s)
    return (s:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

function Redact.isSensitiveHeader(name)
    if type(name) ~= "string" then return false end
    return SENSITIVE_HEADERS[name:lower()] == true
end

function Redact.redactHeaders(headers)
    if type(headers) ~= "table" then return {} end
    local safe = {}
    for k, v in pairs(headers) do
        if Redact.isSensitiveHeader(k) then
            safe[k] = "[REDACTED]"
        else
            safe[k] = v
        end
    end
    return safe
end

-- Redacts credentials in URLs like https://user:pass@host/path or http://token@host
function Redact.redactUrl(url)
    if type(url) ~= "string" then return "" end
    -- Replace scheme://userinfo@host with scheme://[REDACTED]@host
    local out = url:gsub("(%w[%w+%.%-]*://)([^/%?#@]+)@", "%1[REDACTED]@")
    -- Also redact api_key / token / password query parameters if ever present
    out = out:gsub("([%?&])([Aa][Pp][Ii]_?[Kk][Ee][Yy]=)([^&#]*)", "%1%2[REDACTED]")
    out = out:gsub("([%?&])([Tt][Oo][Kk][Ee][Nn]=)([^&#]*)", "%1%2[REDACTED]")
    out = out:gsub("([%?&])([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]=)([^&#]*)", "%1%2[REDACTED]")
    return out
end

-- Redacts URLs, inline header dumps, and explicit secret strings from any log message.
function Redact.redactString(text, secrets)
    if text == nil then return "" end
    local out = tostring(text)
    out = Redact.redactUrl(out)
    -- Redact inline header-like patterns (case-insensitive)
    out = out:gsub("([Xx]%-[Aa][Pp][Ii]%-[Kk][Ee][Yy]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    out = out:gsub("([Cc][Ff]%-[Aa][Cc][Cc][Ee][Ss][Ss]%-[Cc][Ll][Ii][Ee][Nn][Tt]%-[Ss][Ee][Cc][Rr][Ee][Tt]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    out = out:gsub("([Cc][Ff]%-[Aa][Cc][Cc][Ee][Ss][Ss]%-[Cc][Ll][Ii][Ee][Nn][Tt]%-[Ii][Dd]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    out = out:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*)([Bb][Aa][Ss][Ii][Cc]%s+[^%s,;\"']+)", "%1[REDACTED]")
    out = out:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*)([Bb][Ee][Aa][Rr][Ee][Rr]%s+[^%s,;\"']+)", "%1[REDACTED]")
    out = out:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=]%s*)([^%s,;\"']+)", "%1[REDACTED]")
    out = out:gsub("([Ss][Ee][Tt]%-)?([Cc][Oo][Oo][Kk][Ii][Ee]%s*[:=]%s*)([^\r\n]+)", "%1%2[REDACTED]")
    if type(secrets) == "table" then
        for _, sec in ipairs(secrets) do
            if type(sec) == "string" and #sec >= 4 then
                out = out:gsub(escapePattern(sec), "[REDACTED]")
            end
        end
    end
    return out
end

function Redact.redactRequest(req)
    if type(req) ~= "table" then return {} end
    local safe = {}
    for k, v in pairs(req) do
        local kl = type(k) == "string" and k:lower() or ""
        if kl == "password" or kl == "user" or kl == "api_key" or kl == "token"
            or kl == "cf_access_client_id" or kl == "cf_access_client_secret" then
            safe[k] = "[REDACTED]"
        elseif kl == "headers" and type(v) == "table" then
            safe[k] = Redact.redactHeaders(v)
        elseif kl == "url" and type(v) == "string" then
            safe[k] = Redact.redactUrl(v)
        else
            safe[k] = v
        end
    end
    return safe
end

-- Safe single-line error truncation with credential redaction.
function Redact.truncateError(err, max_len, secrets)
    max_len = max_len or 200
    if err == nil then return "unknown error" end
    local s = Redact.redactString(tostring(err), secrets)
    s = s:gsub("[%c]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s > max_len then
        return s:sub(1, math.max(1, max_len - 3)) .. "..."
    end
    return s
end

return Redact
