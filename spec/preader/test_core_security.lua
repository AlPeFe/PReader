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

-- Stub minimal KOReader modules needed to load LuaSettings and socketutil standalone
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
package.loaded["util"] = {}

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
package.loaded["version"] = { getShortVersion = function() return "PReader-1.0" end }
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
package.loaded["socket"] = { tcp = function() return { settimeout = function() end } end }

local socketutil = require("socketutil")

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

test("socketutil.redact_headers is case-insensitive and covers X-API-Key/Authorization/Cookie", function()
    local redacted = socketutil.redact_headers({
        ["X-API-Key"] = "super-secret-komga-key",
        ["Authorization"] = "Basic dXNlcjpwYXNz",
        ["Authentication"] = "Bearer tok123",
        ["x-auth-key"] = "kosync-md5",
        ["Cookie"] = "SESSION=abc",
        ["Set-Cookie"] = "SESSION=xyz",
        ["Accept"] = "application/json",
    })
    assert(redacted["X-API-Key"] == "REDACTED", "X-API-Key not redacted")
    assert(redacted["Authorization"] == "REDACTED", "Authorization not redacted")
    assert(redacted["Authentication"] == "REDACTED", "Authentication not redacted")
    assert(redacted["x-auth-key"] == "REDACTED", "x-auth-key not redacted")
    assert(redacted["Cookie"] == "REDACTED", "Cookie not redacted")
    assert(redacted["Set-Cookie"] == "REDACTED", "Set-Cookie not redacted")
    assert(redacted["Accept"] == "application/json", "Accept should stay intact")
end)

test("socketutil.redact_url strips userinfo and sensitive query params", function()
    local u = socketutil.redact_url("https://alice:hunter2@komga.home:25600/opds?api_key=SECRET123&page=1&token=XYZ")
    assert(not u:find("hunter2", 1, true), "password leaked in URL: " .. u)
    assert(not u:find("SECRET123", 1, true), "api_key leaked in URL: " .. u)
    assert(not u:find("XYZ", 1, true), "token leaked in URL: " .. u)
    assert(u:find("page=1", 1, true), "non-sensitive query param should stay intact: " .. u)
end)

print(string.format("\nCore Security Tests: %d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
