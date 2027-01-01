#!/usr/bin/env luajit
-- Core security regression tests for PReader hardening patches.

local repo_root = arg[1] or "."
package.path = repo_root .. "/frontend/?.lua;" .. repo_root .. "/?.lua;" .. package.path

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("[PASS] " .. name)
    else
        failed = failed + 1
        print("[FAIL] " .. name .. ": " .. tostring(err))
    end
end

-- Stub minimal KOReader modules needed to load LuaSettings, socketutil, and httpasync standalone
package.loaded["dump"] = function(t) return "return {}" end
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function(path, attr)
        local f = io.open(path, "rb")
        if f then
            f:close()
            if attr == "mode" then return "file" end
            return { mode = "file" }
        end
        return nil
    end,
}
package.loaded["logger"] = {
    dbg = function() end,
    info = function() end,
    warn = function() end,
    err = function() end,
}
package.loaded["util"] = {
    urlEncode = function(s) return s end,
}

-- 1. Test LuaSettings sandbox blocks arbitrary code execution AND bytecode chunks
local LuaSettings = require("luasettings")

test("LuaSettings loads valid table file", function()
    local tmp = "/tmp/preader_test_valid_settings.lua"
    local f = assert(io.open(tmp, "wb"))
    f:write('return { ["theme"] = "dark", ["count"] = 42 }\n')
    f:close()
    local s = LuaSettings:open(tmp)
    os.remove(tmp)
    assert(s:readSetting("theme") == "dark", "expected theme=dark")
    assert(s:readSetting("count") == 42, "expected count=42")
end)

test("LuaSettings blocks os.execute RCE in malicious .sdr metadata", function()
    local tmp = "/tmp/preader_test_rce_settings.lua"
    local marker = "/tmp/preader_rce_pwned_marker"
    os.remove(marker)
    local f = assert(io.open(tmp, "wb"))
    f:write('os.execute("touch ' .. marker .. '"); return { pwned = true }\n')
    f:close()
    local s = LuaSettings:open(tmp)
    os.remove(tmp)
    local m = io.open(marker, "rb")
    assert(m == nil, "CRITICAL: malicious os.execute ran inside LuaSettings!")
    assert(s:readSetting("pwned") == nil, "malicious settings should have been rejected")
end)

test("LuaSettings blocks Lua bytecode chunks (ESC magic)", function()
    local tmp = "/tmp/preader_test_bytecode.lua"
    local bc = string.dump(function() return { hacked = true } end)
    local f = assert(io.open(tmp, "wb"))
    f:write(bc)
    f:close()
    local s = LuaSettings:open(tmp)
    os.remove(tmp)
    assert(s:readSetting("hacked") == nil, "bytecode chunk must be rejected")
end)

-- 2. Test socketutil TLS defaults, case-insensitive header redaction, and URL redaction
package.loaded["device"] = { model = "Kobo_spaColour" }
package.loaded["version"] = { getShortVersion = function() return "PReader-2.0" end }
package.loaded["ffi/util"] = {
    template = function(fmt, ...)
        local args = { ... }
        return (fmt:gsub("%%(%d+)", function(i) return tostring(args[tonumber(i)] or "") end))
    end,
}
package.loaded["socket.http"] = { USERAGENT = "LuaSocket 3.0", TIMEOUT = 60 }
package.loaded["ssl.https"] = {
    TIMEOUT = 60,
    request = function(reqt) return 1, 200, {}, "HTTP/1.1 200 OK", reqt end,
}
package.loaded["ltn12"] = {
    sink = { table = function(t) return function() return 1 end, t end, file = function() return function() return 1 end end },
    source = { string = function(s) return function() return s end end },
}

-- Mock socket + ssl + socket.url for socketutil and httpasync redirect security tests
local mock_requests = {}
local mock_responses = {}

local function make_mock_sock()
    local s = {
        sent = "",
        resp_lines = nil,
        resp_body = "",
        line_idx = 1,
        body_sent = false,
    }
    function s:settimeout() end
    function s:connect(host, port)
        self.host = host
        self.port = port
        return 1
    end
    function s:sni(host)
        self.sni_host = host
    end
    function s:dohandshake()
        return 1
    end
    function s:send(data, i)
        self.sent = self.sent .. data:sub(i or 1)
        return #data
    end
    function s:receive(pattern)
        if not self.resp_lines then
            table.insert(mock_requests, {
                host = self.host,
                port = self.port,
                tls = self.is_tls == true,
                raw = self.sent,
            })
            local resp = table.remove(mock_responses, 1) or {
                lines = { "HTTP/1.1 200 OK", "Content-Length: 2", "" },
                body = "OK",
            }
            self.resp_lines = resp.lines
            self.resp_body = resp.body or ""
        end
        if pattern == "*l" then
            local line = self.resp_lines[self.line_idx]
            self.line_idx = self.line_idx + 1
            return line
        end
        if not self.body_sent then
            self.body_sent = true
            return self.resp_body
        end
        return nil, "closed"
    end
    function s:close() end
    return s
end

package.loaded["socket"] = {
    tcp = function()
        return make_mock_sock()
    end,
}

package.loaded["ssl"] = {
    wrap = function(sock, params)
        sock.is_tls = true
        sock.ssl_params = params
        return sock
    end,
}

package.loaded["socket.url"] = {
    parse = function(url)
        if type(url) ~= "string" then return nil end
        local scheme, rest = url:match("^([a-zA-Z][a-zA-Z0-9+.-]*)://(.*)$")
        if not scheme then return nil end
        local authority, path_query = rest:match("^([^/]+)(/.*)$")
        if not authority then
            authority = rest
            path_query = "/"
        end
        local host, port_str = authority:match("^([^:]+):(%d+)$")
        if not host then host = authority end
        local path, query = path_query:match("^([^?]*)%?(.*)$")
        if not path then path = path_query end
        return {
            scheme = scheme:lower(),
            host = host,
            port = port_str and tonumber(port_str) or nil,
            path = path,
            query = query,
        }
    end,
    build = function(parsed)
        local port = parsed.port and (":" .. tostring(parsed.port)) or ""
        local query = parsed.query and ("?" .. parsed.query) or ""
        return string.format("%s://%s%s%s%s", parsed.scheme, parsed.host, port, parsed.path or "/", query)
    end,
    absolute = function(base, rel)
        if rel:match("^[a-zA-Z][a-zA-Z0-9+.-]*://") then
            return rel
        end
        local p = package.loaded["socket.url"].parse(base)
        if not p then return rel end
        local port = p.port and (":" .. tostring(p.port)) or ""
        if rel:sub(1, 1) == "/" then
            return string.format("%s://%s%s%s", p.scheme, p.host, port, rel)
        end
        return string.format("%s://%s%s/%s", p.scheme, p.host, port, rel)
    end,
}

local socketutil = require("socketutil")
local HttpAsync = require("httpasync")

test("socketutil User-Agent rebranded to PReader", function()
    assert(socketutil.USER_AGENT:find("^PReader/"), "UA must start with PReader/: " .. tostring(socketutil.USER_AGENT))
    assert(socketutil.USER_AGENT:find("AlPeFe/PReader", 1, true), "UA must reference AlPeFe/PReader")
end)

test("socketutil enforces verify=peer and TLS 1.2+ options when CA bundle exists", function()
    local reqt = { url = "https://komga.example/api/v1/series" }
    socketutil.applyTLSDefaults(reqt, false)
    assert(reqt.options ~= nil, "TLS options must be set")
    if socketutil.getCACertBundle() then
        assert(reqt.verify == "peer", "expected verify=peer when CA bundle available")
        assert(reqt.cafile ~= nil, "expected cafile to be populated")
    end
    local insecure_reqt = { url = "https://lan.local:25600" }
    socketutil.applyTLSDefaults(insecure_reqt, true)
    assert(insecure_reqt.verify == "none", "explicit opt-in allow_insecure must set verify=none")
end)

test("socketutil.redact_headers covers X-API-Key, Authorization, Cookie, and CF-Access headers", function()
    local redacted = socketutil.redact_headers({
        ["X-API-Key"] = "super-secret-komga-key",
        ["Authorization"] = "Basic dXNlcjpwYXNz",
        ["Authentication"] = "Bearer tok123",
        ["x-auth-key"] = "kosync-md5",
        ["Cookie"] = "SESSION=abc",
        ["Set-Cookie"] = "SESSION=xyz",
        ["CF-Access-Client-Secret"] = "cf-secret-999",
        ["cf-access-client-id"] = "cf-id-123.access",
        ["Accept"] = "application/json",
    })
    assert(redacted["X-API-Key"] == "REDACTED", "X-API-Key not redacted")
    assert(redacted["Authorization"] == "REDACTED", "Authorization not redacted")
    assert(redacted["Authentication"] == "REDACTED", "Authentication not redacted")
    assert(redacted["x-auth-key"] == "REDACTED", "x-auth-key not redacted")
    assert(redacted["Cookie"] == "REDACTED", "Cookie not redacted")
    assert(redacted["Set-Cookie"] == "REDACTED", "Set-Cookie not redacted")
    assert(redacted["CF-Access-Client-Secret"] == "REDACTED", "CF-Access-Client-Secret not redacted")
    assert(redacted["cf-access-client-id"] == "REDACTED", "CF-Access-Client-Id not redacted")
    assert(redacted["Accept"] == "application/json", "Accept should stay intact")
end)

test("socketutil.redact_request redacts CF-Access properties and headers", function()
    local r = socketutil.redact_request({
        url = "https://bob:pw123@komga.example/api?token=abc",
        password = "pw123",
        cf_access_client_secret = "cf-sec",
        cf_access_client_id = "cf-id",
        headers = {
            ["CF-Access-Client-Secret"] = "cf-sec-hdr",
            ["CF-Access-Client-Id"] = "cf-id-hdr",
        },
    })
    assert(r.password == "REDACTED", "password not redacted")
    assert(r.cf_access_client_secret == "REDACTED", "cf_access_client_secret not redacted")
    assert(r.cf_access_client_id == "REDACTED", "cf_access_client_id not redacted")
    assert(r.headers["CF-Access-Client-Secret"] == "REDACTED", "header CF-Access-Client-Secret not redacted")
    assert(r.headers["CF-Access-Client-Id"] == "REDACTED", "header CF-Access-Client-Id not redacted")
    assert(not r.url:find("pw123", 1, true), "url password leaked")
end)

test("socketutil.redact_url strips userinfo and sensitive query params", function()
    local u = socketutil.redact_url("https://alice:hunter2@komga.home:25600/opds?api_key=SECRET123&page=1&token=XYZ")
    assert(not u:find("hunter2", 1, true), "password leaked in URL: " .. u)
    assert(not u:find("SECRET123", 1, true), "api_key leaked in URL: " .. u)
    assert(not u:find("XYZ", 1, true), "token leaked in URL: " .. u)
    assert(u:find("page=1", 1, true), "non-sensitive query param should stay intact: " .. u)
end)

-- 3. Test httpasync redirect HTTPS->HTTP downgrade blocking & cross-origin auth stripping
test("httpasync blocks HTTPS -> HTTP redirect downgrade", function()
    mock_requests = {}
    mock_responses = {
        {
            lines = {
                "HTTP/1.1 302 Found",
                "Location: http://komga.example/insecure-target",
                "",
            },
            body = "",
        },
    }
    local ok, err = HttpAsync.fetch_url("https://komga.example/api/v1/books/1/file", 0, {
        ["X-API-Key"] = "komga-secret",
        ["CF-Access-Client-Secret"] = "cf-secret",
    })
    assert(ok == false, "HTTPS -> HTTP downgrade redirect MUST fail")
    assert(tostring(err):find("downgrade", 1, true), "expected downgrade error, got: " .. tostring(err))
    assert(#mock_requests == 1, "must NOT issue second HTTP request on downgrade")
end)

test("httpasync strips auth & CF-Access headers on cross-origin redirect", function()
    mock_requests = {}
    mock_responses = {
        {
            lines = {
                "HTTP/1.1 302 Found",
                "Location: https://cdn.other-origin.example/chapter.cbz",
                "",
            },
            body = "",
        },
        {
            lines = {
                "HTTP/1.1 200 OK",
                "Content-Length: 4",
                "",
            },
            body = "DATA",
        },
    }
    local ok, body = HttpAsync.fetch_url("https://komga.example/api/v1/books/1/file", 0, {
        ["Authorization"] = "Basic dXNlcjpwYXNz",
        ["Cookie"] = "SESSION=secretcookie",
        ["X-API-Key"] = "komga-api-secret",
        ["CF-Access-Client-Secret"] = "cf-access-secret-val",
        ["CF-Access-Client-Id"] = "cf-access-id-val",
        ["Accept"] = "application/octet-stream",
    })
    assert(ok == true and body == "DATA", "expected successful cross-origin fetch")
    assert(#mock_requests == 2, "expected 2 requests (origin + redirect)")
    local first_raw = mock_requests[1].raw
    local second_raw = mock_requests[2].raw
    assert(first_raw:find("cf-access-secret-val", 1, true), "first request should include CF-Access-Client-Secret")
    assert(not second_raw:find("dXNlcjpwYXNz", 1, true), "Authorization leaked on cross-origin redirect!")
    assert(not second_raw:find("secretcookie", 1, true), "Cookie leaked on cross-origin redirect!")
    assert(not second_raw:find("komga-api-secret", 1, true), "X-API-Key leaked on cross-origin redirect!")
    assert(not second_raw:find("cf-access-secret-val", 1, true), "CF-Access-Client-Secret leaked on cross-origin redirect!")
    assert(not second_raw:find("cf-access-id-val", 1, true), "CF-Access-Client-Id leaked on cross-origin redirect!")
    assert(second_raw:find("Accept: application/octet-stream", 1, true), "non-sensitive Accept header should be preserved")
end)

test("httpasync preserves auth headers on same-origin HTTPS redirect", function()
    mock_requests = {}
    mock_responses = {
        {
            lines = {
                "HTTP/1.1 301 Moved Permanently",
                "Location: /api/v1/books/1/file?dl=1",
                "",
            },
            body = "",
        },
        {
            lines = {
                "HTTP/1.1 200 OK",
                "Content-Length: 2",
                "",
            },
            body = "OK",
        },
    }
    local ok, body = HttpAsync.fetch_url("https://komga.example/api/v1/books/1", 0, {
        ["X-API-Key"] = "same-origin-key",
        ["CF-Access-Client-Secret"] = "same-origin-cf-secret",
    })
    assert(ok == true and body == "OK", "expected successful same-origin redirect")
    assert(#mock_requests == 2, "expected 2 requests")
    assert(mock_requests[2].raw:find("same-origin-key", 1, true), "X-API-Key should be preserved on same-origin redirect")
    assert(mock_requests[2].raw:find("same-origin-cf-secret", 1, true), "CF-Access-Client-Secret should be preserved on same-origin redirect")
end)

-- 4. Test build-kobo-clara-colour.py Zip Slip rejection & packaging self-test
test("build-kobo-clara-colour.py rejects Zip Slip and passes integrity self-test", function()
    local script = repo_root .. "/tools/build-kobo-clara-colour.py"
    local cmd = string.format('python3 %q --verify-only --repo %q >/dev/null 2>&1', script, repo_root)
    local rc = os.execute(cmd)
    assert(rc == 0 or rc == true, "build-kobo-clara-colour.py --verify-only self-test failed (rc=" .. tostring(rc) .. ")")
end)

-- 5. Test Kobo koreader.sh crash-log sanitization & POSIX syntax
test("platform/kobo/koreader.sh passes sh -n and redacts secrets in crash.log", function()
    local koreader_sh = repo_root .. "/platform/kobo/koreader.sh"
    local preader_sh = repo_root .. "/platform/kobo/preader.sh"
    local rc_sh = os.execute(string.format('sh -n %q %q', koreader_sh, preader_sh))
    assert(rc_sh == 0 or rc_sh == true, "sh -n failed on Kobo launcher scripts")

    -- Extract and execute ko_sanitize_stream from koreader.sh on synthetic crash log lines
    local sample = table.concat({
        'X-API-Key: supersecret_api_key_99',
        '["X-API-Key"] = "quoted_api_key_88",',
        'Authorization: Basic dXNlcjpwYXNzd29yZA==',
        'Authorization: Bearer jwt_secret_token_77',
        'CF-Access-Client-Secret: cf_secret_66',
        'CF-Access-Client-Id: cf_id_55.access',
        'ERROR fetching https://alice:hunter2@komga.home:25600/api/v1/series',
        'Normal stack trace: frontend/ui/kaleido_manga.lua:42: ok',
    }, "\n") .. "\n"

    local tmp_in = "/tmp/preader_test_crash_in.log"
    local tmp_out = "/tmp/preader_test_crash_out.log"
    local fi = assert(io.open(tmp_in, "wb"))
    fi:write(sample)
    fi:close()

    local py_extract = string.format(
        [[python3 -c '
import re, subprocess, sys
src = open(sys.argv[1]).read()
m = re.search(r"ko_sanitize_stream\(\)\s*\{.*?\n\}", src, re.S)
assert m, "ko_sanitize_stream function not found in koreader.sh"
script = m.group(0) + "\nko_sanitize_stream < " + repr(sys.argv[2]) + " > " + repr(sys.argv[3]) + "\n"
subprocess.check_call(["sh", "-c", script])
' %q %q %q]],
        koreader_sh, tmp_in, tmp_out
    )
    local rc_san = os.execute(py_extract)
    assert(rc_san == 0 or rc_san == true, "ko_sanitize_stream failed to execute")

    local fo = assert(io.open(tmp_out, "rb"))
    local cleaned = fo:read("*a")
    fo:close()
    os.remove(tmp_in)
    os.remove(tmp_out)

    assert(not cleaned:find("supersecret_api_key_99", 1, true), "X-API-Key leaked: " .. cleaned)
    assert(not cleaned:find("quoted_api_key_88", 1, true), "quoted X-API-Key leaked: " .. cleaned)
    assert(not cleaned:find("dXNlcjpwYXNzd29yZA==", 1, true), "Basic auth leaked: " .. cleaned)
    assert(not cleaned:find("jwt_secret_token_77", 1, true), "Bearer token leaked: " .. cleaned)
    assert(not cleaned:find("cf_secret_66", 1, true), "CF-Access-Client-Secret leaked: " .. cleaned)
    assert(not cleaned:find("cf_id_55.access", 1, true), "CF-Access-Client-Id leaked: " .. cleaned)
    assert(not cleaned:find("hunter2", 1, true), "URL user:pass@ leaked: " .. cleaned)
    assert(cleaned:find("frontend/ui/kaleido_manga.lua:42: ok", 1, true), "normal log line was corrupted: " .. cleaned)
end)

-- 6. Test PReader native Spanish (es) localization overlay & gettext hook
local PReaderI18n = require("ui/preader_i18n")

test("preader_i18n translates core, ReaderManga/Webtoon, Komga, and Biblioteca Visual strings in Spanish", function()
    assert(PReaderI18n.isSpanish("es") == true, "es should match Spanish")
    assert(PReaderI18n.isSpanish("es_ES") == true, "es_ES should match Spanish")
    assert(PReaderI18n.isSpanish("es-MX") == true, "es-MX should match Spanish")
    assert(PReaderI18n.isSpanish("en_US") == false, "en_US must not match Spanish")
    assert(PReaderI18n.isSpanish("fr") == false, "fr must not match Spanish")

    assert(PReaderI18n.translate("Exit PReader?", "es") == "¿Salir de PReader?")
    assert(PReaderI18n.translate("Restart PReader", "es_ES") == "Reiniciar PReader")
    assert(PReaderI18n.translate("Manga Mode (Clara Colour)", "es") == "Modo Manga (Clara Colour)")
    assert(PReaderI18n.translate("Webtoon Mode (Vertical Scroll)", "es") == "Modo Webtoon (desplazamiento vertical)")
    assert(PReaderI18n.translate("Webtoon Mode auto-enabled (Vertical Scroll).", "es") == "Modo Webtoon activado automáticamente (desplazamiento vertical).")
    assert(PReaderI18n.translate("Smart Margin Auto-Crop (Fast FFI)", "es") == "Recorte automático de márgenes")
    assert(PReaderI18n.translate("Manga Contrast LUT: %1", "es") == "Contraste de tinta: %1")
    assert(PReaderI18n.translate("4× RAM B&W Cache Compaction", "es") == "Caché B&N compacta (4× menos RAM)")
    assert(PReaderI18n.translate("Auto-rotate to Landscape", "es") == "Girar automáticamente")
    assert(PReaderI18n.translate("Off", "es") == "Apagado", "must match upstream's es catalog, which has priority")
    assert(PReaderI18n.translate("Stream Now (No Download)", "es") == "Leer en streaming (Sin descargar)")
    assert(PReaderI18n.translate("Read Lists", "es") == "Listas de lectura")
    assert(PReaderI18n.translate("Visual Library", "es") == "Biblioteca Visual")
    assert(PReaderI18n.translate("Continue reading (%1)", "es") == "Continuar leyendo (%1)")
end)

test("preader_i18n passes through English and non-Spanish locales untouched", function()
    assert(PReaderI18n.getLanguageTable("en_US") == nil, "en_US should have no overlay table")
    assert(PReaderI18n.getLanguageTable("fr_FR") == nil, "fr_FR should have no overlay table")
    assert(PReaderI18n.translate("Exit PReader?", "en_US") == "Exit PReader?")
    assert(PReaderI18n.translate("Webtoon Mode (Vertical Scroll)", "fr") == "Webtoon Mode (Vertical Scroll)")
    assert(PReaderI18n.translate("Untranslated Custom String 123", "es") == "Untranslated Custom String 123")
end)

test("gettext.lua hooks preader_i18n fallback for es without breaking upstream .mo priority", function()
    package.loaded["ffi/posix_h"] = true
    local GetText = require("gettext")
    local orig_loadMO = GetText.loadMO
    -- Simulate missing .mo file on dev host: Spanish overlay must still activate
    GetText.loadMO = function() return false end
    local ok_es = GetText.changeLang("es_ES")
    assert(ok_es == true, "changeLang('es_ES') should succeed via preader_i18n overlay")
    assert(GetText("Exit PReader?") == "¿Salir de PReader?", "gettext must return Spanish overlay string")
    assert(GetText("Webtoon Mode (Vertical Scroll)") == "Modo Webtoon (desplazamiento vertical)")
    -- Upstream .mo translation must take precedence over overlay if present
    GetText.translation["Exit PReader?"] = "UPSTREAM_MO_WIN"
    assert(GetText("Exit PReader?") == "UPSTREAM_MO_WIN", "upstream .mo entry must retain precedence")
    -- Switching back to C / en_US clears overlay and passes English through
    GetText.changeLang("en_US")
    assert(GetText("Exit PReader?") == "Exit PReader?", "en_US must pass English through")
    GetText.loadMO = orig_loadMO
end)

-- 7. Test REAL frontend/version.lua compatibility with build-kobo-clara-colour.py git-rev format
test("build-kobo-clara-colour.py git-rev format is 100% compatible with real frontend/version.lua", function()
    package.loaded["version"] = nil
    local RealVersion = require("version")
    RealVersion.rev = "v2026.07.3-PReader-0-gcaec6c1_kobo"
    RealVersion.short = nil
    RealVersion.version = nil
    RealVersion.commit = nil
    local short_v = RealVersion:getShortVersion()
    assert(short_v == "2026.07.3", "expected short version 2026.07.3, got: " .. tostring(short_v))
    local norm_v, commit = RealVersion:getNormalizedCurrentVersion()
    assert(norm_v and norm_v >= 2021070000, "normalized version must exceed QuickStart force threshold: " .. tostring(norm_v))
    assert(commit == "caec6c1", "expected commit caec6c1, got: " .. tostring(commit))
    local plat = RealVersion:getCurrentPlatform()
    assert(plat == "kobo", "expected platform kobo, got: " .. tostring(plat))
end)

-- 8. Test LuaSettings bundled plugin defaults allowlist (gestures & hotkeys) + RCE block on non-bundled paths
test("LuaSettings loads bundled gestures.koplugin and hotkeys.koplugin defaults.lua cleanly", function()
    package.loaded["device"] = {
        model = "Kobo_spaColour",
        hasFrontlight = function() return true end,
        hasNaturalLight = function() return true end,
        hasWifiToggle = function() return true end,
        hasKeys = function() return false end,
        hasKeyboard = function() return false end,
        supportsGamepad = function() return false end,
        isTouchDevice = function() return true end,
        isKindle = function() return false end,
        isKobo = function() return true end,
        isAndroid = function() return false end,
        hasColorScreen = function() return true end,
    }
    package.loaded["util"] = {
        urlEncode = function(s) return s end,
        arrayContains = function() return false end,
    }
    -- Note: LuaSettings checks relative path plugins/<name>.koplugin/defaults.lua
    local orig_io_open = io.open
    local orig_loadfile = loadfile
    io.open = function(p, m)
        if type(p) == "string" and p:match("^plugins/") then
            return orig_io_open(repo_root .. "/" .. p, m)
        end
        return orig_io_open(p, m)
    end
    loadfile = function(p, m, env)
        if type(p) == "string" and p:match("^plugins/") then
            return orig_loadfile(repo_root .. "/" .. p, m, env)
        end
        return orig_loadfile(p, m, env)
    end
    local ok_run, err_run = pcall(function()
        local g = LuaSettings:open("plugins/gestures.koplugin/defaults.lua")
        assert(type(g:readSetting("gesture_fm")) == "table", "gesture_fm table must load from gestures defaults.lua")
        assert(type(g:readSetting("gesture_reader")) == "table", "gesture_reader table must load from gestures defaults.lua")

        local h = LuaSettings:open("plugins/hotkeys.koplugin/defaults.lua")
        assert(type(h.data) == "table" and next(h.data) ~= nil, "hotkeys defaults.lua must load non-empty table")

        -- Non-bundled path (e.g. .sdr or /tmp) MUST NOT have require() access
        local tmp = "/tmp/preader_test_require_blocked.lua"
        local f = assert(orig_io_open(tmp, "wb"))
        f:write('local d = require("device"); return { leaked = true }\n')
        f:close()
        local bad = LuaSettings:open(tmp)
        os.remove(tmp)
        assert(bad:readSetting("leaked") == nil, "require() MUST be blocked outside bundled plugin defaults.lua!")

        -- Traversal path disguised as plugins/../tmp/defaults.lua MUST be blocked
        local bad_trav = LuaSettings:open("plugins/../tmp/preader_trav/defaults.lua")
        assert(next(bad_trav.data) == nil, "traversal path must not get plugin defaults allowlist")
    end)
    io.open = orig_io_open
    loadfile = orig_loadfile
    assert(ok_run, err_run)
end)

-- 7. UI: menus, first boot defaults and quickstart guide
local function readRepoFile(rel)
    local f = assert(io.open(repo_root .. "/" .. rel, "rb"))
    local data = f:read("*a")
    f:close()
    return data
end

local function withModules(modules, fn)
    local saved = {}
    for name, mod in pairs(modules) do
        saved[name] = package.loaded[name] or false
        package.loaded[name] = mod
    end
    local ok, err = pcall(fn)
    for name, mod in pairs(saved) do package.loaded[name] = mod or nil end
    assert(ok, err)
end

local SEPARATOR = "----------------------------"
local function loadOrder(name)
    local order
    withModules({ device = { hasExitOptions = function() return true end } }, function()
        order = dofile(repo_root .. "/frontend/ui/elements/" .. name .. "_menu_order.lua")
    end)
    return order
end

local TABS = {
    filemanager = "filemanager_settings setting tools search plus_menu main",
    reader = "navi typeset setting tools search filemanager main",
}

test("Menus: every entry has one place, Biblioteca Visual and Komga come first", function()
    for name, tabs in pairs(TABS) do
        local order = loadOrder(name)
        assert(table.concat(order["KOMenu:menu_buttons"], " ") == tabs, name .. ": top level tabs of v2026.07.1")
        local seen = {}
        for menu, items in pairs(order) do
            for _, id in ipairs(items) do
                if id ~= SEPARATOR then
                    assert(not seen[id], ("%s: %s is both in %s and %s"):format(name, id, tostring(seen[id]), menu))
                    seen[id] = menu
                end
            end
        end
        for menu in pairs(order) do
            assert(menu == "KOMenu:menu_buttons" or seen[menu], name .. ": submenu out of reach: " .. menu)
        end
        assert(order.main[1] == "preader_library" and order.main[2] == "komga", name .. ": first entries")
    end
    assert(loadOrder("reader").typeset[1] == "preader_manga", "Modo Manga comes first")
end)

test("Menus: KOReader's MenuSorter keeps every entry, and each tab fits on one page", function()
    -- What only exists with a plugin disabled by default, or on other devices
    local absent = {}
    for id in ([[autoturn battery_statistics book_shortcuts calibre find_book_in_calibre_catalog cloudstorage
        doc_setting_tweak exporter move_to_archive news_downloader speed_reading_module_perception_expander
        qrclipboard system_statistics text_editor synchronize_time terminal vocabbuilder wallabag ssh
        toggle_bookmark start_content_selection start_bq plus_menu]]):gmatch("%S+") do absent[id] = true end
    for name in pairs(TABS) do
        for _, everything in ipairs({ true, false }) do
            local order, items, expected = loadOrder(name), {}, 0
            for _, ids in pairs(order) do
                for _, id in ipairs(ids) do
                    if id ~= SEPARATOR and (everything or not absent[id]) then items[id] = { text = id } end
                end
            end
            for _ in pairs(items) do expected = expected + 1 end
            items["KOMenu:menu_buttons"] = {}
            local tabs
            withModules({
                datastorage = { getSettingsDir = function() return "/nonexistent" end },
                dbg = { dassert = function(v, msg) assert(v, msg) end },
                ["ffi/util"] = { orderedPairs = pairs },
                gettext = function(str) return str end,
                ["ui/menusorter"] = false,
            }, function()
                package.loaded["ui/menusorter"] = nil
                tabs = require("ui/menusorter"):mergeAndSort(name, items, order)
            end)
            local found = 0
            local function count(menu)
                for _, item in ipairs(menu) do
                    found = found + 1
                    assert(not item.text:find("NEW:", 1, true), name .. ": orphan " .. item.text)
                    if item.sub_item_table then count(item.sub_item_table) end
                end
            end
            for _, tab in ipairs(tabs) do
                found = found + 1
                count(tab)
                assert(everything or tab.id == "navi" or tab.id == "typeset" or #tab <= 10,
                    ("%s: %s needs a second page (%d entries)"):format(name, tab.id, #tab))
            end
            assert(found == expected, ("%s: %d entries out of %d"):format(name, found, expected))
        end
    end
end)

test("reader.lua: new installs start in the library with a slim status bar, existing ones are left alone", function()
    local src = readRepoFile("reader.lua")
    local s = assert(src:find('if G_reader_settings:hasNot("preader_defaults_applied") then', 1, true))
    local e = assert(src:find("\nlocal device_id", s, true))
    local function boot(store)
        local chunk = assert(loadstring(src:sub(s, e)))
        setfenv(chunk, { pairs = pairs, G_reader_settings = {
            hasNot = function(_, k) return store[k] == nil end,
            readSetting = function(_, k) return store[k] end,
            saveSetting = function(_, k, v) store[k] = v end,
        } })
        chunk()
        return store
    end
    local fresh = boot({})
    assert(fresh.start_with == "library", "start screen")
    assert(fresh.kopt_zoom_mode_genus == 4 and fresh.kopt_zoom_mode_type == 2, "fit page")
    assert(fresh.reader_footer_mode == 1, "visible")
    -- Every setting must exist in ReaderFooter, with the same type
    local footer_src = readRepoFile("frontend/apps/reader/modules/readerfooter.lua")
    local defaults = footer_src:match("\nReaderFooter%.default_settings = (%b{})")
    for key, value in pairs(fresh.footer) do
        local default = assert(defaults:match("\n    " .. key .. " = ([^,\n]+)"), "unknown footer setting " .. key)
        if default == "true" or default == "false" then assert(type(value) == "boolean", key) end
        if tonumber(default) then assert(type(value) == "number", key) end
    end
    assert(footer_src:find("\n        dot    = ", 1, true), "separator")

    assert(boot({ start_with = "last" }).start_with == "last", "own choice")
    local imported = boot({ last_migration_date = 20260623 })
    assert(imported.start_with == nil and imported.footer == nil, "settings of an existing KOReader")
    local updated = boot({ preader_defaults_applied = true })
    assert(updated.start_with == nil and updated.footer == nil, "PReader update")
end)

test("quickstart: Spanish guide is short and names the real menu entries", function()
    local src = readRepoFile("frontend/ui/quickstart.lua")
    assert(not src:find("3×3", 1, true), "the grid is 3×2")
    local guide = assert(src:match("(# Guía rápida de PReader.-)Generado por PReader"))
    assert(#guide < 3000, "two screens at most: " .. #guide)
    local menu_icon = 'appbar.menu.svg"/> ➔ **'
    local komga = assert(readRepoFile("plugins/komga.koplugin/common/l10n.lua"):match('%["Komga Manga"%] = "([^"]+)"'))
    for _, text in ipairs({ "3×2", menu_icon .. "Biblioteca Visual**", menu_icon .. komga .. "**",
            menu_icon .. "Ajustes de Biblioteca**", 'appbar.typeset.svg"/> ➔ **Modo Manga**', "➔ **Iniciar con**" }) do
        assert(guide:find(text, 1, true), "missing: " .. text)
    end
    for icon in guide:gmatch('src="([^"]+)"') do readRepoFile(icon) end
    -- Without it crengine hyphenates in English: "Bib-lioteca"
    assert(src:find([[isSpanish(language) then
                -- crengine hyphenates with the language of the document
                quickstart_html = quickstart_html:gsub('<html>', '<html lang="es">')]], 1, true), "language of the document")
    assert(readRepoFile("frontend/apps/filemanager/filemanagerconverter.lua"):find("<html>\\n", 1, true), "tag to replace")
end)

test("preader_i18n: the Modo Manga switch fits in one line", function()
    local label = dofile(repo_root .. "/frontend/ui/preader_i18n.lua").ES["One-Tap Manga Mode (RTL + Spread Split)"]
    assert(label == "Modo Manga (RTL + Dobles páginas)", label)
    assert(readRepoFile("frontend/apps/reader/modules/readermanga.lua"):find('_("One-Tap Manga Mode (RTL + Spread Split)")', 1, true))
end)

print(string.format("\nCore Security Tests: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
