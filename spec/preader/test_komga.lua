#!/usr/bin/env luajit
-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Comprehensive Unit & Live End-to-End Test Suite
-- Runs under plain `luajit` against the live local `mock_komga_server.py`!

local ffi = require("ffi")

-- Locate repo root relative to this script
local script_path = arg[0] or "spec/preader/test_komga.lua"
local script_dir = script_path:match("^(.*)/[^/]+$") or "."
local preader_root = script_dir:gsub("/spec/preader$", "")
if preader_root == script_dir then
    preader_root = "."
end
local plugin_root = preader_root .. "/plugins/komga.koplugin"
package.path = plugin_root .. "/?.lua;" .. package.path

--------------------------------------------------------------------------------
-- Minimal POSIX FFI `lfs` shim + pure-Lua JSON + curl-backed HTTP test shim
-- (Lets KomgaClient execute REAL live HTTP requests against mock_komga_server.py
-- under standalone LuaJIT without needing external C LuaRocks installed!)
--------------------------------------------------------------------------------
ffi.cdef[[
    typedef unsigned long mode_t;
    int mkdir(const char *pathname, mode_t mode);
    typedef struct DIR DIR;
    struct dirent {
        unsigned long d_ino;
        long d_off;
        unsigned short d_reclen;
        unsigned char d_type;
        char d_name[256];
    };
    DIR *opendir(const char *name);
    struct dirent *readdir(DIR *dirp);
    int closedir(DIR *dirp);
    char *realpath(const char *path, char *resolved_path);
    int access(const char *pathname, int mode);
]]

local C = ffi.C

local function makeLfsShim()
    local lfs = {}
    function lfs.mkdir(path)
        return C.mkdir(path, 493) == 0 -- 0755
    end
    function lfs.realpath(path)
        local buf = ffi.new("char[4096]")
        local res = C.realpath(path, buf)
        if res == nil then return nil end
        return ffi.string(res)
    end
    function lfs.attributes(path, field)
        if type(path) ~= "string" then return nil end
        -- Check directory first via opendir
        local d = C.opendir(path)
        if d ~= nil then
            C.closedir(d)
            local a = { mode = "directory", size = 0 }
            return field and a[field] or a
        end
        local fh = io.open(path, "rb")
        if not fh then return nil end
        local sz = fh:seek("end") or 0
        fh:close()
        local a = { mode = "file", size = sz }
        return field and a[field] or a
    end
    function lfs.dir(path)
        local d = C.opendir(path)
        if d == nil then error("cannot open dir: " .. tostring(path)) end
        local closed = false
        return function()
            if closed then return nil end
            local ent = C.readdir(d)
            if ent == nil then
                C.closedir(d)
                closed = true
                return nil
            end
            return ffi.string(ent.d_name)
        end
    end
    return lfs
end

package.preload["libs/libkoreader-lfs"] = makeLfsShim
package.preload["lfs"] = makeLfsShim

-- Minimal pure-Lua RFC 8259 JSON encoder/decoder with rapidjson-style null sentinel
local function makeJsonShim()
    local JSON = {}
    local NULL_SENTINEL = function() end -- non-table sentinel (simulates rapidjson/dkjson null!)
    JSON.null = NULL_SENTINEL

    local function escapeStr(s)
        return '"' .. s:gsub('[\\"\b\f\n\r\t%c]', function(c)
            local map = { ['\\'] = '\\\\', ['"'] = '\\"', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
            return map[c] or string.format("\\u%04x", c:byte())
        end) .. '"'
    end

    function JSON.encode(v)
        local t = type(v)
        if v == nil or v == NULL_SENTINEL then return "null"
        elseif t == "boolean" then return v and "true" or "false"
        elseif t == "number" then return tostring(v)
        elseif t == "string" then return escapeStr(v)
        elseif t == "table" then
            local is_arr, max_i = true, 0
            for k in pairs(v) do
                if type(k) ~= "number" or k <= 0 or math.floor(k) ~= k then
                    is_arr = false
                    break
                end
                if k > max_i then max_i = k end
            end
            local parts = {}
            if is_arr and max_i > 0 then
                for i = 1, max_i do parts[i] = JSON.encode(v[i]) end
                return "[" .. table.concat(parts, ",") .. "]"
            else
                for k, val in pairs(v) do
                    parts[#parts + 1] = escapeStr(tostring(k)) .. ":" .. JSON.encode(val)
                end
                return "{" .. table.concat(parts, ",") .. "}"
            end
        end
        return "null"
    end

    function JSON.decode(str)
        local pos = 1
        local len = #str
        local function skipWS()
            while pos <= len do
                local b = str:byte(pos)
                if b == 32 or b == 9 or b == 10 or b == 13 then pos = pos + 1 else break end
            end
        end
        local parseVal
        local function parseStr()
            pos = pos + 1 -- skip "
            local out = {}
            while pos <= len do
                local c = str:sub(pos, pos)
                if c == '"' then pos = pos + 1; return table.concat(out) end
                if c == "\\" then
                    pos = pos + 1
                    local e = str:sub(pos, pos)
                    if e == "u" then
                        local hex = tonumber(str:sub(pos + 1, pos + 4), 16) or 0
                        pos = pos + 4
                        if hex < 128 then out[#out + 1] = string.char(hex)
                        elseif hex < 2048 then
                            out[#out + 1] = string.char(0xC0 + math.floor(hex / 64), 0x80 + (hex % 64))
                        else
                            out[#out + 1] = string.char(0xE0 + math.floor(hex / 4096), 0x80 + (math.floor(hex / 64) % 64), 0x80 + (hex % 64))
                        end
                    else
                        local map = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
                        out[#out + 1] = map[e] or e
                    end
                    pos = pos + 1
                else
                    out[#out + 1] = c
                    pos = pos + 1
                end
            end
            error("unterminated string")
        end
        local function parseNum()
            local s = str:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
            pos = pos + #s
            return tonumber(s)
        end
        local function parseArr()
            pos = pos + 1
            local arr = {}
            skipWS()
            if str:sub(pos, pos) == "]" then pos = pos + 1; return arr end
            while true do
                skipWS()
                arr[#arr + 1] = parseVal()
                skipWS()
                local c = str:sub(pos, pos)
                if c == "]" then pos = pos + 1; return arr end
                assert(c == ",", "expected , or ]")
                pos = pos + 1
            end
        end
        local function parseObj()
            pos = pos + 1
            local obj = {}
            skipWS()
            if str:sub(pos, pos) == "}" then pos = pos + 1; return obj end
            while true do
                skipWS()
                local k = parseStr()
                skipWS()
                assert(str:sub(pos, pos) == ":", "expected :")
                pos = pos + 1
                skipWS()
                obj[k] = parseVal()
                skipWS()
                local c = str:sub(pos, pos)
                if c == "}" then pos = pos + 1; return obj end
                assert(c == ",", "expected , or }")
                pos = pos + 1
            end
        end
        parseVal = function()
            skipWS()
            local c = str:sub(pos, pos)
            if c == '"' then return parseStr()
            elseif c == "{" then return parseObj()
            elseif c == "[" then return parseArr()
            elseif str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
            elseif str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
            elseif str:sub(pos, pos + 3) == "null" then pos = pos + 4; return NULL_SENTINEL
            else return parseNum()
            end
        end
        return parseVal()
    end
    return JSON
end

package.preload["rapidjson"] = makeJsonShim

-- Minimal `ltn12` + `socket.http` + `ssl.https` shim backed by real `curl` calls to localhost!
local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

package.preload["ltn12"] = function()
    return {
        sink = {
            table = function(t)
                return function(chunk)
                    if chunk ~= nil then t[#t + 1] = chunk end
                    return 1
                end
            end,
        },
        source = {
            string = function(s)
                local sent = false
                return function()
                    if sent then return nil end
                    sent = true
                    return s
                end
            end,
        },
    }
end

local function makeHttpShim()
    local function request(params)
        local tmp_hdr = os.tmpname()
        local tmp_body = os.tmpname()
        local tmp_req = nil

        local cmd = { "curl", "-sS", "-D", shellQuote(tmp_hdr), "-o", shellQuote(tmp_body), "-X", shellQuote(params.method or "GET") }
        if type(params.headers) == "table" then
            for k, v in pairs(params.headers) do
                cmd[#cmd + 1] = "-H"
                cmd[#cmd + 1] = shellQuote(k .. ": " .. tostring(v))
            end
        end
        if params.source then
            local chunks = {}
            while true do
                local c = params.source()
                if not c then break end
                chunks[#chunks + 1] = c
            end
            local body_data = table.concat(chunks)
            tmp_req = os.tmpname()
            local rf = assert(io.open(tmp_req, "wb"))
            rf:write(body_data)
            rf:close()
            cmd[#cmd + 1] = "--data-binary"
            cmd[#cmd + 1] = "@" .. shellQuote(tmp_req)
        end
        cmd[#cmd + 1] = shellQuote(params.url)

        local exit_ok = os.execute(table.concat(cmd, " "))
        if tmp_req then os.remove(tmp_req) end

        local hf = io.open(tmp_hdr, "rb")
        local hdr_raw = hf and hf:read("*a") or ""
        if hf then hf:close() end
        os.remove(tmp_hdr)

        local bf = io.open(tmp_body, "rb")
        local body_raw = bf and bf:read("*a") or ""
        if bf then bf:close() end
        os.remove(tmp_body)

        if exit_ok ~= 0 and exit_ok ~= true then
            return nil, "connection failed"
        end

        local code = tonumber(hdr_raw:match("HTTP/%d%.%d%s+(%d+)")) or 0
        local resp_headers = {}
        for line in hdr_raw:gmatch("[^\r\n]+") do
            local k, v = line:match("^([^:]+):%s*(.+)$")
            if k and v then resp_headers[k:lower()] = v end
        end

        if params.sink then
            -- Feed in chunks (256 bytes) to exercise streaming progress & mid-file cancel!
            local step = 256
            for i = 1, #body_raw, step do
                local chunk = body_raw:sub(i, i + step - 1)
                local ok_s, s_err = params.sink(chunk)
                if not ok_s then
                    return nil, s_err or "sink error"
                end
            end
            params.sink(nil)
        end
        return 1, code, resp_headers, "HTTP/1.1 " .. tostring(code)
    end
    return { request = request }
end

package.preload["socket.http"] = makeHttpShim
package.preload["ssl.https"] = makeHttpShim

--------------------------------------------------------------------------------
-- Minimal Test Runner Helpers
--------------------------------------------------------------------------------
local passed, failed = 0, 0

local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("  [PASS] " .. name)
    else
        failed = failed + 1
        print("  [FAIL] " .. name .. "\n         " .. tostring(err))
    end
end

local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s: expected %q, got %q", msg or "assertEq", tostring(expected), tostring(actual)), 2)
    end
end

local function assertTrue(cond, msg)
    if not cond then
        error(msg or "expected truthy value", 2)
    end
end

local function assertFalse(cond, msg)
    if cond then
        error(msg or "expected falsy value", 2)
    end
end

local function mkTempDir(prefix)
    local p = io.popen("mktemp -d /tmp/" .. prefix .. ".XXXXXX")
    local dir = p:read("*l")
    p:close()
    assert(dir and dir ~= "", "mktemp failed")
    return dir
end

local function rmRf(dir)
    if dir and dir:sub(1, 5) == "/tmp/" then
        os.execute("rm -rf " .. shellQuote(dir))
    end
end

local function fileExists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

--------------------------------------------------------------------------------
-- Launch Live Mock Komga Server
--------------------------------------------------------------------------------
local server_script = preader_root .. "/spec/preader/mock_komga_server.py"
local port_file = os.tmpname()
local pid_file = os.tmpname()
local launch_cmd = string.format(
    "python3 %s --port 0 > %s 2>&1 & echo $! > %s",
    shellQuote(server_script), shellQuote(port_file), shellQuote(pid_file)
)
os.execute(launch_cmd)

local server_pid
local pf = io.open(pid_file, "r")
if pf then server_pid = pf:read("*l"); pf:close() end
os.remove(pid_file)

local mock_port = nil
for _ = 1, 50 do
    local f = io.open(port_file, "r")
    if f then
        local line = f:read("*l")
        f:close()
        if line then
            mock_port = tonumber(line:match("^READY%s+(%d+)"))
            if mock_port then break end
        end
    end
    os.execute("sleep 0.1")
end
os.remove(port_file)

assert(mock_port, "Mock Komga server failed to start!")
local BASE_URL = "http://127.0.0.1:" .. tostring(mock_port)
local TEST_TMP = mkTempDir("preader_komga_test")

local function cleanup()
    if server_pid and server_pid:match("^%d+$") then
        os.execute("kill " .. server_pid .. " 2>/dev/null")
    end
    rmRf(TEST_TMP)
end

-- Load modules under test
local Redact = require("common/redact")
local PathUtil = require("common/pathutil")
local Settings = require("common/settings")
local L10n = require("common/l10n")
local KomgaParse = require("api/komga_parse")
local KomgaClient = require("api/komga_client")
local CacheStore = require("storage/cache_store")
local CoverCache = require("storage/cover_cache")
local ChapterName = require("domain/chapter_name")
local NameTemplate = require("domain/name_template")
local DownloadPath = require("domain/download_path")
local DownloadPlan = require("domain/download_plan")
local Selection = require("domain/selection")
local Retry = require("domain/retry")
local DownloadQueue = require("domain/download_queue")
local PageStreamer = require("domain/page_streamer")
local SyncEngine = require("domain/sync_engine")
local Converter = require("domain/converter")
local ReaderBridge = require("domain/reader_bridge")

print("Running PReader Komga Extension Test Suite against live mock server at " .. BASE_URL)

--------------------------------------------------------------------------------
-- 1. Syntax check every single .lua file in plugins/komga.koplugin/
--------------------------------------------------------------------------------
print("\n[1] LuaJIT Bytecode Syntax Verification")
test("luajit -bl passes on EVERY .lua file in komga.koplugin", function()
    local p = io.popen("find " .. shellQuote(plugin_root) .. " -name '*.lua' | sort")
    local count = 0
    for path in p:lines() do
        count = count + 1
        local rc = os.execute("luajit -bl " .. shellQuote(path) .. " > /dev/null")
        assertTrue(rc == 0 or rc == true, "Syntax error in " .. path)
    end
    p:close()
    assertTrue(count >= 25, "Expected >= 25 plugin Lua files, found " .. tostring(count))
end)

test("All internal plugin require() calls are strictly at top-level (PluginLoader package.path safety)", function()
    local internal_prefixes = {
        "api/", "common/", "domain/", "storage/",
        "ui/browser", "ui/chapter_picker", "ui/cover_menu", "ui/downloads", "ui/feedback", "ui/grid_menu",
        "ui/hub", "ui/list_menu", "ui/navigator", "ui/queue_dialog", "ui/search_dialog", "ui/settings_menu",
        "ui/stream_reader", "ui/title_bar", "ui/widgets",
    }
    local p = io.popen("find " .. shellQuote(plugin_root) .. " -name '*.lua' | sort")
    for path in p:lines() do
        local fh = assert(io.open(path, "r"))
        local line_no = 0
        for line in fh:lines() do
            line_no = line_no + 1
            -- Indented require(...) means inside a function/block rather than top-level!
            local indent, mod = line:match("^(%s+)local%s+.-=%s*require%s*%(%s*[\"']([^\"']+)[\"']%s*%)")
            if not mod then
                indent, mod = line:match("^(%s+)require%s*%(%s*[\"']([^\"']+)[\"']%s*%)")
            end
            if indent and #indent > 0 and mod then
                for _, pref in ipairs(internal_prefixes) do
                    assertFalse(mod:sub(1, #pref) == pref,
                        string.format("Lazy internal require(%q) at %s:%d", mod, path, line_no))
                end
            end
        end
        fh:close()
    end
    p:close()
end)

test("No file binding local _ = ... shadows _ with single-underscore loop/local/param variables", function()
    local p = io.popen("find " .. shellQuote(plugin_root) .. " -name '*.lua' | sort")
    for path in p:lines() do
        local fh = assert(io.open(path, "r"))
        local content = fh:read("*a")
        fh:close()
        if content:find("\nlocal _%s*=") or content:find("^local _%s*=") then
            local line_no = 0
            for line in (content .. "\n"):gmatch("([^\n]*)\n") do
                line_no = line_no + 1
                assertFalse(line:find("%f[%w_]for%s+_%s*[,=]"), "Shadowed _ in for loop at " .. path .. ":" .. line_no)
                assertFalse(line:find("%f[%w_]for%s+[%w_]+%s*,%s*_%s+in%f[%W]"), "Shadowed _ in for-in at " .. path .. ":" .. line_no)
                assertFalse(line:find("%f[%w_]local%s+_%s*,"), "Shadowed _ in local decl at " .. path .. ":" .. line_no)
                assertFalse(line:find("function%s*[^(]*%(%s*_%s*[,)]"), "Shadowed _ in function param at " .. path .. ":" .. line_no)
                assertFalse(line:find("function%s*[^(]*%([^)]*,%s*_%s*[,)]"), "Shadowed _ in function param at " .. path .. ":" .. line_no)
            end
        end
    end
    p:close()
end)

test("Zero unexpected/undefined globals (GGET/GSET) across EVERY .lua file in komga.koplugin", function()
    local allowed = {
        require = true, pcall = true, xpcall = true, type = true, tostring = true, tonumber = true,
        pairs = true, ipairs = true, next = true, setmetatable = true, getmetatable = true,
        rawget = true, rawset = true, select = true, unpack = true, error = true, assert = true,
        loadfile = true, setfenv = true, math = true, string = true, table = true, io = true, os = true,
        G_reader_settings = true,
    }
    local p = io.popen("find " .. shellQuote(plugin_root) .. " -name '*.lua' | sort")
    for path in p:lines() do
        local bc = io.popen("luajit -bl " .. shellQuote(path))
        for line in bc:lines() do
            local g = line:match("%sGGET%s+%d+%s+%d+%s+;%s+\"([^\"]+)\"")
            if g then
                assertTrue(allowed[g], "Unexpected global read '" .. g .. "' in " .. path)
            end
            local gs = line:match("%sGSET%s+%d+%s+%d+%s+;%s+\"([^\"]+)\"")
            if gs then
                error("Unexpected global write '" .. gs .. "' in " .. path)
            end
        end
        bc:close()
    end
    p:close()
end)

--------------------------------------------------------------------------------
-- 2. Security Tests: PathUtil, Redact, URL Encoding, TLS Defaults, Sandboxed Store
--------------------------------------------------------------------------------
print("\n[2] Security & Hardening Tests")

test("PathUtil sanitizes traversal, FAT32 reserved names, NUL bytes, and clamps UTF-8 cleanly", function()
    assertEq(PathUtil.sanitizeComponent("../../etc/passwd"), "etc passwd")
    assertEq(PathUtil.sanitizeComponent(".."), "_")
    assertEq(PathUtil.sanitizeComponent("."), "_")
    assertEq(PathUtil.sanitizeComponent("CON"), "_CON")
    assertEq(PathUtil.sanitizeComponent("con.txt"), "_con.txt")
    assertEq(PathUtil.sanitizeComponent("PRN"), "_PRN")
    assertEq(PathUtil.sanitizeComponent("AUX"), "_AUX")
    assertEq(PathUtil.sanitizeComponent("NUL"), "_NUL")
    assertEq(PathUtil.sanitizeComponent("COM9"), "_COM9")
    assertEq(PathUtil.sanitizeComponent("LPT1.cbz"), "_LPT1.cbz")
    assertFalse(PathUtil.sanitizeComponent("abc\0def"):find("%z"), "NUL byte must be stripped")

    -- UTF-8 multi-byte clamping: 100 Japanese 3-byte chars (300 bytes) clamped <= 180 bytes with valid boundary!
    local jp = string.rep("進", 100)
    local clamped = PathUtil.sanitizeComponent(jp, 180)
    assertTrue(#clamped <= 180, "Clamped length must be <= 180 bytes, got " .. #clamped)
    assertEq(#clamped % 3, 0, "UTF-8 3-byte character must never be split mid-sequence")
end)

test("PathUtil containment blocks traversal, leading slashes, NUL, and sibling prefix tricks", function()
    local ok1 = PathUtil.isWithinBaseDir("/mnt/books", "/mnt/books/Manga/0001.cbz")
    assertTrue(ok1)
    assertFalse(PathUtil.isWithinBaseDir("/mnt/books", "/mnt/books/../../etc/passwd"))
    assertFalse(PathUtil.isWithinBaseDir("/mnt/books", "/mnt/books_evil/0001.cbz"))
    assertFalse(PathUtil.isWithinBaseDir("/mnt/books", "/mnt/books/a\0b"))
    local joined, err = PathUtil.safeJoin("/mnt/books", "../outside")
    assertEq(joined, nil, "safeJoin must reject ..")
    assertTrue(err ~= nil)
    local abs_j = PathUtil.safeJoin("/mnt/books", "/etc/passwd")
    assertEq(abs_j, nil, "safeJoin must reject leading /")
end)

test("PathUtil cover key allowlist blocks traversal & injection", function()
    assertTrue(PathUtil.isSafeCoverKey("series_0A1B2C-99"))
    assertFalse(PathUtil.isSafeCoverKey("../etc/passwd"))
    assertFalse(PathUtil.isSafeCoverKey("series_a/b"))
    assertFalse(PathUtil.isSafeCoverKey("series_a\\b"))
    assertFalse(PathUtil.isSafeCoverKey("series_a\0b"))
    local p, err = PathUtil.coverFilePath(TEST_TMP .. "/covers", "series", "../../etc/passwd")
    assertEq(p, nil, "coverFilePath must reject traversal id")
    assertTrue(err ~= nil)
end)

test("KomgaParse percent-encodes ALL path segments & query params", function()
    local tricky_id = "series/with spaces&special#1?x=1"
    local u1 = KomgaParse.buildSeriesBooksUrl("https://komga.example", tricky_id)
    assertTrue(u1:find("series%%2Fwith%%20spaces%%26special%%231%%3Fx%%3D1", 1) ~= nil, "seriesId must be encoded: " .. u1)
    local u2 = KomgaParse.buildBookFileUrl("https://komga.example", tricky_id)
    assertTrue(u2:find("series%%2Fwith%%20spaces%%26special%%231%%3Fx%%3D1/file", 1) ~= nil, "bookId must be encoded: " .. u2)
    local u3 = KomgaParse.buildCollectionSeriesUrl("https://komga.example", tricky_id)
    assertTrue(u3:find("series%%2Fwith%%20spaces%%26special%%231%%3Fx%%3D1/series", 1) ~= nil, "collectionId must be encoded: " .. u3)
end)

test("Redact scrubs X-API-Key, Authorization, Cookie, Set-Cookie, user:pass@ URLs, and truncates safely", function()
    local h = Redact.redactHeaders({
        ["X-API-Key"] = "secret-api-key",
        ["x-api-key"] = "secret-lower",
        ["Authorization"] = "Basic dXNlcjpwYXNz",
        ["Cookie"] = "SESSION=abc",
        ["Set-Cookie"] = "SESSION=xyz",
        ["Accept"] = "application/json",
    })
    assertEq(h["X-API-Key"], "[REDACTED]")
    assertEq(h["x-api-key"], "[REDACTED]")
    assertEq(h["Authorization"], "[REDACTED]")
    assertEq(h["Cookie"], "[REDACTED]")
    assertEq(h["Set-Cookie"], "[REDACTED]")
    assertEq(h["Accept"], "application/json")

    local u = Redact.redactUrl("https://alice:topsecret@komga.local:8080/api?api_key=mykey123")
    assertFalse(u:find("topsecret"), "password leaked in URL: " .. u)
    assertFalse(u:find("mykey123"), "api_key leaked in URL: " .. u)
    assertTrue(u:find("%[REDACTED%]@komga.local"), "redacted marker missing: " .. u)

    local err = Redact.truncateError("Failed with X-API-Key: supersecret999\n" .. string.rep("x", 300), 80, { "supersecret999" })
    assertFalse(err:find("supersecret999"), "secret leaked in truncated error")
    assertTrue(#err <= 80, "error not truncated")
end)

test("KomgaClient enforces strict TLS verify='peer' + CA bundle by default, opt-in insecure TLS", function()
    local strict = KomgaClient.new{ base_url = "https://komga.example", api_key = "k" }
    local tls_strict = strict:buildTlsParams()
    assertEq(tls_strict.verify, "peer")
    assertTrue(type(tls_strict.cafile) == "string" and #tls_strict.cafile > 0, "cafile must be set in strict TLS")

    local insecure = KomgaClient.new{ base_url = "https://192.168.1.5", api_key = "k", allow_insecure_tls = true }
    local tls_ins = insecure:buildTlsParams()
    assertEq(tls_ins.verify, "none")
    assertEq(tls_ins.cafile, nil)
end)

test("CacheStore uses sandboxed loadfile('t', {}) blocking arbitrary code execution", function()
    local evil_path = TEST_TMP .. "/evil_cache.lua"
    local pwned_flag = TEST_TMP .. "/pwned.txt"
    local fh = assert(io.open(evil_path, "wb"))
    fh:write('os.execute("touch ' .. pwned_flag .. '"); return { libraries = {} }\n')
    fh:close()
    local store = CacheStore.open{ path = evil_path }
    assertFalse(fileExists(pwned_flag), "Sandboxed loadfile MUST NOT have access to os.execute!")
    assertEq(#store:getLibraries(), 0)
end)

test("Settings isolates clean config and rejects cache keys", function()
    local s = Settings.open{}
    assertEq(s:get("server_url"), "https://")
    assertEq(s:get("allow_insecure_tls"), false)
    assertFalse(s:set("library_metadata_cache", { huge = true }), "Settings must reject cache pollution")
end)

--------------------------------------------------------------------------------
-- 3. Domain Pure Unit Tests (ChapterName, NameTemplate, DownloadPlan, Selection)
--------------------------------------------------------------------------------
print("\n[3] Domain Unit Tests (Naming, Templates, Collision Plan, Selection)")

test("ChapterName supports multi-format extensions and zero-padded numbers", function()
    assertEq(ChapterName.forBook(1, ".cbz"), "0001.cbz")
    assertEq(ChapterName.forBook(16.5, ".cbz"), "0016.5.cbz")
    assertEq(ChapterName.forBook(3, ".cbr"), "0003.cbr")
    assertEq(ChapterName.forBook(17, ".pdf"), "0017.pdf")
    assertEq(ChapterName.forBook(2, ".epub"), "0002.epub")
    assertEq(ChapterName.forBook(-2, ".cbz"), "-0002.cbz")
end)

test("NameTemplate validates placeholders and renders cleanly", function()
    assertTrue(NameTemplate.validate("{number}"))
    assertTrue(NameTemplate.validate("{series} - {number} - {title}"))
    local ok_u, k_u = NameTemplate.validate("{number}-{bogus}")
    assertFalse(ok_u); assertEq(k_u, "unknown")
    local ok_n, k_n = NameTemplate.validate("{series}-{title}")
    assertFalse(ok_n); assertEq(k_n, "missing_number")
    local ok_f, k_f = NameTemplate.validate("{number}", { flat = true })
    assertFalse(ok_f); assertEq(k_f, "missing_series")

    assertEq(NameTemplate.render("{series} - {number} - {title}", { series = "Berserk", number = "0001", title = "" }), "Berserk - 0001")
    assertEq(NameTemplate.render("{series} - {number}", { series = "", number = "0005" }), "0005")
    assertEq(NameTemplate.render("{series} - {number} - {title}", { series = "Akira", number = "0002", title = "Neo-Tokyo" }), "Akira - 0002 - Neo-Tokyo")
end)

test("Converter detects AVIF/HEIF/JXL pages and packs atomic STORE CBZ", function()
    assertTrue(Converter.isUnsupportedPageType("image/avif"))
    assertTrue(Converter.isUnsupportedPageType("image/heic"))
    assertTrue(Converter.isUnsupportedPageType("image/jxl"))
    assertFalse(Converter.isUnsupportedPageType("image/jpeg"))
    assertFalse(Converter.isConvertibleBook({ id = "b1", mediaProfile = "PDF", mediaType = "application/pdf", extension = ".pdf" }))
    assertTrue(Converter.isConvertibleBook({ id = "b2", mediaProfile = "DIVINA", mediaType = "application/zip", extension = ".cbz" }))

    -- Mock Archiver.Writer that emits valid ZIP magic bytes to verify atomic .part -> rename
    local added_entries = {}
    local mock_archiver = {
        Writer = {
            new = function()
                local fh = nil
                return {
                    open = function(_, path)
                        fh = io.open(path, "wb")
                        return fh ~= nil
                    end,
                    setZipCompression = function(_, mode) assertEq(mode, "store") end,
                    addFileFromMemory = function(_, name, bytes)
                        added_entries[#added_entries + 1] = name
                        fh:write("PK\003\004" .. name .. bytes)
                        return true
                    end,
                    close = function() if fh then fh:close() end end,
                }
            end,
        },
    }
    local convert_args = {}
    local fake_client = {
        downloadBookPage = function(_, _bid, pnum, convert)
            convert_args[pnum] = convert
            return "\255\216\255\217", nil, "image/jpeg"
        end,
    }
    local out_cbz = TEST_TMP .. "/converted.cbr"
    local final_path, err = Converter.downloadAsStoreCbz(fake_client, "b-avif", {
        { number = 1, fileName = "01.avif", mediaType = "image/avif" },
        { number = 2, fileName = "02.jpg", mediaType = "image/jpeg" },
    }, "jpeg", out_cbz, { archiver = mock_archiver })
    assertTrue(final_path ~= nil, "Converter failed: " .. tostring(err))
    assertEq(convert_args[1], "jpeg", "AVIF page must request ?convert=jpeg")
    assertEq(convert_args[2], nil, "Native JPEG page must NOT request conversion")
    assertEq(final_path, TEST_TMP .. "/converted.cbz", "Converted archive must use .cbz extension")
    assertTrue(fileExists(final_path))
    assertFalse(fileExists(final_path .. ".part"))
    assertEq(#added_entries, 2)
    assertEq(added_entries[1], "0001.jpg")
    assertEq(added_entries[2], "0002.jpg")
end)

test("DownloadPlan resolves deterministic collision suffixes independent of order", function()
    local books_a = {
        { id = "idA", seriesTitle = "Test", sort = 1, title = "Ch 1", extension = ".cbz" },
        { id = "idB", seriesTitle = "Test", sort = 1, title = "Ch 1 alt", extension = ".cbz" },
        { id = "idC", seriesTitle = "Test", sort = 2, title = "Ch 2", extension = ".pdf" },
    }
    local plan_a = DownloadPlan.resolve(books_a, TEST_TMP .. "/plan", nil, { check_existing = false })
    assertEq(plan_a[1].filename, "0001-idA.cbz")
    assertEq(plan_a[2].filename, "0001-idB.cbz")
    assertEq(plan_a[3].filename, "0002.pdf")

    -- Reversed order produces identical per-book filenames!
    local plan_b = DownloadPlan.resolve({ books_a[2], books_a[1], books_a[3] }, TEST_TMP .. "/plan", nil, { check_existing = false })
    assertEq(plan_b[1].filename, "0001-idB.cbz")
    assertEq(plan_b[2].filename, "0001-idA.cbz")
end)

test("Selection helpers: allIds, unreadIds, nextNUnread (after furthest completed), rangeIds, parseRange, filterByStatus", function()
    local books = {
        { id = "c1", sort = 1, completed = false },
        { id = "c2", sort = 2, completed = true },
        { id = "c3", sort = 3, completed = false, inProgress = true },
        { id = "c4", sort = 4, completed = false },
        { id = "c5", sort = 5, completed = false },
    }
    assertEq(#Selection.allIds(books), 5)
    assertEq(#Selection.unreadIds(books), 4)
    local next2 = Selection.nextNUnread(books, 2)
    assertEq(#next2, 2)
    assertEq(next2[1], "c3", "nextNUnread must start AFTER furthest completed (c2), skipping c1")
    assertEq(next2[2], "c4")

    local f, t = Selection.parseRange("2-4")
    assertEq(f, 2); assertEq(t, 4)
    local r = Selection.rangeIds(books, f, t)
    assertEq(#r, 3); assertEq(r[1], "c2"); assertEq(r[3], "c4")

    local f2, t2 = Selection.parseRange("4-")
    assertEq(#Selection.rangeIds(books, f2, t2), 2)

    local dl_only = Selection.filterByStatus(books, "downloaded", { c3 = true })
    assertEq(#dl_only, 1); assertEq(dl_only[1].id, "c3")
end)

--------------------------------------------------------------------------------
-- 4. Live End-to-End Integration Tests against mock_komga_server.py
--------------------------------------------------------------------------------
print("\n[4] Live End-to-End Integration Tests (Mock Komga Server)")

local API_KEY = nil

test("Basic Auth auto-generates API key via POST /api/v2/users/me/api-keys and ping succeeds", function()
    local tmp_client = KomgaClient.new{ base_url = BASE_URL, sleep_fn = function() end }
    local key, err = tmp_client:generateApiKey("admin", "demo-local-only", "PReader E2E")
    assertTrue(key ~= nil, "generateApiKey failed: " .. tostring(err))
    API_KEY = key

    -- Wrong API key must fail with 401
    local bad_client = KomgaClient.new{ base_url = BASE_URL, api_key = "wrong-key", sleep_fn = function() end }
    local ok_bad = bad_client:ping()
    assertFalse(ok_bad, "Wrong API key must fail ping")

    local good_client = KomgaClient.new{ base_url = BASE_URL, api_key = API_KEY, sleep_fn = function() end }
    local ok_good, user = good_client:ping()
    assertTrue(ok_good, "Valid API key ping failed")
    assertEq(user.email, "reader@komga.local")
end)

-- Shared live stack for E2E flows
local dl_root = TEST_TMP .. "/downloads"
local covers_dir = TEST_TMP .. "/covers"
local cache_path = TEST_TMP .. "/komga_cache.lua"
os.execute("mkdir -p " .. shellQuote(dl_root))

local settings = Settings.open{}
settings:set("server_url", BASE_URL)
settings:set("api_key", API_KEY)
settings:set("download_dir", dl_root)
settings:set("convert_unsupported_images", "off")
settings:set("auto_disable_wifi_after_batch", true)

local client = KomgaClient.new{
    base_url = BASE_URL,
    api_key = API_KEY,
    retry_attempts = 4,
    retry_base_delay = 0,
    sleep_fn = function() end,
}
local cache = CacheStore.open{ path = cache_path }
local cover_cache = CoverCache.new{ covers_dir = covers_dir, max_files = 3, max_bytes = 50 * 1024 }
local online_flag = true
local sync_engine = SyncEngine.new{
    client = client,
    cache = cache,
    settings = settings,
    is_online_fn = function() return online_flag end,
}

-- Drop an orphan `.part` file BEFORE constructing DownloadQueue to test crash cleanup!
local orphan_part = dl_root .. "/orphaned_crash.cbz.part"
do
    local f = assert(io.open(orphan_part, "wb"))
    f:write("partial crash bytes")
    f:close()
end

local wifi_turned_off_count = 0
local queue = DownloadQueue.new{
    client = client,
    cache = cache,
    cover_cache = cover_cache,
    sync_engine = sync_engine,
    settings = settings,
    download_dir = dl_root,
    on_wifi_disable = function() wifi_turned_off_count = wifi_turned_off_count + 1 end,
}

test("DownloadQueue cleans up orphan .part files on init", function()
    assertEq(queue.orphans_cleaned, 1, "Expected 1 orphan .part file cleaned")
    assertFalse(fileExists(orphan_part), "Orphan .part file should be deleted")
end)

local all_series_map = {}

test("Fetch libraries, all series, collections, and verify null-safe DTO parsing", function()
    local libs, err = client:getLibraries()
    assertTrue(libs ~= nil and #libs == 2, "Expected 2 libraries: " .. tostring(err))
    cache:recordLibraries(libs)

    local s_page, serr = client:getAllSeries()
    assertTrue(s_page ~= nil and #s_page.items == 4, "Expected 4 series: " .. tostring(serr))
    cache:recordSeriesList(s_page.items)
    cache:flush()
    for _, s in ipairs(s_page.items) do
        all_series_map[s.id] = s
    end
    assertEq(all_series_map["ser-berserk"].readingDirection, "RIGHT_TO_LEFT")

    local cols = client:getCollections()
    assertEq(#cols.items, 1)
    local col_series = client:getSeriesForCollection("col-favorites")
    assertEq(#col_series.items, 2)
end)

test("KILLER UX: Full-series download (enqueueSeries 'all') + retry on transient 503 + .cover.jpg + auto-Wi-Fi-off", function()
    local berserk = all_series_map["ser-berserk"]
    local res, err = queue:enqueueSeries(berserk, "all")
    assertTrue(res ~= nil, "enqueueSeries failed: " .. tostring(err))
    assertEq(res.added, 5, "All 5 Berserk chapters should be queued")

    -- Verify series `.cover.jpg` was saved for CoverBrowser!
    assertTrue(fileExists(dl_root .. "/Berserk/.cover.jpg"), "Series .cover.jpg must exist")

    local progress_events = 0
    local stats = queue:runAll({
        on_progress = function() progress_events = progress_events + 1 end,
    })

    assertEq(stats.done, 5, "All 5 chapters (incl. transient-503 ch3, ch16.5, and ch17.pdf) must succeed")
    assertEq(stats.failed, 0)
    assertTrue(progress_events > 0, "Expected streaming byte progress callbacks")
    assertEq(wifi_turned_off_count, 1, "Auto-disable Wi-Fi callback must fire after batch completes")

    -- Verify filenames & multi-format extensions on disk!
    assertTrue(fileExists(dl_root .. "/Berserk/0001.cbz"))
    assertTrue(fileExists(dl_root .. "/Berserk/0002.cbz"))
    assertTrue(fileExists(dl_root .. "/Berserk/0003.cbz"), "b-ber-3 must succeed after retrying HTTP 503")
    assertTrue(fileExists(dl_root .. "/Berserk/0016.5.cbz"), "Fractional chapter 16.5 naming")
    assertTrue(fileExists(dl_root .. "/Berserk/0017.pdf"), "PDF extension preserved")

    -- Verify mock server saw 2 attempts for b-ber-3 (first 503, second 200)!
    local mock_stats = client:requestJson(BASE_URL .. "/__mock/stats", { no_retry = true })
    assertEq(mock_stats.file_request_counts["b-ber-3"], 2, "Expected 2 requests (1st 503 + 1 retry) for b-ber-3")

    -- Re-enqueuing same series skips all 5 existing valid files!
    local res2 = queue:enqueueSeries(berserk, "all")
    assertEq(res2.added, 0, "Existing chapters must be skipped")
    assertEq(res2.skipped, 5)
end)

test("KILLER UX: enqueueSeries modes ('unread', 'next_n', 'range') + Multi-Series Batch (enqueueMultipleSeries)", function()
    -- Test Akria + Berserk multi-series batch! Berserk is already downloaded (5 skipped), Akira adds 3 (.cbz/.cbr/.epub)!
    local agg = queue:enqueueMultipleSeries({ all_series_map["ser-berserk"], all_series_map["ser-akira"] }, "all")
    assertEq(agg.series_count, 2)
    assertEq(agg.added, 3, "Only Akira's 3 new chapters should be queued")
    assertEq(agg.skipped, 5, "Berserk's 5 already-downloaded chapters should be skipped")

    -- Test Pause / Resume!
    queue:pause()
    local _, p_reason = queue:runNext()
    assertEq(p_reason, "paused", "Queue must not run while paused")
    queue:resume()

    local stats = queue:runAll()
    assertEq(stats.failed, 0)
    assertTrue(fileExists(dl_root .. "/Akira/0001.cbz"))
    assertTrue(fileExists(dl_root .. "/Akira/0002.cbr"), "CBR extension preserved")
    assertTrue(fileExists(dl_root .. "/Akira/0003.epub"), "EPUB extension preserved")

    -- Verify Offline Library discovery works with Wi-Fi OFF!
    local offline_series = cache:getDownloadedSeries()
    assertEq(#offline_series, 2, "Offline library should list Berserk and Akira")

    -- Test enqueueSeries 'next_n' & 'range' selection counts (using fresh temp dir so nothing skipped)
    local tmp_dl2 = TEST_TMP .. "/dl_modes"
    os.execute("mkdir -p " .. shellQuote(tmp_dl2))
    local q2 = DownloadQueue.new{ client = client, cache = cache, settings = settings, download_dir = tmp_dl2 }
    local r_unread = q2:enqueueSeries(all_series_map["ser-berserk"], "unread", { save_cover = false })
    assertEq(r_unread.selected_chapters, 4, "4 unread chapters in Berserk (ch2,3,4,5)")

    local q3 = DownloadQueue.new{ client = client, cache = cache, settings = settings, download_dir = tmp_dl2 }
    local r_next2 = q3:enqueueSeries(all_series_map["ser-berserk"], "next_n", { n = 2, save_cover = false })
    assertEq(r_next2.selected_chapters, 2, "next_n=2 should select 2 chapters after ch1")

    local q4 = DownloadQueue.new{ client = client, cache = cache, settings = settings, download_dir = tmp_dl2 }
    local r_range = q4:enqueueSeries(all_series_map["ser-berserk"], "range", { from = 2, to = 16.5, save_cover = false })
    assertEq(r_range.selected_chapters, 3, "range 2-16.5 selects ch2, ch3, ch16.5")
end)

test("SECURITY E2E: Malicious path-traversal series downloads safely inside download_dir + collision disambiguated", function()
    local mal = all_series_map["ser-malicious"]
    local res, err = queue:enqueueSeries(mal, "all")
    assertTrue(res ~= nil, "enqueueSeries malicious failed: " .. tostring(err))
    assertEq(res.added, 2)
    queue:runAll()

    local lp1 = cache:getLocalPath("b-mal-1")
    local lp2 = cache:getLocalPath("b-mal-2")
    assertTrue(lp1 ~= nil and lp2 ~= nil, "Both malicious books must have sanitized local paths")
    assertTrue(lp1 ~= lp2, "Colliding chapters must be disambiguated")
    assertTrue(PathUtil.isWithinBaseDir(dl_root, lp1), "lp1 must remain strictly inside dl_root: " .. lp1)
    assertTrue(PathUtil.isWithinBaseDir(dl_root, lp2), "lp2 must remain strictly inside dl_root: " .. lp2)
end)

test("Integrity E2E: Corrupted CBZ fails ZIP magic check & never lands at final path; cancelItem & retryFailed work", function()
    local cor = all_series_map["ser-corrupt"]
    local res = queue:enqueueSeries(cor, "all")
    assertEq(res.added, 1)
    queue:runAll()

    local item = queue:getItem("b-cor-1")
    assertEq(item.status, "failed", "Corrupt CBZ must fail validation")
    assertTrue(item.error:find("magic"), "Expected ZIP magic error, got: " .. tostring(item.error))
    assertFalse(fileExists(item.dest), "Corrupt file must NOT exist at final destination")
    assertFalse(fileExists(item.dest .. ".part"), "Corrupt .part must be removed")

    -- Test retryFailed + cancelItem + clearCompleted
    assertEq(queue:retryFailed(), 1)
    assertEq(queue:getItem("b-cor-1").status, "pending")
    assertTrue(queue:cancelItem("b-cor-1"))
    assertEq(queue:getItem("b-cor-1").status, "cancelled")
    assertTrue(queue:clearCompleted() >= 1)
end)

test("Two-way Progress Sync: Pull, Live Push, Offline Dirty Queue -> Flush on Reconnect", function()
    -- Pull progress for b-ber-2 (server is at page 12)
    local pull_res = sync_engine:pullProgress("b-ber-2", 5)
    assertEq(pull_res.action, "prompt")
    assertEq(pull_res.remote_page, 12)
    assertTrue(pull_res.remote_ahead)

    -- Push progress while ONLINE (updates mock server to page 25)
    local ok_push = sync_engine:pushProgress("b-ber-2", 25, 40)
    assertTrue(ok_push, "Online push must succeed")
    local rp_live = client:getReadProgress("b-ber-2")
    assertEq(rp_live.page, 25)
    assertEq(rp_live.completed, false)

    -- Go OFFLINE -> push progress for b-ber-3 (page 38/38 -> completed!)
    online_flag = false
    local ok_off, reason = sync_engine:pushProgress("b-ber-3", 38, 38)
    assertFalse(ok_off)
    assertEq(reason, "queued_offline")
    assertEq(cache:dirtyProgressCount(), 1)

    -- Verify dirty queue persists across CacheStore reload!
    local cache_reloaded = CacheStore.open{ path = cache_path }
    assertEq(cache_reloaded:dirtyProgressCount(), 1, "Dirty progress must persist on disk")

    -- Reconnect -> flushDirtyQueue() pushes to live server and clears dirty queue!
    online_flag = true
    local flushed = sync_engine:flushDirtyQueue()
    assertEq(flushed.flushed, 1)
    assertEq(flushed.remaining, 0)
    local rp3 = client:getReadProgress("b-ber-3")
    assertEq(rp3.page, 38)
    assertEq(rp3.completed, true)
end)

test("ReaderBridge: offline next-chapter, Auto-Manga Mode (RIGHT_TO_LEFT), and cleanup preserving .sdr", function()
    local bridge = ReaderBridge.new{
        client = client,
        cache = cache,
        queue = queue,
        settings = settings,
        sync_engine = sync_engine,
    }

    -- Offline next-chapter resolution (is_online = false!)
    local nxt = bridge:resolveNextBook("b-ber-1", false)
    assertTrue(nxt ~= nil and nxt.id == "b-ber-2", "Offline resolveNextBook failed")

    -- Auto-Manga Mode check on Berserk (RIGHT_TO_LEFT) vs Malicious (LEFT_TO_RIGHT)
    assertTrue(bridge:shouldUseMangaMode("b-ber-1"), "Berserk is RIGHT_TO_LEFT -> Manga Mode ON")
    assertFalse(bridge:shouldUseMangaMode("b-mal-1"), "Malicious is LEFT_TO_RIGHT -> Manga Mode OFF")

    -- Create a fake `.sdr` folder next to Berserk/0001.cbz to verify cleanup preserves `.sdr`!
    local sdr_dir = dl_root .. "/Berserk/0001.sdr"
    os.execute("mkdir -p " .. shellQuote(sdr_dir))
    local sdr_meta = sdr_dir .. "/metadata.cbz.lua"
    do
        local f = assert(io.open(sdr_meta, "wb"))
        f:write("return { bookmarks = {} }\n")
        f:close()
    end

    -- Cleanup keeping only 2 recent chapters: b-ber-1 (completed) should be deleted, b-ber-2 (not completed) kept, .sdr preserved!
    local clean = bridge:cleanupFinishedChapters("ser-berserk", "b-ber-3", 2)
    assertTrue(clean.deleted >= 1, "Expected older finished chapter b-ber-1 to be cleaned up")
    assertFalse(fileExists(dl_root .. "/Berserk/0001.cbz"), "Finished ch1 archive should be removed")
    assertTrue(fileExists(sdr_meta), ".sdr sidecar metadata MUST be preserved!")
    assertTrue(fileExists(dl_root .. "/Berserk/0003.cbz"), "Currently open chapter MUST never be deleted")
end)

test("CoverCache: bounded LRU eviction, lastModified hit/miss, traversal rejection, and REAL disk deletion on clear()", function()
    local cc = CoverCache.new{ covers_dir = TEST_TMP .. "/lru_covers", max_files = 2, max_bytes = 100 * 1024 }
    local p1 = cc:fetchCover(client, "series", "ser-berserk", "t1")
    local p2 = cc:fetchCover(client, "series", "ser-akira", "t1")
    assertTrue(p1 and fileExists(p1))
    assertTrue(p2 and fileExists(p2))

    -- Touch p1 so p2 becomes least-recently-used!
    assertEq(cc:getCoverPath("series", "ser-berserk"), p1)

    -- Fetching a 3rd cover with max_files=2 must evict p2 from disk!
    local p3 = cc:fetchCover(client, "book", "b-ber-1", "t1")
    assertTrue(p3 and fileExists(p3))
    assertTrue(fileExists(p1), "Recently accessed p1 must remain")
    assertFalse(fileExists(p2), "Least recently used p2 must be evicted from disk")
    assertEq(cc:getStats().count, 2)

    -- Traversal key must be rejected
    local bad_p, bad_err = cc:fetchCover(client, "series", "../escape", "t1")
    assertEq(bad_p, nil)
    assertTrue(bad_err ~= nil)

    -- clear() must ACTUALLY delete files from disk!
    local deleted = cc:clear()
    assertEq(deleted, 2, "clear() must delete all 2 cached cover files from disk")
    assertFalse(fileExists(p1), "p1 must be deleted on clear()")
    assertFalse(fileExists(p3), "p3 must be deleted on clear()")
    assertEq(cc:getStats().count, 0)
end)

--------------------------------------------------------------------------------
-- 5. v2.0 Killer Features: Subscriptions, Continue Reading, Multi-Server + CF Access, Speed/ETA & Storage Guardrail
--------------------------------------------------------------------------------
print("\n[5] v2.0 Super-Plugin E2E & Unit Tests")

test("Multi-Server Profiles: save, 1-tap switch (Home LAN <-> Remote HTTPS), persist, and delete", function()
    local mem_store_data = {}
    local mock_store = {
        readSetting = function(_, k) return mem_store_data[k] end,
        saveSetting = function(_, k, v) mem_store_data[k] = v end,
        flush = function() end,
    }
    local s = Settings.open{ store = mock_store }

    -- Configure & save Home LAN profile
    s:set("server_url", "http://192.168.1.50:25600")
    s:set("api_key", "lan-key-1111")
    s:set("allow_insecure_tls", true)
    s:set("cf_access_client_id", "")
    s:set("cf_access_client_secret", "")
    local ok1 = s:saveProfile("Home LAN")
    assertTrue(ok1)
    assertEq(s:getActiveProfileName(), "Home LAN")

    -- Configure & save Remote HTTPS profile with Cloudflare Zero Trust Access headers
    s:set("server_url", "https://komga.example.com")
    s:set("api_key", "remote-key-9999")
    s:set("allow_insecure_tls", false)
    s:set("cf_access_client_id", "cf-id-abc123.access")
    s:set("cf_access_client_secret", "cf-secret-xyz987654")
    local ok2 = s:saveProfile("Remote HTTPS")
    assertTrue(ok2)
    assertEq(s:getActiveProfileName(), "Remote HTTPS")
    s:save()

    -- Verify reload preserves profiles
    local s2 = Settings.open{ store = mock_store }
    assertEq(#s2:getProfiles(), 2)
    assertEq(s2:getActiveProfileName(), "Remote HTTPS")

    -- 1-tap switch to Home LAN
    local sw1, p1 = s2:switchProfile("Home LAN")
    assertTrue(sw1)
    assertEq(p1.name, "Home LAN")
    assertEq(s2:get("server_url"), "http://192.168.1.50:25600")
    assertEq(s2:get("api_key"), "lan-key-1111")
    assertEq(s2:get("allow_insecure_tls"), true)
    assertEq(s2:get("cf_access_client_secret"), "")

    -- 1-tap switch back to Remote HTTPS
    local sw2 = s2:switchProfile("Remote HTTPS")
    assertTrue(sw2)
    assertEq(s2:get("server_url"), "https://komga.example.com")
    assertEq(s2:get("allow_insecure_tls"), false)
    assertEq(s2:get("cf_access_client_id"), "cf-id-abc123.access")
    assertEq(s2:get("cf_access_client_secret"), "cf-secret-xyz987654")

    -- Unknown profile fails cleanly
    local sw_bad = s2:switchProfile("Nonexistent")
    assertFalse(sw_bad)

    -- Delete profiles
    assertTrue(s2:deleteProfile("Home LAN"))
    assertEq(#s2:getProfiles(), 1)
    assertTrue(s2:deleteProfile("Remote HTTPS"))
    assertEq(#s2:getProfiles(), 0)
    assertEq(s2:getActiveProfileName(), "")
end)

test("Cloudflare Zero Trust Access headers: live HTTP enforcement + 100% redaction in logs", function()
    local cf_id = "cf-client-id-001.access"
    local cf_secret = "cf-super-secret-token-998877"

    -- Unit redaction check for CF-Access headers, inline strings, request dumps, and error truncation
    local red_h = Redact.redactHeaders({
        ["CF-Access-Client-Id"] = cf_id,
        ["CF-Access-Client-Secret"] = cf_secret,
        ["cf-access-jwt-assertion"] = "eyJhbGciOiJSUzI1NiJ9.secret",
        ["Accept"] = "application/json",
    })
    assertEq(red_h["CF-Access-Client-Id"], "[REDACTED]")
    assertEq(red_h["CF-Access-Client-Secret"], "[REDACTED]")
    assertEq(red_h["cf-access-jwt-assertion"], "[REDACTED]")
    assertEq(red_h["Accept"], "application/json")

    local red_str = Redact.redactString("Failed CF-Access-Client-Secret: " .. cf_secret .. " CF-Access-Client-Id=" .. cf_id)
    assertFalse(red_str:find(cf_secret, 1, true), "CF-Access-Client-Secret leaked in redactString")
    assertFalse(red_str:find(cf_id, 1, true), "CF-Access-Client-Id leaked in redactString")

    local red_req = Redact.redactRequest({
        url = "https://komga.example/api/v1/series",
        cf_access_client_id = cf_id,
        cf_access_client_secret = cf_secret,
        headers = { ["CF-Access-Client-Secret"] = cf_secret },
    })
    assertEq(red_req.cf_access_client_id, "[REDACTED]")
    assertEq(red_req.cf_access_client_secret, "[REDACTED]")
    assertEq(red_req.headers["CF-Access-Client-Secret"], "[REDACTED]")

    -- Enable Cloudflare Access enforcement on live mock server
    local en_res, en_err = client:requestJson(BASE_URL .. "/__mock/cf_access", {
        method = "POST",
        body = { client_id = cf_id, client_secret = cf_secret },
        no_retry = true,
    })
    assertTrue(en_res and en_res.enabled == true, "Failed to enable mock CF Access: " .. tostring(en_err))

    -- Client WITHOUT CF Access headers must get 403!
    local ok_no_cf, err_no_cf = client:ping()
    assertFalse(ok_no_cf, "Client without CF Access headers must be rejected with 403")
    assertTrue(tostring(err_no_cf):find("403", 1, true) ~= nil, "Expected HTTP 403, got: " .. tostring(err_no_cf))

    -- Client WITH CF Access headers succeeds on live server!
    local cf_client = KomgaClient.new{
        base_url = BASE_URL,
        api_key = API_KEY,
        cf_access_client_id = cf_id,
        cf_access_client_secret = cf_secret,
        sleep_fn = function() end,
    }
    local ok_cf, user_cf = cf_client:ping()
    assertTrue(ok_cf, "CF Access client ping must succeed: " .. tostring(user_cf))
    assertEq(user_cf.email, "reader@komga.local")

    local mock_stats = cf_client:requestJson(BASE_URL .. "/__mock/stats", { no_retry = true })
    assertEq(mock_stats.last_headers["cf-access-client-id"], cf_id)
    assertEq(mock_stats.last_headers["cf-access-client-secret"], cf_secret)

    -- Client error truncation scrubs CF secret even if transport echoes it
    local leak_err = Redact.truncateError("CF failed with " .. cf_secret, 120, cf_client:_secrets())
    assertFalse(leak_err:find(cf_secret, 1, true), "CF secret must be scrubbed by client:_secrets()")

    -- Disable CF Access enforcement for subsequent tests
    local dis_res = cf_client:requestJson(BASE_URL .. "/__mock/cf_access", {
        method = "POST",
        body = { client_id = "", client_secret = "" },
        no_retry = true,
    })
    assertTrue(dis_res and dis_res.enabled == false)
end)

test("Download Speed (MB/s), ETA formatting & Low-Storage Guardrail", function()
    assertEq(DownloadQueue.formatSpeed(4.1 * 1024 * 1024), "4.1 MB/s")
    assertEq(DownloadQueue.formatSpeed(512 * 1024), "0.5 MB/s")
    assertEq(DownloadQueue.formatSpeed(42 * 1024), "42 KB/s")
    assertEq(DownloadQueue.formatSpeed(0), "0.0 MB/s")

    assertEq(DownloadQueue.formatEta(100), "1m 40s")
    assertEq(DownloadQueue.formatEta(45), "45s")
    assertEq(DownloadQueue.formatEta(3900), "1h 05m")
    assertEq(DownloadQueue.formatEta(nil), "--")

    local m = DownloadQueue.computeTransferMetrics(68 * 1024 * 1024, 100 * 1024 * 1024, 16.585)
    assertEq(m.pct, 68)
    assertEq(m.speed_text, "4.1 MB/s")

    local line = DownloadQueue.formatProgressLine({
        series_title = "Berserk",
        current_index = 14,
        total_items = 87,
        pct = 68,
        speed_bps = 4.1 * 1024 * 1024,
        eta_sec = 100,
    })
    assertEq(line, "[Berserk] Ch 14/87 — 68% — 4.1 MB/s — ETA 1m 40s")

    -- Real filesystem check (1 MB min should pass on /tmp)
    local ok_real, avail_real, err_real = DownloadQueue.checkAvailableSpace(dl_root, 1)
    assertTrue(ok_real, "Real disk space check failed: " .. tostring(err_real))
    assertTrue(avail_real == nil or avail_real >= 1, "Expected >= 1 MB available")

    -- Deterministic low-storage rejection (< 100 MB)
    local ok_low, avail_low, err_low = DownloadQueue.checkAvailableSpace(dl_root, 100, {
        free_bytes_fn = function() return 42 * 1024 * 1024 end,
    })
    assertFalse(ok_low, "42 MB free must be blocked when min_mb=100")
    assertEq(avail_low, 42)
    assertTrue(err_low:find("42.0 MB", 1, true) ~= nil, "Unexpected low storage error: " .. tostring(err_low))

    -- Deterministic sufficient-storage pass (>= 100 MB)
    local ok_hi, avail_hi = DownloadQueue.checkAvailableSpace(dl_root, 100, {
        free_bytes_fn = function() return 256 * 1024 * 1024 end,
    })
    assertTrue(ok_hi)
    assertEq(avail_hi, 256)
end)

test("KILLER UX v2.0: Series Subscriptions lifecycle + live syncAllSubscriptions() + auto-Wi-Fi-off + storage guardrail", function()
    -- Subscribe to Berserk & Akira, verify persistence & survival across clearMetadata()
    assertTrue(cache:subscribeSeries("ser-berserk", all_series_map["ser-berserk"]))
    assertTrue(cache:subscribeSeries("ser-akira", all_series_map["ser-akira"]))
    cache:flush()

    assertTrue(cache:isSubscribed("ser-berserk"))
    assertTrue(cache:isSubscribed("ser-akira"))
    assertFalse(cache:isSubscribed("ser-corrupt"))
    local sub_ids = cache:getSubscribedSeriesIds()
    assertEq(#sub_ids, 2)
    assertEq(sub_ids[1], "ser-akira")
    assertEq(sub_ids[2], "ser-berserk")

    -- Verify subscriptions persist across CacheStore reload
    local reloaded = CacheStore.open{ path = cache_path }
    assertTrue(reloaded:isSubscribed("ser-berserk"))
    assertTrue(reloaded:isSubscribed("ser-akira"))
    assertEq(#reloaded:getSubscribedSeriesIds(), 2)

    -- Publish 2 brand-new unread chapters on the live mock server!
    local add1, e1 = client:requestJson(BASE_URL .. "/__mock/add_chapter", {
        method = "POST",
        body = { id = "b-ber-6", seriesId = "ser-berserk", number = "18", sort = 18, title = "Eclipse Dawn" },
        no_retry = true,
    })
    assertTrue(add1 and add1.id == "b-ber-6", "Failed to publish b-ber-6: " .. tostring(e1))

    local add2, e2 = client:requestJson(BASE_URL .. "/__mock/add_chapter", {
        method = "POST",
        body = { id = "b-aki-4", seriesId = "ser-akira", number = "4", sort = 4, title = "Volume 4 Awakening" },
        no_retry = true,
    })
    assertTrue(add2 and add2.id == "b-aki-4", "Failed to publish b-aki-4: " .. tostring(e2))

    -- Low-storage guardrail MUST block syncAllSubscriptions when disk is below min_free_space_mb!
    local low_q = DownloadQueue.new{
        client = client,
        cache = cache,
        settings = settings,
        download_dir = dl_root,
        free_bytes_fn = function() return 10 * 1024 * 1024 end, -- only 10 MB free!
    }
    local blocked_res, blocked_err, blocked_meta = low_q:syncAllSubscriptions({ min_free_mb = 100 })
    assertEq(blocked_res, nil, "Low-storage guardrail must block syncAllSubscriptions")
    assertTrue(blocked_meta and blocked_meta.low_storage == true)
    assertTrue(tostring(blocked_err):find("Low storage", 1, true) ~= nil)

    -- Now run real syncAllSubscriptions() across BOTH subscribed series with live speed/ETA + auto-Wi-Fi-off!
    local sub_wifi_off = 0
    local fake_time = 1000.0
    local seen_metrics = nil
    local bridge_for_sync = ReaderBridge.new{
        client = client,
        cache = cache,
        queue = queue,
        settings = settings,
        sync_engine = sync_engine,
    }
    local sync_q = DownloadQueue.new{
        client = client,
        cache = cache,
        cover_cache = cover_cache,
        sync_engine = sync_engine,
        reader_bridge = bridge_for_sync,
        settings = settings,
        download_dir = dl_root,
        clock_fn = function()
            fake_time = fake_time + 0.25
            return fake_time
        end,
        free_bytes_fn = function() return 2048 * 1024 * 1024 end,
        on_wifi_disable = function() sub_wifi_off = sub_wifi_off + 1 end,
    }

    local sync_res, sync_err = sync_q:syncAllSubscriptions({
        callbacks = {
            on_progress = function(_item, _bytes, _total, metrics)
                seen_metrics = metrics
            end,
        },
    })
    assertTrue(sync_res ~= nil, "syncAllSubscriptions failed: " .. tostring(sync_err))
    assertEq(sync_res.subscribed, 2)
    assertEq(sync_res.synced, 2)
    assertEq(sync_res.failed, 0)
    assertEq(sync_res.added, 2, "Only the 2 brand-new unread chapters should be downloaded")
    assertTrue(sync_res.run_stats ~= nil and sync_res.run_stats.done == 2)
    assertEq(sub_wifi_off, 1, "Auto-Wi-Fi-off must fire after subscription sync batch finishes")
    assertTrue(fileExists(dl_root .. "/Berserk/0018.cbz"), "New Berserk ch18 must be downloaded")
    assertTrue(fileExists(dl_root .. "/Akira/0004.cbz"), "New Akira ch4 must be downloaded")
    assertTrue(seen_metrics ~= nil and type(seen_metrics.speed_text) == "string" and seen_metrics.line:find("Ch ", 1, true) ~= nil,
        "Live transfer metrics must be emitted during batch download")

    -- Unsubscribe Akira & verify
    assertTrue(cache:unsubscribeSeries("ser-akira"))
    assertFalse(cache:isSubscribed("ser-akira"))
    assertTrue(cache:isSubscribed("ser-berserk"))
    assertEq(#cache:getSubscribedSeriesIds(), 1)

    -- Verify subscriptions survive clearMetadata()!
    cache:clearMetadata()
    assertTrue(cache:isSubscribed("ser-berserk"), "Subscriptions must survive clearMetadata()")
end)

test("Smart Continue Reading Hero: 100% offline resume, offline next-chapter auto-advance, and online fallback", function()
    local cr_bridge = ReaderBridge.new{
        client = client,
        cache = cache,
        queue = queue,
        settings = settings,
        sync_engine = sync_engine,
    }

    -- Re-record Berserk series & books (after clearMetadata above)
    local b_page = client:getBooksForSeries("ser-berserk")
    cache:recordSeries(all_series_map["ser-berserk"])
    cache:recordBooks(KomgaParse.applySeriesContext(b_page.items, all_series_map["ser-berserk"]), true)

    -- Case 1: OFFLINE resume of most recently read in-progress downloaded chapter (b-ber-2)
    cache:updateBookProgress("b-ber-2", 25, false, 2000000000)
    cache:flush()
    local c1 = cr_bridge:resolveContinueReading(false)
    assertTrue(c1 ~= nil, "Expected offline Continue Reading candidate")
    assertEq(c1.mode, "resume")
    assertEq(c1.book.id, "b-ber-2")
    assertTrue(c1.is_downloaded and fileExists(c1.local_path))
    local h1 = ReaderBridge.formatContinueReadingHero(c1)
    assertEq(h1.title, "Continue Reading: Berserk #2")
    assertEq(h1.badge, "Page 25 of 40")
    assertEq(h1.progress, 25 / 40)

    -- Case 2: OFFLINE auto-advance to next downloaded chapter when most recent chapter is completed!
    -- Mark b-ber-2 completed (at newer timestamp) while b-ber-3 is downloaded locally
    cache:updateBookProgress("b-ber-2", 40, true, 2000000100)
    cache:updateBookProgress("b-ber-3", 0, false, 0)
    cache:flush()
    local c2 = cr_bridge:resolveContinueReading(false)
    assertTrue(c2 ~= nil, "Expected offline next-chapter Continue Reading candidate")
    assertEq(c2.mode, "next_chapter")
    assertEq(c2.book.id, "b-ber-3")
    assertTrue(c2.is_downloaded and fileExists(c2.local_path))
    local h2 = ReaderBridge.formatContinueReadingHero(c2)
    assertEq(h2.title, "Up Next: Berserk #3")
    assertEq(h2.badge, "Downloaded")

    -- Case 3: ONLINE fallback when local cache is completely empty (resolves from live Komga server!)
    local fresh_cache = CacheStore.open{ path = TEST_TMP .. "/empty_cr_cache.lua" }
    local online_bridge = ReaderBridge.new{
        client = client,
        cache = fresh_cache,
        settings = settings,
    }
    -- Offline on empty cache -> nil
    assertEq(online_bridge:resolveContinueReading(false), nil)
    -- Online on empty cache -> fetches live In Progress / On Deck from mock server!
    local c3 = online_bridge:resolveContinueReading(true)
    assertTrue(c3 ~= nil, "Expected online Continue Reading candidate from mock server")
    assertEq(c3.online, true)
    assertEq(c3.is_downloaded, false)
    assertTrue(c3.mode == "download_resume" or c3.mode == "download_next")
end)

--------------------------------------------------------------------------------
-- 6. v3.0 On-Demand Page Streaming, Read Lists & Native Spanish Localization
--------------------------------------------------------------------------------
print("\n[6] v3.0 Page Streaming, Read Lists & Native Spanish Localization Tests")

test("KomgaParse percent-encodes Read List URLs and parses Read List DTOs cleanly", function()
    local tricky_id = "rl/dark sci-fi#1?x=2"
    local u_detail = KomgaParse.buildReadListDetailUrl("https://komga.example", tricky_id)
    assertTrue(u_detail:find("rl%%2Fdark%%20sci%-fi%%231%%3Fx%%3D2", 1) ~= nil, "readListId not encoded: " .. u_detail)
    local u_books = KomgaParse.buildReadListBooksUrl("https://komga.example", tricky_id)
    assertTrue(u_books:find("rl%%2Fdark%%20sci%-fi%%231%%3Fx%%3D2/books", 1) ~= nil, "readList books URL not encoded: " .. u_books)
    local u_thumb = KomgaParse.buildReadListThumbnailUrl("https://komga.example", tricky_id)
    assertTrue(u_thumb:find("rl%%2Fdark%%20sci%-fi%%231%%3Fx%%3D2/thumbnail", 1) ~= nil, "readList thumb URL not encoded: " .. u_thumb)

    local parsed = KomgaParse.parseReadList({
        id = "rl-1",
        name = "Top Seinen",
        summary = "Best picks",
        ordered = true,
        bookIds = { "b1", "b2", "b3" },
        lastModified = "2026-03-01T00:00:00Z",
    })
    assertEq(parsed.id, "rl-1")
    assertEq(parsed.name, "Top Seinen")
    assertEq(parsed.booksCount, 3)
    assertTrue(parsed.ordered)
end)

test("KILLER UX v3.0: On-Demand Page Streaming + AVIF/WebP convert + prefetch + bounded LRU eviction + progress sync", function()
    local stream_dir = TEST_TMP .. "/komga_stream"
    local streamer = PageStreamer.new{
        client = client,
        cache = cache,
        sync_engine = sync_engine,
        settings = settings,
        cache_dir = stream_dir,
        max_pages = 3,
        max_bytes = 512 * 1024,
    }

    -- 1. Reject path traversal / unsafe book IDs
    local bad_p, bad_err = streamer:getPagePath("../../etc/passwd", 1)
    assertEq(bad_p, nil, "Traversal book_id must be rejected")
    assertTrue(bad_err ~= nil)

    -- 2. Load 5-page metadata from live mock server
    local pages, perr = streamer:loadBookPages("b-ber-2")
    assertTrue(pages ~= nil and #pages == 5, "Expected 5 pages: " .. tostring(perr))
    assertEq(PageStreamer.resolveConvertFormat(pages[1], "jpeg"), nil, "Native JPEG needs no convert")
    assertEq(PageStreamer.resolveConvertFormat(pages[2], "jpeg"), "jpeg", "AVIF must convert to jpeg")
    assertEq(PageStreamer.resolveConvertFormat(pages[3], "jpeg"), "jpeg", "WebP must convert to jpeg")

    -- 3. Stream pages 1 (JPEG), 2 (AVIF->jpeg), 3 (WebP->jpeg)
    local p1, m1 = streamer:getPagePath("b-ber-2", 1)
    local p2, m2 = streamer:getPagePath("b-ber-2", 2)
    local p3, m3 = streamer:getPagePath("b-ber-2", 3)
    assertTrue(p1 and fileExists(p1) and m1.cached == false and m1.converted == nil)
    assertTrue(p2 and fileExists(p2) and m2.converted == "jpeg")
    assertTrue(p3 and fileExists(p3) and m3.converted == "jpeg")
    assertEq(streamer:getStats().count, 3)

    -- Verify live mock server received convert=jpeg ONLY for AVIF/WebP pages!
    local stats_pg = client:requestJson(BASE_URL .. "/__mock/stats", { no_retry = true })
    assertTrue(#stats_pg.page_requests >= 3)
    local seen_p1, seen_p2, seen_p3 = false, false, false
    for _, req in ipairs(stats_pg.page_requests) do
        if req.bookId == "b-ber-2" and req.page == 1 then seen_p1 = (req.convert == nil or type(req.convert) == "function") end
        if req.bookId == "b-ber-2" and req.page == 2 then seen_p2 = (req.convert == "jpeg") end
        if req.bookId == "b-ber-2" and req.page == 3 then seen_p3 = (req.convert == "jpeg") end
    end
    assertTrue(seen_p1, "Page 1 native JPEG should not send convert param")
    assertTrue(seen_p2, "Page 2 AVIF must send convert=jpeg")
    assertTrue(seen_p3, "Page 3 WebP must send convert=jpeg")

    -- 4. Cache hit touches LRU atime on page 1 so page 2 & 3 become oldest
    local p1_hit, m1_hit = streamer:getPagePath("b-ber-2", 1)
    assertEq(p1_hit, p1)
    assertTrue(m1_hit.cached == true)

    -- 5. Prefetch next 2 pages (pages 4 & 5) -> with max_pages=3, oldest pages (2 & 3) MUST be evicted from disk!
    local pf = streamer:prefetchPages("b-ber-2", 3, 5, 2)
    assertEq(pf.prefetched, 2)
    assertEq(pf.errors, 0)
    assertEq(streamer:getStats().count, 3, "Bounded LRU cache must stay capped at max_pages=3")
    assertTrue(fileExists(p1), "Recently touched page 1 must survive LRU eviction")
    assertFalse(fileExists(p2), "Oldest page 2 must be evicted from disk")
    assertFalse(fileExists(p3), "Second oldest page 3 must be evicted from disk")

    -- Repeating prefetch on pages 4 & 5 skips both (already cached!)
    local pf2 = streamer:prefetchPages("b-ber-2", 3, 5, 2)
    assertEq(pf2.prefetched, 0)
    assertEq(pf2.skipped, 2)

    -- 6. Two-way Komga read-progress sync during streaming!
    online_flag = true
    -- An earlier test left this chapter as read; reading it again only counts once it is unread.
    assertEq(select(2, streamer:syncProgress("b-ber-2", 2, 5)), "already_completed")
    cache:updateBookProgress("b-ber-2", 0, false, 0)
    local ok_s1 = streamer:syncProgress("b-ber-2", 4, 5)
    assertTrue(ok_s1, "Stream progress sync page 4/5 must succeed")
    local rp_mid = client:getReadProgress("b-ber-2")
    assertEq(rp_mid.page, 4)
    assertEq(rp_mid.completed, false)

    local ok_s2 = streamer:syncProgress("b-ber-2", 5, 5)
    assertTrue(ok_s2, "Stream progress sync final page 5/5 must mark completed")
    local rp_end = client:getReadProgress("b-ber-2")
    assertEq(rp_end.page, 5)
    assertEq(rp_end.completed, true)

    -- 7. Clear stream cache deletes all remaining page files from disk!
    local cleared = streamer:clear()
    assertEq(cleared, 3, "clear() must delete all 3 cached streamed pages")
    assertFalse(fileExists(p1))
    assertEq(streamer:getStats().count, 0)
end)

test("KILLER UX v3.0: Komga Read Lists browsing, thumbnail cache, preserved list order & bulk download", function()
    local rls, err = client:getReadLists()
    assertTrue(rls ~= nil and #rls.items == 1, "Expected 1 read list: " .. tostring(err))
    local rl = rls.items[1]
    assertEq(rl.id, "rl-classics")
    assertEq(rl.name, "Dark Sci-Fi Classics")
    assertEq(rl.booksCount, 4)

    -- Detail & cover thumbnail fetch
    local detail = client:getReadList("rl-classics")
    assertEq(detail.summary, "Curated cross-series reading order")
    local rl_cc = CoverCache.new{ covers_dir = TEST_TMP .. "/rl_covers", max_files = 10 }
    local thumb_p = rl_cc:fetchCover(client, "readlist", "rl-classics", rl.lastModified)
    assertTrue(thumb_p ~= nil and fileExists(thumb_p), "Read list thumbnail must download & cache cleanly")

    -- Books preserve exact Read List order across Berserk & Akira!
    local rl_books = client:getBooksForReadList("rl-classics")
    assertEq(#rl_books.items, 4)
    assertEq(rl_books.items[1].id, "b-ber-1")
    assertEq(rl_books.items[2].id, "b-aki-1")
    assertEq(rl_books.items[3].id, "b-ber-2")
    assertEq(rl_books.items[4].id, "b-aki-2")

    -- Bulk download entire Read List ("all") into a fresh download dir
    local rl_dl_dir = TEST_TMP .. "/rl_downloads"
    os.execute("mkdir -p " .. shellQuote(rl_dl_dir))
    local rl_cache = CacheStore.open{ path = TEST_TMP .. "/rl_cache.lua" }
    local rl_q = DownloadQueue.new{
        client = client,
        cache = rl_cache,
        settings = settings,
        download_dir = rl_dl_dir,
        free_bytes_fn = function() return 2048 * 1024 * 1024 end,
    }
    local enq_all, enq_err = rl_q:enqueueReadList(rl, "all")
    assertTrue(enq_all ~= nil, "enqueueReadList failed: " .. tostring(enq_err))
    assertEq(enq_all.total_books, 4)
    assertEq(enq_all.selected_books, 4)
    assertEq(enq_all.added, 4)

    local rl_stats = rl_q:runAll()
    assertEq(rl_stats.done, 4)
    assertEq(rl_stats.failed, 0)
    assertTrue(fileExists(rl_dl_dir .. "/Berserk/0001.cbz"))
    assertTrue(fileExists(rl_dl_dir .. "/Akira/0001.cbz"))
    assertTrue(fileExists(rl_dl_dir .. "/Berserk/0002.cbz"))
    assertTrue(fileExists(rl_dl_dir .. "/Akira/0002.cbr"))

    -- Bulk download Read List ("unread") skips completed b-ber-1 and b-ber-2 (completed above)!
    local rl_dl_dir2 = TEST_TMP .. "/rl_downloads_unread"
    os.execute("mkdir -p " .. shellQuote(rl_dl_dir2))
    local rl_q2 = DownloadQueue.new{
        client = client,
        cache = CacheStore.open{ path = TEST_TMP .. "/rl_cache2.lua" },
        settings = settings,
        download_dir = rl_dl_dir2,
    }
    local enq_unread = rl_q2:enqueueReadList(rl, "unread")
    assertEq(enq_unread.selected_books, 2, "Only 2 unread books (b-aki-1, b-aki-2) should be selected")
    assertEq(enq_unread.added, 2)
end)

test("Native Spanish Localization (common/l10n.lua): ES translations & English passthrough", function()
    -- Spanish (es_ES)
    L10n.setLanguage("es_ES")
    assertTrue(L10n.isSpanish())
    assertEq(L10n.t("Read lists"), "Listas de lectura")
    assertEq(L10n.t("Sync subscriptions"), "Sincronizar suscripciones")
    assertEq(L10n.t("All series"), "Todas las series")
    assertEq(L10n.f("Page %1 of %2", 3, 20), "Página 3 de 20")

    -- Verify Continue Reading Hero localizes into Spanish automatically!
    local es_hero = ReaderBridge.formatContinueReadingHero({
        mode = "resume",
        book = { number = "2", page = 12, pagesCount = 40, seriesTitle = "Berserk" },
        is_downloaded = true,
    })
    assertEq(es_hero.title, "Seguir leyendo: Berserk #2")
    assertEq(es_hero.badge, "Página 12 de 40")

    -- Short code "es" also matches
    L10n.setLanguage("es")
    assertTrue(L10n.isSpanish())
    assertEq(L10n.t("Download queue"), "Cola de descargas")

    -- Non-Spanish falls back cleanly to English
    L10n.setLanguage("en")
    assertFalse(L10n.isSpanish())
    assertEq(L10n.t("Read lists"), "Read lists")

    L10n.setLanguage(nil)

    -- KOReader's gettext is a callable TABLE: it must be used, not replaced by a pass-through.
    local saved_l10n, saved_gt, saved_pre = package.loaded["common/l10n"], package.loaded["gettext"], package.preload["gettext"]
    package.loaded["common/l10n"], package.loaded["gettext"] = nil, nil
    package.preload["gettext"] = function()
        return setmetatable({}, { __call = function(_, msgid) return "<" .. msgid .. ">" end })
    end
    local fresh = require("common/l10n")
    fresh.setLanguage("fr")
    local text = fresh.t("Read lists")
    package.loaded["common/l10n"], package.loaded["gettext"], package.preload["gettext"] = saved_l10n, saved_gt, saved_pre
    assertEq(text, "<Read lists>")
end)

--------------------------------------------------------------------------------
-- 7. Manual HTTP/HTTPS Redirect Handling & Security Tests (LuaSec fix!)
--------------------------------------------------------------------------------
print("\n[7] Manual HTTP/HTTPS Redirect Handling & Security Tests")

test("Live Redirects: 301/302 GET JSON, 307/308 POST Basic Auth, 302 CBZ file download & CF Access login detection", function()
    -- 1. 301 & 302 same-host GET redirects preserve X-API-Key and return valid JSON
    for _, code in ipairs({ "301", "302" }) do
        local rc = KomgaClient.new{
            base_url = BASE_URL .. "/redir/" .. code,
            api_key = API_KEY,
            sleep_fn = function() end,
        }
        local ok_p, user_p = rc:ping()
        assertTrue(ok_p, "Ping through HTTP " .. code .. " redirect failed: " .. tostring(user_p))
        assertEq(user_p.email, "reader@komga.local")

        local libs, lerr = rc:getLibraries()
        assertTrue(libs ~= nil and #libs == 2, "getLibraries through HTTP " .. code .. " failed: " .. tostring(lerr))
    end

    -- 2. 307 & 308 POST redirects preserve POST method, Basic Auth header, and JSON body!
    for _, code in ipairs({ "307", "308" }) do
        local rc = KomgaClient.new{
            base_url = BASE_URL .. "/redir/" .. code,
            sleep_fn = function() end,
        }
        local gen_key, gerr = rc:generateApiKey("admin", "demo-local-only", "PReader Redirect " .. code)
        assertTrue(gen_key ~= nil and gen_key == API_KEY, "POST generateApiKey through " .. code .. " failed: " .. tostring(gerr))
    end

    -- 3. 302 redirected CBZ file download discards 302 HTML body & lands a clean valid ZIP!
    local rc_dl = KomgaClient.new{
        base_url = BASE_URL .. "/redir/302",
        api_key = API_KEY,
        sleep_fn = function() end,
    }
    local redir_part = TEST_TMP .. "/redir_ch1.cbz.part"
    local dl_res, dl_err = rc_dl:downloadFile("b-ber-1", redir_part)
    assertTrue(dl_res ~= nil and dl_res.ok == true, "Redirected downloadFile failed: " .. tostring(dl_err))
    local valid_zip, val_err = DownloadQueue.validatePartFile(redir_part, ".cbz", dl_res.content_length)
    assertTrue(valid_zip, "Redirected CBZ must be a clean ZIP (no 302 HTML corruption): " .. tostring(val_err))
    os.remove(redir_part)

    -- 4. Cloudflare Access login redirect returns clear actionable error (HTTP 403, not JSON parse error)
    local rc_cf = KomgaClient.new{
        base_url = BASE_URL .. "/redir/cf-login",
        api_key = API_KEY,
        sleep_fn = function() end,
    }
    local ok_cf, err_cf = rc_cf:ping()
    assertFalse(ok_cf, "CF Access login redirect must fail ping")
    assertTrue(tostring(err_cf):find("Cloudflare Access login", 1, true) ~= nil,
        "Expected actionable CF Access message, got: " .. tostring(err_cf))
end)

test("Redirect Security: blocks HTTPS->HTTP downgrade, allows HTTP->HTTPS TLS upgrade, strips cross-origin auth, caps loops", function()
    -- 1. HTTPS -> HTTP downgrade MUST be blocked before making second hop!
    local dg_hops = 0
    local c_dg = KomgaClient.new{
        base_url = "https://komga.example",
        api_key = "secret-api-key",
        sleep_fn = function() end,
        transport = function(req, _tls)
            dg_hops = dg_hops + 1
            assertEq(req.redirect, false, "redirect MUST always be false on underlying transport")
            return { code = 302, headers = { Location = "http://komga.example/api/v2/users/me" }, body = "" }
        end,
    }
    local ok_dg, err_dg = c_dg:ping()
    assertFalse(ok_dg)
    assertEq(dg_hops, 1, "Must NEVER perform the downgraded HTTP request")
    assertTrue(tostring(err_dg):find("HTTPS-to-HTTP", 1, true) ~= nil, "Unexpected downgrade error: " .. tostring(err_dg))

    -- 2. Same-host HTTP -> HTTPS upgrade preserves POST, Basic Auth, CF-Access headers & body AND switches to strict TLS!
    local up_calls = {}
    local c_up = KomgaClient.new{
        base_url = "http://komga.example",
        cf_access_client_id = "cf-id-up",
        cf_access_client_secret = "cf-secret-up",
        sleep_fn = function() end,
        transport = function(req, tls)
            up_calls[#up_calls + 1] = { req = req, tls = tls }
            if #up_calls == 1 then
                return { code = 301, headers = { Location = "https://komga.example/api/v2/users/me/api-keys" }, body = "" }
            end
            return { code = 201, headers = {}, body = '{"key":"upgraded-key-123"}' }
        end,
    }
    local up_key, up_err = c_up:generateApiKey("alice", "pw1234", "UpgradeTest")
    assertEq(up_key, "upgraded-key-123", "HTTP->HTTPS POST upgrade failed: " .. tostring(up_err))
    assertEq(#up_calls, 2)
    assertEq(up_calls[1].tls, nil, "First hop is plain HTTP")
    assertTrue(up_calls[2].tls ~= nil and up_calls[2].tls.verify == "peer", "Second hop must use strict TLS")
    assertEq(up_calls[2].req.method, "POST", "Same-host HTTP->HTTPS 301 must preserve POST")
    assertTrue(up_calls[2].req.body ~= nil and up_calls[2].req.body:find("UpgradeTest", 1, true) ~= nil)
    assertTrue(up_calls[2].req.headers["Authorization"] ~= nil, "Same-host upgrade preserves Authorization")
    assertEq(up_calls[2].req.headers["CF-Access-Client-Secret"], "cf-secret-up")

    -- 3. Cross-origin redirect MUST strip ALL sensitive auth headers!
    local xo_calls = {}
    local c_xo = KomgaClient.new{
        base_url = "https://komga.example",
        api_key = "secret-key-xo",
        cf_access_client_id = "cf-id-xo",
        cf_access_client_secret = "cf-sec-xo",
        sleep_fn = function() end,
        transport = function(req, _tls)
            xo_calls[#xo_calls + 1] = req
            if #xo_calls == 1 then
                return { code = 302, headers = { Location = "https://cdn.other-domain.net/api/v2/users/me" }, body = "" }
            end
            return { code = 200, headers = {}, body = '{"email":"cdn@example"}' }
        end,
    }
    local ok_xo = c_xo:ping()
    assertTrue(ok_xo)
    assertEq(#xo_calls, 2)
    assertEq(xo_calls[1].headers["X-API-Key"], "secret-key-xo")
    assertEq(xo_calls[1].headers["CF-Access-Client-Secret"], "cf-sec-xo")
    assertEq(xo_calls[2].headers["X-API-Key"], nil, "X-API-Key MUST be stripped on cross-origin redirect")
    assertEq(xo_calls[2].headers["Authorization"], nil, "Authorization MUST be stripped on cross-origin redirect")
    assertEq(xo_calls[2].headers["CF-Access-Client-Id"], nil, "CF-Access-Client-Id MUST be stripped cross-origin")
    assertEq(xo_calls[2].headers["CF-Access-Client-Secret"], nil, "CF-Access-Client-Secret MUST be stripped cross-origin")
    assertEq(xo_calls[2].headers["Accept"], "application/json", "Non-sensitive Accept header preserved")

    -- 4. Infinite redirect loop is capped cleanly at MAX_REDIRECTS (5)
    local loop_hops = 0
    local c_loop = KomgaClient.new{
        base_url = "https://komga.example",
        api_key = "k",
        sleep_fn = function() end,
        transport = function(_req, _tls)
            loop_hops = loop_hops + 1
            return { code = 302, headers = { Location = "/api/v2/users/me?hop=" .. tostring(loop_hops) }, body = "" }
        end,
    }
    local ok_loop, err_loop = c_loop:ping()
    assertFalse(ok_loop)
    assertTrue(tostring(err_loop):find("Too many redirects", 1, true) ~= nil, "Expected Too many redirects, got: " .. tostring(err_loop))
    assertEq(loop_hops, 6, "Should stop after initial request + 5 redirects")
end)

test("DNS errors carry a localized Wi-Fi hint and never a secret", function()
    L10n.setLanguage("en")
    local en_dns = KomgaClient.formatTransportError("host or service not provided, or not known (key=secret9999)", { "secret9999" })
    assertTrue(en_dns:find("Check Kobo Wi-Fi connection and server URL", 1, true) ~= nil, "Missing EN Wi-Fi hint: " .. en_dns)
    assertFalse(en_dns:find("secret9999", 1, true), "Secret leaked in DNS error")

    L10n.setLanguage("es")
    local es_dns = KomgaClient.formatTransportError("host not found", {})
    assertTrue(es_dns:find("Comprueba el Wi-Fi y la dirección del servidor", 1, true) ~= nil, "Missing ES Wi-Fi hint: " .. es_dns)

    local non_dns = KomgaClient.formatTransportError("connection refused", {})
    assertFalse(non_dns:find("Wi-Fi", 1, true), "Non-DNS error should not append Wi-Fi hint")
    L10n.setLanguage(nil)
end)

--------------------------------------------------------------------------------
-- 8. Source Checks: Spanish Coverage & No Broken Glyphs
--------------------------------------------------------------------------------
print("\n[8] Source Checks: Spanish Coverage & Glyphs")

local function pluginFiles()
    local list = {}
    local p = io.popen("find " .. shellQuote(plugin_root) .. " -name '*.lua' | sort")
    for path in p:lines() do list[#list + 1] = path end
    p:close()
    return list
end

local function readFile(path)
    local fh = assert(io.open(path, "rb"))
    local content = fh:read("*a")
    fh:close()
    return content
end

-- Small Lua tokenizer: returns { { kind = "name"|"string"|"other", text, line } }, comments removed.
local function tokenize(src)
    local tokens, pos, line = {}, 1, 1
    local function add(kind, text) tokens[#tokens + 1] = { kind = kind, text = text, line = line } end
    local function countLines(text) for _ in text:gmatch("\n") do line = line + 1 end end
    while pos <= #src do
        local c = src:sub(pos, pos)
        local long_eq = src:match("^%[(=*)%[", pos)
        if c:match("%s") then
            if c == "\n" then line = line + 1 end
            pos = pos + 1
        elseif src:sub(pos, pos + 1) == "--" then
            local eq = src:match("^%-%-%[(=*)%[", pos)
            if eq then
                local _, stop = src:find("]" .. eq .. "]", pos, true)
                countLines(src:sub(pos, stop))
                pos = stop + 1
            else
                pos = src:find("\n", pos, true) or #src + 1
            end
        elseif long_eq then
            local start = pos + #long_eq + 2
            local s, stop = src:find("]" .. long_eq .. "]", start, true)
            add("string", src:sub(start, s - 1))
            countLines(src:sub(pos, stop))
            pos = stop + 1
        elseif c == '"' or c == "'" then
            local i = pos + 1
            while src:sub(i, i) ~= c do
                i = i + (src:sub(i, i) == "\\" and 2 or 1)
                assert(i <= #src, "unterminated string at line " .. line)
            end
            add("string", assert(loadstring("return " .. src:sub(pos, i)))())
            pos = i + 1
        elseif c:match("[%a_]") then
            local name = src:match("^[%w_]+", pos)
            add("name", name)
            pos = pos + #name
        else
            add("other", c)
            pos = pos + 1
        end
    end
    return tokens
end

-- Every message handed to the translator: _("…"), _"…", L10n.t("…"), L10n.f("…", …).
-- Calls whose first argument is not a plain literal are returned apart: they could hide a message.
local function extractMessages(src)
    local found, dynamic = {}, {}
    local t = tokenize(src)
    local function text(i) return t[i] and t[i].kind ~= "string" and t[i].text or nil end
    for i = 1, #t do
        local after
        if t[i].kind == "name" and t[i].text == "_" and text(i - 1) ~= "." and text(i - 1) ~= "local" then
            after = i + 1
        elseif t[i].kind == "name" and t[i].text == "L10n" and text(i + 1) == "."
            and (text(i + 2) == "t" or text(i + 2) == "f") and text(i - 1) ~= "function" then
            after = i + 3
        end
        if after and t[after] then
            local arg = t[after].kind == "string" and after or (text(after) == "(" and after + 1) or nil
            if arg and t[arg].kind == "string" and text(arg + 1) ~= "." then
                found[#found + 1] = { msgid = t[arg].text, line = t[arg].line }
            elseif arg then
                dynamic[#dynamic + 1] = t[i].line
            end
        end
    end
    return found, dynamic
end

local function placeholders(s)
    local set = {}
    for d in s:gmatch("%%(%d)") do set[#set + 1] = d end
    table.sort(set)
    return table.concat(set, ",")
end

local function untranslated(src, dictionary)
    local problems = {}
    local found, dynamic = extractMessages(src)
    for _, m in ipairs(found) do
        local es = dictionary[m.msgid]
        if type(es) ~= "string" or es == "" then
            problems[#problems + 1] = string.format("line %d: no Spanish text for %q", m.line, m.msgid)
        elseif placeholders(es) ~= placeholders(m.msgid) then
            problems[#problems + 1] = string.format("line %d: different placeholders in the Spanish text of %q", m.line, m.msgid)
        end
    end
    for _, line in ipairs(dynamic) do
        problems[#problems + 1] = string.format("line %d: translated text is not a literal", line)
    end
    return problems, #found
end

test("The Spanish scanner itself catches missing, multi-line and dynamic messages", function()
    local dict = { ["Known"] = "Conocido", ["%1 of %2"] = "%1 de %2", ["Bad %1"] = "Malo" }
    assertEq(#untranslated('local x = _("Known") .. L10n.f("%1 of %2", 1, 2)', dict), 0)
    assertEq(#untranslated('local x = _("Unknown")', dict), 1)
    assertEq(#untranslated('local x = _(\n  "Unknown"\n)', dict), 1)
    assertEq(#untranslated("local x = ok and _('Unknown') or L10n.t([[Other]])", dict), 2)
    assertEq(#untranslated('local x = L10n.f("Bad %1", 1)', dict), 1)
    assertEq(#untranslated('local x = _(name)', dict), 1)
    assertEq(#untranslated('-- _("Only a comment")\n--[[ _("Another") ]]', dict), 0)
end)

test("0 missing Spanish strings: every _(\"…\") in EVERY .lua file has a translation in common/l10n.lua", function()
    local problems, total = {}, 0
    for _, path in ipairs(pluginFiles()) do
        if not path:find("common/l10n.lua", 1, true) then
            local list, count = untranslated(readFile(path), L10n.ES)
            total = total + count
            for _, p in ipairs(list) do problems[#problems + 1] = path .. " " .. p end
        end
    end
    assertEq(#problems, 0, "Spanish problems:\n" .. table.concat(problems, "\n"))
    assertTrue(total >= 300, "The scanner found only " .. total .. " messages")
end)

test("No visible text skips the translator (text/title/description/… = \"literal\")", function()
    local visible = {
        text = true, title = true, subtitle = true, description = true, hint = true, input_hint = true,
        ok_text = true, cancel_text = true, title_text = true, empty_text = true, info_text = true, note = true,
    }
    -- Proper names and examples that read the same in every language.
    local fine = { ["Komga"] = true, ["http://192.168.1.10:25600"] = true, ["1-50"] = true }
    local problems = {}
    for _, path in ipairs(pluginFiles()) do
        local t = tokenize(readFile(path))
        for i = 1, #t - 2 do
            local lit = t[i + 2]
            if t[i].kind == "name" and visible[t[i].text] and t[i + 1].text == "=" and t[i + 1].kind == "other"
                and lit.kind == "string" and lit.text:find("%a%a") and not fine[lit.text] then
                problems[#problems + 1] = string.format("%s:%d %s = %q", path, lit.line, t[i].text, lit.text)
            end
        end
    end
    assertEq(#problems, 0, "Untranslated visible text:\n" .. table.concat(problems, "\n"))
end)

test("0 emojis: only glyphs that KOReader's fonts can draw appear in the plugin", function()
    -- Symbols outside normal text that are known to render on Kobo with the UI font.
    local allowed = { [0x2193] = true, [0x2713] = true } -- ↓ ✓
    local problems = {}
    for _, path in ipairs(pluginFiles()) do
        local line = 1
        for ch in readFile(path):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
            if ch == "\n" then line = line + 1 end
            if #ch >= 3 then
                local cp = #ch == 3 and (ch:byte(1) % 16) * 4096 or (ch:byte(1) % 8) * 262144 + (ch:byte(2) % 64) * 4096
                cp = cp + (ch:byte(#ch - 1) % 64) * 64 + ch:byte(#ch) % 64
                if cp >= 0x2190 and not allowed[cp] then
                    problems[#problems + 1] = string.format("%s:%d U+%04X %s", path, line, cp, ch)
                end
            end
        end
    end
    assertEq(#problems, 0, "Emoji or symbols without a glyph:\n" .. table.concat(problems, "\n"))
end)

--------------------------------------------------------------------------------
-- KOReader stand-in for UI tests: real plugin code + real frontend/ui/trapper.lua on simple widgets
-- and a virtual clock. `withKoreader` loads a private copy of every plugin module and restores the
-- previous ones at the end.
--------------------------------------------------------------------------------
local koreader_runs = 0

local function withKoreader(fn)
    koreader_runs = koreader_runs + 1
    local home = TEST_TMP .. "/ko" .. koreader_runs
    os.execute("mkdir -p " .. shellQuote(home .. "/dl") .. " " .. shellQuote(home .. "/cache"))

    local env = {
        home = home,
        now = 0,
        tasks = {},
        stack = {},        -- widgets on screen
        shown = {},        -- every widget ever shown
        images = {},       -- every ImageWidget created
        opened_files = {},
        events = {},
        standby = 0,
        connected = true,  -- joined to a network…
        online = false,    -- …that has no internet (a home server is still reachable)
        when_connected = 0,
        when_online = 0,
    }

    local Geom = {}
    Geom.__index = Geom
    function Geom:new(o) return setmetatable(o or {}, Geom) end
    function Geom:copy() return Geom:new{ x = self.x, y = self.y, w = self.w, h = self.h } end
    function Geom:combine() return self:copy() end

    local Widget = {}
    Widget.__index = Widget
    function Widget:extend(o)
        o = o or {}
        o.__index = o
        return setmetatable(o, { __index = self })
    end
    function Widget:new(o)
        o = setmetatable(o or {}, { __index = self })
        if o.init then o:init() end
        return o
    end
    function Widget:getSize()
        if self.dimen then return Geom:new{ w = self.dimen.w, h = self.dimen.h } end
        if self.width and self.height then return Geom:new{ w = self.width, h = self.height } end
        if self[1] and self[1].getSize then return self[1]:getSize() end
        return Geom:new{ w = self.width or 0, h = self.height or 0 }
    end
    function Widget:clear() for i = #self, 1, -1 do self[i] = nil end end
    function Widget:paintTo() end
    function Widget:free() end
    function Widget:resetLayout() end
    local function class(name, def)
        local c = Widget:extend(def)
        c.class = name
        return c
    end

    local TextWidget = class("TextWidget", {
        getSize = function(self)
            local w = 9 * #tostring(self.text)
            return Geom:new{ w = self.max_width and math.min(w, self.max_width) or w, h = 24 }
        end,
        setText = function(self, text) self.text = text end,
    })
    local function group(name, vertical)
        return class(name, {
            getSize = function(self)
                local along, across = 0, 0
                for _, w in ipairs(self) do
                    local s = w:getSize()
                    along = along + (vertical and s.h or s.w)
                    across = math.max(across, vertical and s.w or s.h)
                end
                return Geom:new{ w = vertical and across or along, h = vertical and along or across }
            end,
        })
    end

    -- The parts of ui/widget/menu the plugin relies on.
    local Menu = class("Menu", {
        init = function(self)
            self.show_parent = self.show_parent or self
            self.width, self.height = self.width or 1072, self.height or 1448
            self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
            self.inner_dimen = self.dimen:copy()
            self.title_bar = self.custom_title_bar
            self.item_group = Widget:new{}
            self.paths = {}
            self.page = 1
            self.perpage = self.items_per_page or 12
            self:updateItems()
        end,
        getPageNumber = function(self, n) return math.max(1, math.ceil(n / self.perpage)) end,
        switchItemTable = function(self, title, items, n)
            if title then self.title = title end
            if items then self.item_table = items end
            if n == nil then self.page = 1 elseif n >= 0 then self.page = self:getPageNumber(n) end
            self:updateItems(1)
        end,
        updateItems = function() end,
        updatePageInfo = function() end,
        onGotoPage = function(self, page) self.page = page; self:updateItems() return true end,
    })

    local InfoMessage = class("InfoMessage", {
        init = function(self)
            self.movable = { getMovedOffset = function() end, setMovedOffset = function() end }
            self[1] = Widget:new{ Widget:new{ dimen = Geom:new{ x = 0, y = 0, w = 1, h = 1 } } }
        end,
    })
    local Dialog = {
        onShowKeyboard = function() end,
        getInputText = function(self) return self.input end,
        getFields = function(self)
            local out = {}
            for i, f in ipairs(self.fields or {}) do out[i] = f.text end
            return out
        end,
    }
    local function dialog(name)
        local def = {}
        for k, v in pairs(Dialog) do def[k] = v end
        return class(name, def)
    end

    local UIManager = {}
    function UIManager:show(w)
        env.shown[#env.shown + 1] = w
        env.stack[#env.stack + 1] = w
        if w.onShow then w:onShow() end
    end
    function UIManager:close(w)
        for i = #env.stack, 1, -1 do
            if env.stack[i] == w then
                table.remove(env.stack, i)
                if w.onCloseWidget then w:onCloseWidget() end
                return
            end
        end
    end
    function UIManager:scheduleIn(delay, task)
        env.tasks[#env.tasks + 1] = { at = env.now + delay, task = task }
    end
    function UIManager:nextTick(task) self:scheduleIn(0, task) end
    function UIManager:unschedule(task)
        for i = #env.tasks, 1, -1 do
            if env.tasks[i].task == task then table.remove(env.tasks, i) end
        end
    end
    function UIManager:setDirty(_w, region) if type(region) == "function" then region() end end
    function UIManager:forceRePaint() end
    function UIManager:broadcastEvent(event) env.events[#env.events + 1] = event end
    function UIManager:preventStandby() env.standby = env.standby + 1 end
    function UIManager:allowStandby() env.standby = env.standby - 1 end

    local screen = {
        bb = {},
        getWidth = function() return 1072 end,
        getHeight = function() return 1448 end,
        getSize = function() return Geom:new{ x = 0, y = 0, w = 1072, h = 1448 } end,
        scaleBySize = function(_, n) return n * 2 end,
        refreshUI = function() end,
    }
    local NetworkMgr = {
        isConnected = function() return env.connected end,
        isOnline = function() return env.online end,
        runWhenConnected = function(_, cb) env.when_connected = env.when_connected + 1; env.waiting = cb end,
        runWhenOnline = function(_, cb) env.when_online = env.when_online + 1; env.waiting = cb end,
        turnOffWifi = function() env.wifi_off = true end,
    }
    env.NetworkMgr = NetworkMgr

    local stores = {}
    local stubs = {
        ["device"] = {
            screen = screen,
            hasKeys = function() return true end,
            isTouchDevice = function() return true end,
            input = { group = { Back = {}, PgFwd = {}, PgBack = {} } },
        },
        ["datastorage"] = {
            getDataDir = function() return home end,
            getSettingsDir = function() return home end,
            getCacheDir = function() return home .. "/cache" end,
        },
        ["luasettings"] = {
            open = function(_, path)
                stores[path] = stores[path] or {}
                return {
                    readSetting = function(_, k) return stores[path][k] end,
                    saveSetting = function(_, k, v) stores[path][k] = v end,
                    flush = function() end,
                }
            end,
        },
        ["ffi/blitbuffer"] = {},
        ["ffi/util"] = { template = function(s) return s end },
        ["logger"] = { info = function() end, warn = function() end, dbg = function() end, err = function() end },
        ["gettext"] = setmetatable({}, { __call = function(_, s) return s end }), -- a callable TABLE, like the real one
        ["dispatcher"] = { registerAction = function() end },
        ["ui/event"] = { new = function(_, name, ...) return { name = name, args = { ... } } end },
        ["ui/font"] = { getFace = function(_, _name, size) return { size = size or 20 } end },
        ["ui/geometry"] = Geom,
        ["ui/gesturerange"] = Widget,
        ["ui/uimanager"] = UIManager,
        ["ui/network/manager"] = NetworkMgr,
        ["apps/reader/readerui"] = {
            showReader = function(_, file) env.opened_files[#env.opened_files + 1] = file end,
        },
        ["ui/widget/menu"] = Menu,
        ["ui/widget/infomessage"] = InfoMessage,
        ["ui/widget/textwidget"] = TextWidget,
        ["ui/widget/verticalgroup"] = group("VerticalGroup", true),
        ["ui/widget/horizontalgroup"] = group("HorizontalGroup", false),
        ["ui/widget/verticalspan"] = class("VerticalSpan", { getSize = function(self) return Geom:new{ w = 0, h = self.width } end }),
        ["ui/widget/horizontalspan"] = class("HorizontalSpan", { getSize = function(self) return Geom:new{ w = self.width, h = 0 } end }),
        ["ui/widget/imagewidget"] = class("ImageWidget", { init = function(self) env.images[#env.images + 1] = self end }),
    }
    for _, name in ipairs({ "ConfirmBox", "ButtonDialog", "InputDialog", "MultiInputDialog", "TextViewer",
        "SpinWidget", "PathChooser", "TrapWidget" }) do
        stubs["ui/widget/" .. name:lower()] = dialog(name)
    end
    for _, name in ipairs({ "container/centercontainer", "container/framecontainer", "container/inputcontainer",
        "container/leftcontainer", "container/widgetcontainer", "button", "iconbutton", "iconwidget",
        "linewidget", "progresswidget", "textboxwidget" }) do
        stubs["ui/widget/" .. name] = class(name)
    end

    local names = { "ui/trapper" }
    for k in pairs(stubs) do names[#names + 1] = k end
    for _, path in ipairs(pluginFiles()) do names[#names + 1] = path:sub(#plugin_root + 2):gsub("%.lua$", "") end
    local saved_loaded, saved_preload = {}, {}
    for _, name in ipairs(names) do
        saved_loaded[name], saved_preload[name] = package.loaded[name], package.preload[name]
        package.loaded[name] = nil
        if stubs[name] then package.preload[name] = function() return stubs[name] end end
    end
    -- KOReader's own Trapper, so its coroutine rules are the real ones.
    package.preload["ui/trapper"] = function() return dofile(preader_root .. "/frontend/ui/trapper.lua") end

    -- Run what is due during the next `seconds` of virtual time; at most `max_tasks` of them.
    function env.pump(seconds, max_tasks)
        local limit, count = env.now + (seconds or 0), 0
        while not max_tasks or count < max_tasks do
            local first
            for i, t in ipairs(env.tasks) do
                if t.at <= limit and (not first or t.at < env.tasks[first].at) then first = i end
            end
            if not first then break end
            local due = table.remove(env.tasks, first)
            env.now = math.max(env.now, due.at)
            due.task()
            count = count + 1
        end
        if not max_tasks then env.now = limit end
        return count
    end
    function env.top() return env.stack[#env.stack] end
    function env.isShown(w)
        for _, s in ipairs(env.stack) do if s == w then return true end end
        return false
    end
    -- Every widget below `root` for which `want` is true.
    function env.find(root, want, out, seen)
        out, seen = out or {}, seen or {}
        if type(root) ~= "table" or seen[root] then return out end
        seen[root] = true
        if want(root) then out[#out + 1] = root end
        for _, child in ipairs(root) do env.find(child, want, out, seen) end
        return out
    end
    function env.button(w, text)
        for _, row in ipairs(w and w.buttons or {}) do
            for _, b in ipairs(row) do
                if b.text == text or b.text:find(text, 1, true) == 1 then return b end
            end
        end
        error(string.format("no button %q in %s %q", text, tostring(w and w.class), tostring(w and (w.title or w.text))), 2)
    end
    function env.press(w, text)
        local b = env.button(w, text)
        assertTrue(b.enabled ~= false, "button is disabled: " .. text)
        b.callback()
    end
    function env.newPlugin(configured)
        local plugin = env.Plugin:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.settings:set("download_dir", home .. "/dl")
        if configured ~= false then
            plugin.settings:set("server_url", BASE_URL)
            plugin.settings:set("api_key", API_KEY)
            plugin.settings:set("block_timeout", 5)
            plugin:rebuildClient()
        end
        return plugin
    end

    local function run()
        local env_l10n = require("common/l10n")
        env_l10n.setLanguage("es")
        env.L10n = env_l10n
        env.Plugin = assert(dofile(plugin_root .. "/main.lua"))
        fn(env)
    end
    local ok, err = xpcall(run, function(e) return type(e) == "string" and e:find("\n") and e or debug.traceback(tostring(e), 2) end)
    for _, name in ipairs(names) do
        package.loaded[name], package.preload[name] = saved_loaded[name], saved_preload[name]
    end
    if not ok then error(err, 0) end
end

local function mock(path, body)
    local res, err = client:requestJson(BASE_URL .. "/__mock/" .. path, { method = "POST", body = body or { ok = true }, no_retry = true })
    assertTrue(res ~= nil, "mock " .. path .. ": " .. tostring(err))
    return res
end
local function mockStats()
    return assert(client:requestJson(BASE_URL .. "/__mock/stats", { no_retry = true }))
end
local function addSeries(id, title)
    mock("add_series", { id = id, title = title })
end
local function addChapter(id, series_id, number, opts)
    local body = { id = id, seriesId = series_id, number = tostring(number), sort = number, title = "Capitulo " .. number }
    for k, v in pairs(opts or {}) do body[k] = v end
    mock("add_chapter", body)
end
local function booksOf(series_id)
    return assert(client:getBooksForSeries(series_id)).items
end

--------------------------------------------------------------------------------
-- 9. Slow downloads over a REAL socket (trapper.lua: attempt to yield across C-call boundary)
--------------------------------------------------------------------------------
print("\n[9] Slow Downloads over a Real Socket")

ffi.cdef[[
    struct komga_test_sockaddr { unsigned short family; unsigned short port; unsigned int addr; char zero[8]; };
    int socket(int domain, int type, int protocol);
    int connect(int fd, const struct komga_test_sockaddr *addr, unsigned int len);
    long send(int fd, const void *buf, size_t len, int flags);
    long recv(int fd, void *buf, size_t len, int flags);
    int close(int fd);
]]

-- HTTP client on a plain TCP socket. Like LuaSocket, it runs the sink from inside a C function
-- (string.gsub here, socket.protect there), so a sink that yields fails in exactly the same way.
local function makeFfiSocketHttp()
    local function throughC(fn, ...)
        local args, res = { ... }, nil
        string.gsub("x", "x", function() res = { fn(unpack(args)) } end)
        return unpack(res)
    end
    local function request(params)
        local port, path = params.url:match("^http://127%.0%.0%.1:(%d+)(.*)$")
        if not port then return nil, "host not found" end
        port = tonumber(port)
        local fd = C.socket(2, 1, 0)
        assert(fd >= 0, "socket() failed")
        local addr = ffi.new("struct komga_test_sockaddr")
        addr.family, addr.addr = 2, 0x0100007F
        addr.port = (port % 256) * 256 + math.floor(port / 256)
        if C.connect(fd, addr, ffi.sizeof(addr)) ~= 0 then
            C.close(fd)
            return nil, "connection refused"
        end
        local function finish(...) C.close(fd) return ... end

        local lines = { (params.method or "GET") .. " " .. path .. " HTTP/1.1", "Host: 127.0.0.1:" .. port, "Connection: close" }
        for k, v in pairs(params.headers or {}) do lines[#lines + 1] = k .. ": " .. tostring(v) end
        local out = table.concat(lines, "\r\n") .. "\r\n\r\n" .. (params.source and params.source() or "")
        while #out > 0 do
            local n = tonumber(C.send(fd, out, #out, 0x4000))
            if n <= 0 then return finish(nil, "closed") end
            out = out:sub(n + 1)
        end

        local buf, head, code, headers = ffi.new("char[8192]"), "", nil, {}
        while true do
            local n = tonumber(C.recv(fd, buf, 8192, 0))
            if n < 0 then return finish(nil, "timeout") end
            if n == 0 then break end
            local chunk = ffi.string(buf, n)
            if not code then
                head = head .. chunk
                chunk = ""
                local _, stop = head:find("\r\n\r\n", 1, true)
                if stop then
                    code = tonumber(head:match("^HTTP/%d%.%d (%d+)"))
                    for k, v in head:sub(1, stop):gmatch("\r\n([^:\r\n]+):%s*([^\r\n]*)") do headers[k:lower()] = v end
                    chunk = head:sub(stop + 1)
                end
            end
            if #chunk > 0 and params.sink then
                local ok, res, err = pcall(throughC, params.sink, chunk)
                if not ok then C.close(fd) error(res, 0) end
                if not res then return finish(nil, err or "sink error") end
            end
        end
        if params.sink then params.sink(nil) end
        return finish(1, code, headers, "HTTP/1.1 " .. tostring(code))
    end
    return { request = request }
end

local http_clients = { { name = "TCP socket", install = function()
    package.loaded["socket.http"] = makeFfiSocketHttp()
end } }

-- KOReader's own LuaSocket, when a Linux runtime is around (KOREADER_COMMON=<dir with socket.lua>).
do
    local candidates = {
        os.getenv("KOREADER_COMMON") or "",
        preader_root .. "/common",
        preader_root .. "/../build_cache/linux_runtime/lib/koreader/common",
    }
    for _, dir in ipairs(candidates) do
        if dir ~= "" and fileExists(dir .. "/socket.lua") then
            local old_path, old_cpath = package.path, package.cpath
            local keep = { "socket", "socket.core", "socket.http", "socket.url", "socket.headers", "ltn12", "mime", "mime.core" }
            local loaded, preload = {}, {}
            for _, m in ipairs(keep) do
                loaded[m], preload[m] = package.loaded[m], package.preload[m]
                package.loaded[m], package.preload[m] = nil, nil
            end
            package.path, package.cpath = dir .. "/?.lua;" .. old_path, dir .. "/?.so;" .. old_cpath
            local real = {}
            local ok = pcall(function()
                real.http = require("socket.http")
                real.ltn12 = require("ltn12")
            end)
            package.path, package.cpath = old_path, old_cpath
            for _, m in ipairs(keep) do package.loaded[m], package.preload[m] = loaded[m], preload[m] end
            if ok then
                http_clients[#http_clients + 1] = { name = "KOReader LuaSocket", install = function()
                    package.loaded["socket.http"], package.loaded["ltn12"] = real.http, real.ltn12
                end }
                break
            end
        end
    end
    if #http_clients == 1 then print("  [note] KOReader's LuaSocket not found: only the plain TCP client is used") end
end

local function withHttp(http, fn)
    local saved_http, saved_ltn12 = package.loaded["socket.http"], package.loaded["ltn12"]
    http.install()
    local ok, err = pcall(fn)
    package.loaded["socket.http"], package.loaded["ltn12"] = saved_http, saved_ltn12
    if not ok then error(err, 0) end
end

addSeries("ser-slow", "One Piece")
for i, _http in ipairs(http_clients) do
    addChapter("b-slow-" .. i, "ser-slow", i, { slow_seconds = 2.6, size = 600000 })
    addChapter("b-fast-" .. i, "ser-slow", 10 + i, { plain = true, size = 50000 })
end

for i, http in ipairs(http_clients) do
    test("Control (" .. http.name .. "): yielding inside on_progress really breaks the download", function()
        withHttp(http, function()
            local result
            local co = coroutine.create(function()
                result = { client:downloadFile("b-fast-" .. i, TEST_TMP .. "/control.part", {
                    attempts = 1,
                    on_progress = function() coroutine.yield() end,
                }) }
            end)
            coroutine.resume(co)
            assertTrue(result ~= nil, "the download must not have been suspended")
            assertEq(result[1], nil)
            assertTrue(tostring(result[2]):find("C-call boundary", 1, true) ~= nil, "got: " .. tostring(result[2]))
        end)
    end)

    test("Slow download >2 s (" .. http.name .. ") through KomgaPlugin + the real Trapper popup finishes cleanly", function()
        withKoreader(function(env)
            withHttp(http, function()
                local plugin = env.newPlugin()
                local queue = plugin.queue
                local books = {}
                for _, b in ipairs(booksOf("ser-slow")) do
                    if b.id == "b-slow-" .. i or b.id == "b-fast-" .. i then books[#books + 1] = b end
                end
                assertEq(#books, 2)
                assertEq(assert(queue:enqueueBooks(books, books)).added, 2)

                local popup_texts, last = {}, nil
                local trapper = require("ui/trapper")
                local info = trapper.info
                trapper.info = function(self, text, fast, skip)
                    if text ~= last then popup_texts[#popup_texts + 1] = text end
                    last = text
                    return info(self, text, fast, skip)
                end

                local clock = os.time()
                local updates = 0
                plugin:startQueueRunner(function() updates = updates + 1 end)
                env.pump(5)
                assertTrue(os.time() - clock >= 2, "the transfer must really be slow")

                for _, b in ipairs(books) do
                    local item = queue:getItem(b.id)
                    assertEq(item.status, "done", b.id .. ": " .. tostring(item.error))
                    local file = io.open(item.dest, "rb")
                    assertTrue(file ~= nil, "missing file " .. item.dest)
                    assertEq(file:seek("end"), b.sizeBytes, "size of " .. b.id)
                    file:close()
                    assertFalse(fileExists(item.dest .. ".part"), ".part left behind")
                end
                assertFalse(queue.running, "queue still marked as running")
                assertEq(env.standby, 0, "standby must be allowed again")
                assertTrue(updates >= 4, "the screen behind must be told about each chapter")

                local all = table.concat(popup_texts, "\n---\n")
                assertTrue(all:find("Descargando 1 de 2", 1, true) and all:find("Descargando 2 de 2", 1, true), all)
                assertTrue(all:find("%d+ %% · %d+[,%d]* [KM]B/s") ~= nil, "no live progress in the popup:\n" .. all)
                -- What is left on screen is the final report, not a dead popup.
                assertEq(#env.stack, 1)
                assertEq(env.top().text, "Descargados: 2")
            end)
        end)
    end)
end

test("Background and quiet downloads: chapters arrive, and quiet ones never show anything", function()
    addSeries("ser-quiet", "Vinland Saga")
    for n = 1, 3 do addChapter("b-quiet-" .. n, "ser-quiet", n, { plain = true, size = 20000 }) end
    withKoreader(function(env)
        withHttp(http_clients[#http_clients], function()
            local plugin = env.newPlugin()
            local books = booksOf("ser-quiet")
            plugin.queue:enqueueBooks(books, books)
            plugin:startQueueRunner(nil, { quiet = true })
            assertEq(env.pump(0.15), 1, "one step at a time")
            assertEq(plugin.queue:getStats().done, 1, "one chapter per UI tick, so taps work in between")
            assertTrue(plugin.queue.running)
            env.pump(5)
            assertEq(plugin.queue:getStats().done, 3)
            assertFalse(plugin.queue.running)
            assertEq(env.standby, 0)
            assertEq(#env.shown, 0, "a quiet download must not show any widget")

            -- Errors stay quiet too.
            plugin.settings:set("min_free_space_mb", 1024 * 1024 * 1024)
            plugin:startQueueRunner(nil, { quiet = true })
            env.pump(5)
            assertEq(#env.shown, 0)
        end)
    end)
end)

test("Tapping the popup asks between chapters, pauses the rest, and resuming finishes them", function()
    addSeries("ser-stop", "Monster")
    for n = 1, 3 do addChapter("b-stop-" .. n, "ser-stop", n, { plain = true, size = 20000 }) end
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local queue = plugin.queue
        local books = booksOf("ser-stop")
        queue:enqueueBooks(books, books)
        plugin:startQueueRunner()
        assertEq(queue:getStats().done, 1, "chapter 1 is in and the popup waits for a tap")
        assertEq(env.top().class, "InfoMessage")
        env.top().dismiss_callback()
        assertEq(env.top().class, "ConfirmBox")
        assertEq(env.top().ok_text, "Parar")
        env.top().ok_callback()
        env.pump(2)
        local s = queue:getStats()
        assertEq(s.done, 1)
        assertEq(s.active, 2, "the rest must stay in the queue")
        assertTrue(queue.paused)
        assertFalse(queue.running)
        assertEq(env.standby, 0)
        assertEq(env.top().text, "Descargas en pausa. Quedan en la cola: 2")

        plugin:startQueueRunner()
        env.pump(5)
        assertEq(queue:getStats().done, 3)
    end)
end)

test("runAll always cleans up: crashing chapters, crashing callbacks and stale cancel flags", function()
    addSeries("ser-crash", "Pluto")
    for n = 1, 3 do addChapter("b-crash-" .. n, "ser-crash", n, { plain = true }) end
    local prevented, allowed = 0, 0
    local q = DownloadQueue.new{
        client = client, settings = settings, download_dir = TEST_TMP .. "/crash_dl",
        on_prevent_standby = function() prevented = prevented + 1 end,
        on_allow_standby = function() allowed = allowed + 1 end,
    }
    local books = booksOf("ser-crash")
    q:enqueueBooks(books, books)

    local real = q.runItem
    q.runItem = function(self, item, cbs)
        if item.book_id == "b-crash-2" then
            self.active_book_id = item.book_id
            item.status = "running"
            error("boom")
        end
        return real(self, item, cbs)
    end
    local stats = q:runAll({
        on_item_start = function() error("callback boom") end,
        on_batch_done = function() error("late boom") end,
    })
    assertFalse(q.running)
    assertEq(q.active_book_id, nil)
    assertEq(prevented, 1)
    assertEq(allowed, 1)
    assertEq(stats.done, 2, "a crash only loses its own chapter")
    assertEq(q:getItem("b-crash-2").status, "failed")

    -- Even when the loop itself dies.
    q.runItem = real
    q:retryFailed()
    q._findNextPending = function() error("loop boom") end
    stats = q:runAll()
    assertTrue(tostring(stats.error):find("loop boom", 1, true) ~= nil)
    assertFalse(q.running)
    assertEq(allowed, 2)
    q._findNextPending = nil

    -- A cancel request left over from an interrupted run must not cancel the chapter again.
    local item = q:getItem("b-crash-2")
    item.status, item._cancel_requested = "paused", true
    q.paused = true
    q:resume()
    assertEq(item._cancel_requested, nil)
    item.status, item._cancel_requested = "failed", true
    q:retryFailed()
    assertEq(item._cancel_requested, nil)
    assertEq(q:runAll().done, 3)
end)

test("Cancelling a chapter in the middle of the transfer leaves no .part and continues with the next", function()
    addSeries("ser-cancel", "Dorohedoro")
    addChapter("b-cancel-1", "ser-cancel", 1, { slow_seconds = 1, size = 400000 })
    addChapter("b-cancel-2", "ser-cancel", 2, { plain = true })
    withHttp(http_clients[#http_clients], function()
        local q = DownloadQueue.new{ client = client, settings = settings, download_dir = TEST_TMP .. "/cancel_dl" }
        local books = booksOf("ser-cancel")
        q:enqueueBooks(books, books)
        q:runAll({ on_progress = function(item) if item.book_id == "b-cancel-1" then q:cancelItem("b-cancel-1") end end })
        assertEq(q:getItem("b-cancel-1").status, "cancelled")
        assertFalse(fileExists(q:getItem("b-cancel-1").dest .. ".part"))
        assertEq(q:getItem("b-cancel-2").status, "done")
    end)
end)

--------------------------------------------------------------------------------
-- 10. Entry point, hub, search/filter, online reader, queue screen
--------------------------------------------------------------------------------
print("\n[10] Screens: Entry Point, Hub, Search & Filter, Online Reader, Queue")

local function countRequests(stats, pattern)
    local n = 0
    for _, r in ipairs(stats.requests or {}) do if r:find(pattern) then n = n + 1 end end
    return n
end

test("Menu entry: one tap opens the hub, long press opens settings, and _meta has no `name`", function()
    withKoreader(function(env)
        local meta = dofile(plugin_root .. "/_meta.lua")
        assertEq(meta.name, nil)
        assertEq(meta.fullname, "Manga en Komga")
        local plugin = env.newPlugin()
        local items = {}
        plugin:addToMainMenu(items)
        assertEq(items.komga.sub_item_table, nil)
        assertEq(items.komga.sub_item_table_func, nil)
        items.komga.callback()
        assertTrue(plugin.hub ~= nil and env.top() == plugin.hub, "a tap must open the hub")
        items.komga.hold_callback()
        assertEq(env.top().class, "Menu")
        assertEq(env.top().title, "Ajustes de Komga")
    end)
end)

test("Hub paints from the cache with ZERO requests, then refreshes in later ticks", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        plugin.cache:recordSeries{ id = "ser-berserk", title = "Berserk", booksCount = 5 }
        plugin.cache:recordBook{ id = "b-ber-2", seriesId = "ser-berserk", seriesTitle = "Berserk", number = "2",
            title = "The Brand", page = 12, pagesCount = 40, inProgress = true, readDate = "2026-01-02T12:00:00Z" }
        mock("clear_log")
        plugin:showBrowser()
        assertEq(#(mockStats().requests or {}), 0, "network used before painting")
        assertEq(plugin.hub.candidate and plugin.hub.candidate.book.id, "b-ber-2", "continue card comes from the cache")

        local texts = {}
        for _, w in ipairs(env.find(plugin.hub, function(w) return type(w.text) == "string" end)) do texts[w.text] = true end
        for _, tile in ipairs({ "Todas las series", "Bibliotecas", "Colecciones", "Listas de lectura", "Añadido recientemente",
            "Siguiente por leer", "Descargado (sin conexión)", "Suscripciones", "Cola de descargas (0)",
            "Sincronizar suscripciones", "Ajustes" }) do
            assertTrue(texts[tile], "missing in the hub: " .. tile)
        end

        env.pump(2)
        assertTrue(countRequests(mockStats(), "books") > 0, "suggestions are refreshed afterwards")
        assertTrue(env.isShown(plugin.hub))

        -- Reopening right away does not ask again.
        mock("clear_log")
        plugin:showBrowser()
        env.pump(2)
        assertEq(countRequests(mockStats(), "ondeck"), 0)
    end)
end)

test("Without a server: the hub opens, and one tap leads straight to the server dialog", function()
    withKoreader(function(env)
        local plugin = env.newPlugin(false)
        plugin:showBrowser()
        local cards = env.find(plugin.hub, function(w) return w.onTapArea ~= nil end)
        cards[1]:onTapArea()
        assertEq(env.top().class, "MultiInputDialog")
        assertEq(env.top().title, "Servidor Komga")
        assertEq(#env.top().fields, 2)
    end)
end)

test("LAN server without internet: connected is enough; offline waits for runWhenConnected", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local ran = 0
        local function go() ran = ran + 1 end
        env.connected, env.online = true, false
        plugin:runOnline(go)
        assertEq(ran, 1, "must not require internet")
        env.connected = false
        plugin:runOnline(go)
        assertEq(ran, 1)
        assertEq(env.when_connected, 1)
        assertEq(env.when_online, 0)
        env.waiting()
        assertEq(ran, 2)
        -- KOReader versions without the "connected" functions.
        env.NetworkMgr.isConnected, env.NetworkMgr.runWhenConnected = nil, nil
        env.online = true
        plugin:runOnline(go)
        assertEq(ran, 3)
        env.online = false
        plugin:runOnline(go)
        assertEq(env.when_online, 1)
    end)
end)

test("TextFilter ignores case and accents and needs every word", function()
    local TextFilter = require("common/textfilter")
    assertTrue(TextFilter.matches("Pokémon Adventures", "POKEMON"))
    assertTrue(TextFilter.matches("La espada del Inmortal", "inmortal espada"))
    assertTrue(TextFilter.matches("Pokemon", "pokémon"))
    assertTrue(TextFilter.matches("Año Ñu", "ano nu"))
    assertFalse(TextFilter.matches("One Piece", "one punch"))
    assertTrue(TextFilter.matches("100% (a.b)", "% (a.b"), "the query is plain text, not a pattern")
    assertFalse(TextFilter.isActive("   "))
end)

local function manySeries(n)
    local list = {}
    for i = 1, n do
        list[i] = {
            id = "local-" .. i,
            title = (i % 3 == 0 and "Pokémon " or "Serie ") .. i,
            booksCount = 10, booksUnreadCount = 7, booksInProgressCount = 1,
        }
    end
    return list
end

test("Search button in every view: Filtrar / Buscar en Komga / Borrar, chip, and the filter survives everything", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        plugin.settings:set("cache_covers", false)
        local Browser = require("ui/browser")
        local nav = Browser.showSeriesView(plugin, { title = "Todas las series", series = manySeries(60) })
        assertEq(#nav.menu.item_table, 60)
        assertEq(nav.menu.perpage * nav.menu.columns, 6, "3x2 by default")

        nav.title_bar.search_button.callback()
        local dialog = env.top()
        assertEq(dialog.class, "InputDialog")
        for _, text in ipairs({ "Filtrar", "Buscar en Komga", "Borrar" }) do
            assertTrue(env.button(dialog, text).enabled ~= false, text)
        end
        dialog.input = "pokemon"
        env.press(dialog, "Filtrar")
        local function chip()
            local found = env.find(nav.title_bar, function(w) return type(w.text) == "string" and w.text:find("^Filtro") end)
            return found[1] and found[1].text
        end
        assertEq(#nav.menu.item_table, 20)
        assertEq(chip(), "Filtro: «pokemon» · 20 de 60")

        nav.menu:onGotoPage(3)
        nav:refresh()
        assertEq(nav.menu.page, 3, "refreshing keeps the page")
        assertEq(#nav.menu.item_table, 20, "turning pages keeps the filter")
        nav:toggleLayout()
        assertEq(plugin.settings:get("view_mode"), "list")
        assertEq(#nav.menu.item_table, 20, "grid -> list keeps the filter")
        assertEq(#nav.menu.all_items, 60)
        nav:toggleLayout()
        assertEq(#nav.menu.item_table, 20, "list -> grid keeps the filter")

        -- Another view on top and back: filter and page are still there.
        nav.menu:onGotoPage(2)
        Browser.showSeriesView(plugin, { title = "Otra", series = manySeries(3) })
        assertEq(#nav.menu.item_table, 3)
        nav:back()
        assertEq(#nav.menu.item_table, 20)
        assertEq(nav.menu.page, 2)

        -- Tapping the chip clears it.
        nav.title_bar.chip_area:onTapArea()
        assertEq(#nav.menu.item_table, 60)
        assertEq(chip(), nil)

        -- "Borrar" clears it too; nothing found says so.
        nav:setFilter("no existe")
        assertEq(#nav.menu.item_table, 0)
        assertTrue(nav.menu.empty_text:find("Nada coincide", 1, true) ~= nil, nav.menu.empty_text)
        nav.title_bar.search_button.callback()
        assertEq(env.top().input, "no existe")
        env.press(env.top(), "Borrar")
        assertEq(#nav.menu.item_table, 60)
    end)
end)

test("Select all and bulk downloads act ONLY on the filtered series, after a confirmation with totals", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        plugin.settings:set("cache_covers", false)
        local queued
        plugin.queue.enqueueMultipleSeries = function(_, list)
            queued = list
            return { added = 0, already_queued = 0, series_failed = 0, errors = {} }
        end
        local nav = require("ui/browser").showSeriesView(plugin, { title = "Todas las series", series = manySeries(60) })
        nav:setFilter("pokémon")

        nav:onMenuButton()
        env.press(env.top(), "Descargar todo lo que está sin leer (160)") -- 20 series x (7 unread + 1 in progress)
        local box = env.top()
        assertEq(box.class, "ConfirmBox")
        assertTrue(box.text:find("Series: 20", 1, true) and box.text:find("Capítulos: 160", 1, true)
            and box.text:find("Espacio libre: ", 1, true), box.text)
        assertEq(queued, nil, "nothing is queued before the answer")
        box.ok_callback()
        env.pump(1)
        assertEq(#queued, 20)
        for _, s in ipairs(queued) do assertTrue(s.title:find("Pok", 1, true) == 1, s.title) end

        nav:onMenuButton()
        env.press(env.top(), "Seleccionar series")
        nav:onMenuButton()
        env.press(env.top(), "Seleccionar todo (20)")
        local n = 0
        for _ in pairs(nav:top().selected_ids) do n = n + 1 end
        assertEq(n, 20)
    end)
end)

test("Chapters: the text filter limits what is selected and downloaded", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        plugin.settings:set("cache_covers", false)
        plugin.isConnected = function() return false end -- no folder cover request
        local books = {}
        for i = 1, 30 do
            books[i] = { id = "bk-" .. i, seriesId = "s1", seriesTitle = "Serie", number = tostring(i), sort = i,
                title = i <= 5 and "Arco final" or "Principio", pagesCount = 20, sizeBytes = 1024, page = 0 }
        end
        local queued
        plugin.queue.enqueueBooks = function(_, list) queued = list; return { added = #list, already_queued = 0 } end
        plugin.startQueueRunner = function() end
        local nav = require("ui/chapter_picker").showBooks(plugin, { title = "Serie", books = books, series = { id = "s1", title = "Serie" } })
        nav:setFilter("final")
        assertEq(#nav.menu.item_table, 5)
        nav:onMenuButton()
        env.press(env.top(), "Descargar todo (5)")
        assertEq(#queued, 5)
        nav:onMenuButton()
        env.press(env.top(), "Seleccionar capítulos")
        nav:onMenuButton()
        env.press(env.top(), "Seleccionar todo (5)")
        nav:onMenuButton()
        env.press(env.top(), "Descargar (5)")
        assertEq(#queued, 5)
        assertEq(nav.menu.selected_ids, nil)
        assertEq(#nav.menu.item_table, 5, "the filter is still on")
    end)
end)

addSeries("ser-stream", "Blame")
for n = 1, 2 do addChapter("b-stream-" .. n, "ser-stream", n, { plain = true, pagesCount = 6 }) end

local function progressWrites() return mockStats().progress_writes or {} end

test("Online reader: opening never writes progress; real page turns are sent once, after a pause", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local book = booksOf("ser-stream")[1]
        plugin.cache:recordBooks(booksOf("ser-stream"), true)
        mock("clear_log")

        plugin:openStreamReader(book)
        local reader = env.top()
        assertEq(reader.total_pages, 6)
        assertEq(#env.stack, 1, "the loading popup is gone")
        env.pump(10)
        reader:closeReader()
        assertEq(#progressWrites(), 0, "opening and closing must not touch the server")

        plugin:openStreamReader(book)
        reader = env.top()
        for _ = 1, 3 do reader:nextPage(); env.pump(0.5) end
        assertEq(#progressWrites(), 0, "still turning pages")
        env.pump(5)
        local writes = progressWrites()
        assertEq(#writes, 1, "one write for three quick page turns")
        assertEq(writes[1].page, 4)
        assertEq(writes[1].completed, false)
        reader:nextPage()
        reader:closeReader()
        env.pump(10)
        writes = progressWrites()
        assertEq(#writes, 2, "closing sends the last page once")
        assertEq(writes[2].page, 5)

        for _, image in ipairs(env.images) do
            assertEq(image.file_do_cache, false, "page images must stay out of the shared RAM cache")
        end
    end)
end)

test("Online reader: finishing marks the chapter as read and nothing downgrades it afterwards", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        plugin.cache:recordBooks(booksOf("ser-stream"), true)
        local book = booksOf("ser-stream")[1]
        mock("clear_log")
        plugin:openStreamReader(book, { page = 5 })
        local reader = env.top()
        reader:nextPage()
        env.pump(5)
        local writes = progressWrites()
        assertEq(#writes, 1)
        assertEq(writes[1].page, 6)
        assertEq(writes[1].completed, true)
        reader:prevPage()
        env.pump(5)
        reader:closeReader()
        assertEq(#progressWrites(), 1, "leafing back must not undo `completed`")

        -- Read before, opened again from a fresh list.
        plugin:openStreamReader(booksOf("ser-stream")[1])
        reader = env.top()
        assertEq(reader.current_page, 1)
        reader:nextPage()
        env.pump(5)
        reader:closeReader()
        assertEq(#progressWrites(), 1)
    end)
end)

test("Online reader: if the first page fails there is no blank screen but Reintentar / Descargar / Cerrar", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local book = booksOf("ser-stream")[2]
        mock("fail", { match = "/b-stream-2/pages/1", code = 500, times = 4 })
        plugin:openStreamReader(book)
        assertEq(#env.stack, 1)
        local dialog = env.top()
        assertEq(dialog.class, "ButtonDialog")
        assertTrue(dialog.title:find("El servidor ha fallado", 1, true) ~= nil, dialog.title)
        env.button(dialog, "Descargar")
        env.button(dialog, "Cerrar")
        env.press(dialog, "Reintentar")
        assertEq(env.top().total_pages, 6, "the retry opens the reader")
    end)
end)

test("Queue screen: readable rows, Spanish states, summary line and working buttons", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local queue = plugin.queue
        local QueueDialog = require("ui/queue_dialog")
        local item = { series_title = "One Piece", number = "12", status = "failed", error = "HTTP 503" }
        assertEq(QueueDialog.itemTitle(item), "Cap. 12 — One Piece")
        assertEq(QueueDialog.itemStatus(item), "El servidor ha fallado (error 503). Prueba dentro de un rato.")
        assertEq(QueueDialog.summary(queue), "La cola está vacía")
        assertEq(QueueDialog.summary{
            running = true,
            live_metrics = { current_index = 2, total_items = 14, speed_text = "4,1 MB/s" },
            getStats = function() return { total = 14, active = 13 } end,
        }, "Descargando 2 de 14 · 4,1 MB/s")

        local books = booksOf("ser-quiet")
        queue:enqueueBooks(books, books)
        plugin:showQueueDialog()
        local nav = plugin.navigator
        assertEq(#nav.menu.item_table, 3)
        local function control(text)
            for _, b in ipairs(env.find(nav.title_bar, function(w) return w.class == "button" end)) do
                if b.text:find(text, 1, true) == 1 then return b end
            end
            error("no control " .. text)
        end
        assertEq(control("Reintentar fallidos").enabled, false)
        assertEq(control("Limpiar completados").enabled, false)
        assertEq(control("Cancelar todo").enabled, true)
        control("Empezar").callback()
        env.pump(0.15)
        assertEq(queue:getStats().done, 1)
        control("Pausar").callback()
        env.pump(5)
        assertEq(queue:getStats().done, 1, "paused between chapters")
        assertTrue(nav.title_bar.subtitle:find("En pausa", 1, true) == 1, nav.title_bar.subtitle)
        control("Reanudar").callback()
        env.pump(5)
        assertEq(queue:getStats().done, 3)
        control("Limpiar completados").callback()
        assertEq(#nav.menu.item_table, 0)
    end)
end)

test("Hub: the queue tile is up to date once a download (popup or background) is over", function()
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local books = booksOf("ser-quiet")
        for i, opts in ipairs({ {}, { background = true } }) do
            plugin:showBrowser()
            plugin.queue:enqueueBooks({ books[i] }, books)
            plugin:startQueueRunner(nil, opts)
            plugin.hub:refresh() -- something redraws the hub while the queue is busy
            env.pump(5)
            local tiles = env.find(plugin.hub, function(w) return w.text == "Cola de descargas (0)" end)
            assertEq(#tiles, 1)
            assertEq(#env.find(plugin.hub, function(w) return w.text == "Descargando" end), 0, "still says it is downloading")
        end
        assertEq(plugin.queue:getStats().done, 2)
    end)
end)

test("Fresh install: no download_dir and no home_dir -> <Device.home_dir>/Manga, downloads work at once", function()
    withKoreader(function(env)
        local saved = G_reader_settings
        local home_dir
        G_reader_settings = { readSetting = function(_, k) if k == "home_dir" then return home_dir end end }
        local ok, err = pcall(function()
            local Device = require("device")
            local plugin = env.newPlugin()
            plugin.settings:set("download_dir", "")

            Device.home_dir = env.home .. "/onboard/"
            os.execute("mkdir -p " .. shellQuote(env.home .. "/onboard"))
            assertEq(plugin.settings:getEffectiveDownloadDir(), env.home .. "/onboard/Manga")
            local space_ok, _, space_err = plugin.queue:checkStorageSpace()
            assertTrue(space_ok, "the folder does not have to exist yet: " .. tostring(space_err))
            local books = booksOf("ser-quiet")
            plugin.queue:enqueueBooks({ books[1] }, books)
            plugin:startQueueRunner()
            env.pump(5)
            assertEq(plugin.queue:getStats().done, 1, "first download of a new install")
            assertEq(plugin.cache:getLocalPath(books[1].id):find(env.home .. "/onboard/Manga/", 1, true), 1)

            home_dir = env.home .. "/chosen"
            assertEq(plugin.settings:getEffectiveDownloadDir(), home_dir, "KOReader's home folder goes first")
            plugin.settings:set("download_dir", env.home .. "/dl")
            assertEq(plugin.settings:getEffectiveDownloadDir(), env.home .. "/dl", "and the plugin's own before it")

            -- Nowhere at all: say that, not something about the free space.
            home_dir, Device.home_dir = "", nil
            plugin.settings:set("download_dir", "")
            assertEq(plugin.settings:getEffectiveDownloadDir(), nil)
            plugin:startQueueRunner()
            local text = env.top().text
            assertEq(text, "Carpeta de descargas sin configurar. Elígela en Ajustes.")
        end)
        G_reader_settings = saved
        assertTrue(ok, err)
    end)
end)

test("Downloading ahead is opt-in, and an automatic \"2\" from older versions is turned off once", function()
    assertEq(Settings.DEFAULTS.auto_prefetch_next, 0)
    local data = { auto_prefetch_next = 2 }
    local store = {
        readSetting = function(_, k) return data[k] end,
        saveSetting = function(_, k, v) data[k] = v end,
        flush = function() end,
    }
    local s = Settings.open{ store = store }
    assertEq(s:get("auto_prefetch_next"), 0, "it was never a choice")
    s:set("auto_prefetch_next", 2)
    s:save()
    assertEq(Settings.open{ store = store }:get("auto_prefetch_next"), 2, "now it is")
    data = { auto_prefetch_next = 5 }
    assertEq(Settings.open{ store = store }:get("auto_prefetch_next"), 5, "never a default")
end)

test("prefetchNextChapters: count = 2 queues the next two chapters, skipping read and downloaded ones", function()
    local queued
    local function prefetch(states, count, series_known)
        local store = CacheStore.open{ path = TEST_TMP .. "/prefetch_cache.lua" }
        store:clearMetadata()
        local books = {}
        for i, st in ipairs(states) do
            books[i] = { id = "p" .. i, seriesId = series_known ~= false and "ps" or nil, title = "x", number = tostring(i), sort = i,
                completed = st == "read" }
        end
        store:recordBooks(books, true)
        for i, st in ipairs(states) do
            if st == "local" then store:setLocalPath("p" .. i, TEST_TMP .. "/p" .. i .. ".cbz") end
            if books[i + 1] then store:recordNext("p" .. i, books[i + 1]) end
        end
        queued = {}
        local bridge = ReaderBridge.new{ cache = store, settings = settings, queue = {
            enqueueBooks = function(_, list)
                for _, b in ipairs(list) do queued[#queued + 1] = b.id end
                return { added = #list }
            end,
        } }
        bridge:prefetchNextChapters("p1", count, false)
        return table.concat(queued, ",")
    end
    os.execute("touch " .. shellQuote(TEST_TMP .. "/p2.cbz"))
    assertEq(prefetch({ "", "", "", "" }, 2), "p2,p3")
    assertEq(prefetch({ "", "read", "", "" }, 2), "p3", "read chapters are not downloaded again")
    assertEq(prefetch({ "", "local", "", "" }, 2), "p3", "nor those on the device")
    assertEq(prefetch({ "", "read", "read", "" }, 2), "", "not through the /next links either")
    assertEq(prefetch({ "", "read", "", "" }, 2, false), "p3", "chapters without a series")
    assertEq(prefetch({ "", "", "" }, 0), "", "off")
end)

-- The reader's instance of the plugin, with a chapter open.
local function openInReader(env, file)
    local plugin = env.Plugin:new{ ui = {
        menu = { registerToMainMenu = function() end },
        document = { file = file, getPageCount = function() return 20 end },
    } }
    plugin:onReaderReady()
    return plugin
end

test("Opening a chapter downloads nothing by default; asked to, it downloads ahead", function()
    withKoreader(function(env)
        local books = booksOf("ser-quiet")
        for _, case in ipairs({ { files = 0 }, { ahead = 2, files = 2 } }) do
            local fm = env.newPlugin()
            fm.settings:set("auto_prefetch_next", case.ahead or Settings.DEFAULTS.auto_prefetch_next)
            fm.settings:save()
            fm.cache:recordBooks(books, true)
            local file = env.home .. "/dl/open.cbz"
            os.execute("touch " .. shellQuote(file))
            fm.cache:setLocalPath(books[1].id, file)
            mock("clear_log")
            local reader = openInReader(env, file)
            assertEq(reader.current_book_id, books[1].id)
            env.pump(10)
            assertEq(countRequests(mockStats(), "/file"), case.files, "chapters downloaded")
            reader:onCloseDocument()
            reader:onCloseWidget()
        end
    end)
end)

test("Closing a book opened from Komga leads back to the hub; any other book does not", function()
    withKoreader(function(env)
        local books = booksOf("ser-quiet")
        local a, b, other = env.home .. "/dl/a.cbz", env.home .. "/dl/b.cbz", env.home .. "/dl/other.epub"
        os.execute("touch " .. shellQuote(a) .. " " .. shellQuote(b) .. " " .. shellQuote(other))
        local function fileManager()
            local plugin = env.newPlugin()
            env.pump(0.1)
            return plugin
        end
        local function closeReader(reader)
            reader:onCloseDocument()
            reader:onCloseWidget()
        end

        local fm = fileManager()
        assertEq(fm.hub, nil, "a normal start does not open Komga")
        fm.cache:recordBooks(books, true)
        fm.cache:setLocalPath(books[1].id, a)
        fm.cache:setLocalPath(books[2].id, b)

        fm:showBrowser()
        fm:openBookFile(a)
        assertEq(#env.stack, 0, "no Komga screen over the book")
        fm:onCloseWidget()
        local reader = openInReader(env, a)
        reader:openBookFile(b) -- on to the next chapter
        closeReader(reader)
        closeReader(openInReader(env, b))
        fm = fileManager()
        assertTrue(fm.hub and env.isShown(fm.hub), "back in Komga after two chapters")
        fm:onCloseWidget()
        assertEq(#env.stack, 0, "the hub never outlives its file manager")
        assertEq(fileManager().hub, nil, "only once")

        -- Another book was opened meanwhile.
        fm:openBookFile(a)
        reader = openInReader(env, a)
        closeReader(reader)
        closeReader(openInReader(env, other))
        assertEq(fileManager().hub, nil, "that book was not opened from Komga")

        -- A chapter opened from the file manager, and the next one from its last page.
        reader = openInReader(env, a)
        reader:openBookFile(b)
        closeReader(reader)
        closeReader(openInReader(env, b))
        assertEq(fileManager().hub, nil, "Komga was never on screen")
    end)
end)

test("Download popup: four lines that fit, whatever the chapter is called", function()
    withKoreader(function(env)
        local text = env.Plugin.downloadPopupText({ number = "1024.5", series_title = ("Ñandú "):rep(20) },
            { current_index = 118, total_items = 240, item_bytes = 50, item_total = 100, speed_text = "10,5 MB/s" })
        local lines = 0
        for line in text:gmatch("[^\n]+") do
            lines = lines + 1
            local _, chars = line:gsub("[^\128-\191]", "")
            assertTrue(chars <= 32, "wraps on a Clara Colour: " .. line)
        end
        assertEq(lines, 4)
    end)
end)

--------------------------------------------------------------------------------
-- 11. Covers, cache and sync rules
--------------------------------------------------------------------------------
print("\n[11] Covers, Cache & Sync Rules")

test("Covers load on every page (1 -> 2 -> 3 -> back to 1 from disk), in the grid and in the list", function()
    local series = {}
    for i = 1, 20 do
        local id = string.format("ser-mp-%02d", i)
        addSeries(id, string.format("Manga Series %02d", i))
        series[i] = { id = id, title = "Manga Series " .. i, booksCount = 5, lastModified = "2026-03-02T10:00:00Z" }
    end
    for _, mode in ipairs({ { view = "grid", per_page = 9 }, { view = "list", per_page = 6 } }) do
        withKoreader(function(env)
            local plugin = env.newPlugin()
            plugin.settings:set("view_mode", mode.view)
            plugin.settings:set("grid_rows", 3)
            mock("clear_log")
            local nav = require("ui/browser").showSeriesView(plugin, { title = "Series", series = series })
            local per_page = nav.menu.perpage * nav.menu.columns
            assertEq(per_page, mode.per_page, mode.view)
            assertEq(nav.menu:getPageNumber(per_page + 1), 2)
            local pages = math.ceil(#series / per_page)
            for page = 1, pages do
                if page > 1 then nav.menu:onGotoPage(page) end
                env.pump(3)
                local last = math.min(#series, page * per_page)
                for i = (page - 1) * per_page + 1, last do
                    local path = nav.menu.item_table[i].cover_path
                    assertTrue(path ~= nil and fileExists(path), mode.view .. ": no cover for item " .. i)
                end
                assertEq(countRequests(mockStats(), "thumbnail"), last, "only the covers of visited pages are fetched")
            end
            nav.menu:onGotoPage(1)
            env.pump(3)
            assertEq(countRequests(mockStats(), "thumbnail"), #series, "going back uses the covers on disk")
        end)
    end
end)

test("Covers: one per UI tick, retried after a passing failure, never after a 404", function()
    addSeries("ser-cov-1", "Alfa")
    addSeries("ser-cov-2", "Beta")
    withKoreader(function(env)
        local plugin = env.newPlugin()
        local list = {
            { id = "ser-cov-1", title = "Alfa", booksCount = 1, lastModified = "2026-03-02T10:00:00Z" },
            { id = "ser-cov-2", title = "Beta", booksCount = 1, lastModified = "2026-03-02T10:00:00Z" },
            { id = "ser-cov-missing", title = "Gamma", booksCount = 1, lastModified = "2026-03-02T10:00:00Z" },
        }
        mock("clear_log")
        mock("fail", { match = "/ser-cov-1/thumbnail", code = 500, times = 1 })
        local nav = require("ui/browser").showSeriesView(plugin, { title = "Series", series = list })
        local entries = nav.menu.item_table
        assertEq(countRequests(mockStats(), "thumbnail"), 0, "the page is drawn before asking for covers")
        for n = 1, 3 do
            assertEq(env.pump(1, 1), 1)
            assertEq(countRequests(mockStats(), "thumbnail"), n, "one cover per tick")
        end
        assertEq(entries[1].cover_path, nil)
        assertTrue(entries[2].cover_path ~= nil)

        nav:refresh() -- same visit: nobody is asked twice
        env.pump(2)
        assertEq(countRequests(mockStats(), "thumbnail"), 3)

        nav:push{ title = "Otra", entries = function() return {} end }
        nav:back()
        env.pump(2)
        local st = mockStats()
        assertEq(countRequests(st, "ser%-cov%-1/thumbnail"), 2, "a 500 is retried on the next visit")
        assertEq(countRequests(st, "ser%-cov%-2/thumbnail"), 1, "a cached cover is not asked for again")
        assertEq(countRequests(st, "ser%-cov%-missing/thumbnail"), 1, "a 404 is final")
        assertTrue(nav.menu.item_table[1].cover_path ~= nil)

        -- A new date on the server means a new cover.
        list[2].lastModified = "2026-04-01T00:00:00Z"
        nav:refresh()
        env.pump(2)
        assertEq(countRequests(mockStats(), "ser%-cov%-2/thumbnail"), 2)
    end)
end)

test("CacheStore.shared() is one single object for every plugin instance", function()
    withKoreader(function(env)
        local a, b = env.newPlugin(), env.newPlugin()
        assertTrue(a.cache == b.cache, "file manager and reader must share the cache")
        assertTrue(a.queue == b.queue)
        assertTrue(a.cover_cache == b.cover_cache)
    end)
end)

test("An older position on the server never overwrites newer reading on this device", function()
    local store = CacheStore.open{ path = TEST_TMP .. "/older_cache.lua" }
    local remote = { page = 3, completed = false, readDate = "2026-01-02T12:00:00Z" }
    local fake = { getReadProgress = function() return remote end }
    local engine = SyncEngine.new{ client = fake, cache = store, settings = settings, is_online_fn = function() return true end }
    local newer = CacheStore.parseTimestamp("2026-01-05T12:00:00Z")
    store:recordBook{ id = "b1", seriesId = "s", title = "x", pagesCount = 30 }
    store:updateBookProgress("b1", 20, false, newer)

    local res = engine:pullProgress("b1", 20)
    assertEq(res.action, "noop")
    assertTrue(res.local_newer)
    assertEq(store:getBook("b1").page, 20)

    -- The same rule when the list of chapters is refreshed.
    store:recordBook{ id = "b1", seriesId = "s", title = "x", pagesCount = 30, page = 3, inProgress = true,
        readDate = "2026-01-02T12:00:00Z" }
    assertEq(store:getBook("b1").page, 20)

    remote = { page = 25, completed = false, readDate = "2026-01-09T12:00:00Z" }
    res = engine:pullProgress("b1", 20)
    assertEq(res.action, "prompt")
    assertEq(store:getBook("b1").page, 25)
end)

test("\"There is no next chapter\" is remembered for a while, then asked again", function()
    local store = CacheStore.open{ path = TEST_TMP .. "/nonext_cache.lua" }
    local asked = 0
    local bridge = ReaderBridge.new{ cache = store, settings = settings, client = {
        getNextBook = function() asked = asked + 1; return nil, "HTTP 404", 404 end,
    } }
    store:recordBook{ id = "last", seriesId = "s", title = "x", sort = 9 }
    assertEq(bridge:resolveNextBook("last", true), nil)
    assertEq(bridge:resolveNextBook("last", true), nil)
    assertEq(asked, 1, "the answer is remembered")
    store:getBook("last").next_checked = os.time() - ReaderBridge.NO_NEXT_TTL - 1
    bridge:resolveNextBook("last", true)
    assertEq(asked, 2, "asked again once it is old")
end)

test("Settings: the old 3x3 default becomes 3x2 once; a later choice of 3 rows is kept", function()
    local data = { grid_rows = 3, grid_columns = 3 }
    local store = {
        readSetting = function(_, k) return data[k] end,
        saveSetting = function(_, k, v) data[k] = v end,
        flush = function() end,
    }
    local s = Settings.open{ store = store }
    assertEq(s:get("grid_rows"), 2)
    s:save()
    s:set("grid_rows", 3)
    s:save()
    assertEq(Settings.open{ store = store }:get("grid_rows"), 3)
end)

test("Lists give up quickly (1 retry) while files keep every attempt; errors read as plain Spanish", function()
    local calls = 0
    local c = KomgaClient.new{ base_url = "http://10.0.0.1", api_key = "k", sleep_fn = function() end,
        transport = function() calls = calls + 1; return nil, "connection refused", "connection refused" end }
    c:getLibraries()
    assertEq(calls, 2)
    calls = 0
    c:downloadFile("x", TEST_TMP .. "/x.part")
    assertEq(calls, 4)
    calls = 0
    c:quick():getLibraries()
    assertEq(calls, 1)

    local Messages = require("common/messages")
    L10n.setLanguage("es")
    assertEq(Messages.error("connection refused"), "El servidor no acepta conexiones. ¿Está Komga en marcha?")
    assertEq(Messages.error("HTTP 401"), "La clave API no es válida.")
    assertEq(Messages.error("weird internal thing at foo.lua:12"), "Algo ha fallado.")
    L10n.setLanguage(nil)
end)

--------------------------------------------------------------------------------
-- Summary & Exit
--------------------------------------------------------------------------------
cleanup()

print(string.format("\n========================================"))
print(string.format("Komga Test Suite: %d passed, %d failed", passed, failed))
print(string.format("========================================"))

if failed > 0 then
    os.exit(1)
end
os.exit(0)
