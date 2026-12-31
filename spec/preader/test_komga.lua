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
        "ui/browser", "ui/chapter_picker", "ui/grid_menu", "ui/list_menu",
        "ui/queue_dialog", "ui/settings_menu", "ui/stream_reader",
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
    assertEq(h1.badge, "p.25/40")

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
    assertEq(h2.badge, "Offline Ready")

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
    assertEq(L10n.t("Komga Manga Hub"), "Centro Manga Komga")
    assertEq(L10n.t("Read Lists"), "Listas de lectura")
    assertEq(L10n.t("⚡ Stream Now (No Download)"), "⚡ Leer en streaming (sin descargar)")
    assertEq(L10n.t("Sync Subscriptions (Download New Chapters)"), "Sincronizar suscripciones (descargar nuevos capítulos)")
    assertEq(L10n.t("Server & Security"), "Servidor y seguridad")

    -- Verify Continue Reading Hero localizes into Spanish automatically!
    local es_hero = ReaderBridge.formatContinueReadingHero({
        mode = "resume",
        book = { number = "2", page = 12, pagesCount = 40, seriesTitle = "Berserk" },
        is_downloaded = true,
    })
    assertEq(es_hero.title, "Seguir leyendo: Berserk #2")

    -- Short code "es" also matches
    L10n.setLanguage("es")
    assertTrue(L10n.isSpanish())
    assertEq(L10n.t("Download Queue"), "Cola de descargas")

    -- Non-Spanish falls back cleanly to English
    L10n.setLanguage("en")
    assertFalse(L10n.isSpanish())
    assertEq(L10n.t("Komga Manga Hub"), "Komga Manga Hub")
    assertEq(L10n.t("Read Lists"), "Read Lists")

    L10n.setLanguage(nil)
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

test("Kobo Wi-Fi Lifecycle: KomgaPlugin:runOnline delegates to NetworkMgr:runWhenOnline & DNS error hint localizes", function()
    -- 1. DNS transport error hint (EN & ES) + secret redaction
    L10n.setLanguage("en")
    local en_dns = KomgaClient.formatTransportError("host or service not provided, or not known (key=secret9999)", { "secret9999" })
    assertTrue(en_dns:find("Check Kobo Wi-Fi connection and server URL", 1, true) ~= nil, "Missing EN Wi-Fi hint: " .. en_dns)
    assertFalse(en_dns:find("secret9999", 1, true), "Secret leaked in DNS error")

    L10n.setLanguage("es")
    local es_dns = KomgaClient.formatTransportError("host not found", {})
    assertTrue(es_dns:find("Comprueba la conexión Wi-Fi del Kobo y la URL del servidor", 1, true) ~= nil, "Missing ES Wi-Fi hint: " .. es_dns)

    local non_dns = KomgaClient.formatTransportError("connection refused", {})
    assertFalse(non_dns:find("Wi-Fi", 1, true), "Non-DNS error should not append Wi-Fi hint")
    L10n.setLanguage(nil)

    -- 2. Verify KomgaPlugin:runOnline wakes Kobo Wi-Fi via NetworkMgr:runWhenOnline when offline
    local nm_online = false
    local queued_cb = nil
    local run_when_online_calls = 0
    local fake_nm = {
        isOnline = function() return nm_online end,
        runWhenOnline = function(_, cb)
            run_when_online_calls = run_when_online_calls + 1
            queued_cb = cb
        end,
    }
    local saved_preload = {}
    local saved_loaded = {}
    local stub_mods = {
        ["ui/widget/confirmbox"] = {},
        ["ui/event"] = { new = function(_, ...) return { ... } end },
        ["ui/widget/infomessage"] = { new = function(_, t) return t end },
        ["ui/network/manager"] = fake_nm,
        ["ui/trapper"] = {},
        ["ui/uimanager"] = { scheduleIn = function() end, show = function() end },
        ["ui/widget/container/widgetcontainer"] = {
            extend = function(cls, o) o = o or {}; o.__index = o; return setmetatable(o, { __index = cls }) end,
        },
        ["logger"] = { info = function() end, warn = function() end, dbg = function() end, err = function() end },
        ["ffi/util"] = { template = function(s) return s end },
        ["gettext"] = function(s) return s end,
        ["device"] = { screen = nil },
        ["ui/widget/buttondialog"] = {},
        ["ui/widget/inputdialog"] = {},
        ["ui/widget/multiinputdialog"] = {},
        ["ui/widget/pathchooser"] = {},
        ["ui/widget/spinwidget"] = {},
        ["ui/widget/menu"] = { extend = function(_, o) return o or {} end },
        ["ui/widget/textviewer"] = {},
        ["ffi/blitbuffer"] = {},
        ["ui/widget/container/centercontainer"] = {},
        ["ui/font"] = {},
        ["ui/widget/container/framecontainer"] = {},
        ["ui/geometry"] = {},
        ["ui/gesturerange"] = {},
        ["ui/widget/horizontalgroup"] = {},
        ["ui/widget/horizontalspan"] = {},
        ["ui/widget/imagewidget"] = {},
        ["ui/widget/container/inputcontainer"] = { extend = function(_, o) return o or {} end },
        ["ui/widget/linewidget"] = {},
        ["ui/widget/textboxwidget"] = {},
        ["ui/widget/textwidget"] = {},
        ["ui/widget/verticalgroup"] = {},
        ["ui/widget/verticalspan"] = {},
    }
    for k, v in pairs(stub_mods) do
        saved_preload[k] = package.preload[k]
        saved_loaded[k] = package.loaded[k]
        package.loaded[k] = nil
        package.preload[k] = function() return v end
    end

    local KomgaPlugin = assert(dofile(plugin_root .. "/main.lua"))

    for k in pairs(stub_mods) do
        package.preload[k] = saved_preload[k]
        package.loaded[k] = saved_loaded[k]
    end

    local ran = 0
    -- Offline -> must queue via NetworkMgr:runWhenOnline, NOT run immediately!
    nm_online = false
    KomgaPlugin:runOnline(function() ran = ran + 1 end)
    assertEq(run_when_online_calls, 1, "Offline runOnline must call NetworkMgr:runWhenOnline")
    assertEq(ran, 0, "Callback must wait until Wi-Fi comes online")
    assertTrue(type(queued_cb) == "function")
    queued_cb()
    assertEq(ran, 1)

    -- Online -> must run immediately without calling NetworkMgr:runWhenOnline!
    nm_online = true
    KomgaPlugin:runOnline(function() ran = ran + 1 end)
    assertEq(run_when_online_calls, 1, "Online runOnline must not call runWhenOnline")
    assertEq(ran, 2)
end)

test("KILLER UX v3.0.5: Multi-page cover loading (Page 1 -> Page 2 -> Page 3 -> Page 1 cache hit) in Grid & List menus", function()
    -- Seed 20 series on the live mock server (spans 3 pages in 3x3 Grid & 4 pages in 6-row List!)
    local mp_entries = {}
    for i = 1, 20 do
        local sid = string.format("ser-mp-%02d", i)
        local created, cerr = client:requestJson(BASE_URL .. "/__mock/add_series", {
            method = "POST",
            body = { id = sid, title = string.format("Manga Series %02d", i) },
            no_retry = true,
        })
        assertTrue(created and created.id == sid, "Failed to seed " .. sid .. ": " .. tostring(cerr))
        mp_entries[i] = {
            text = created.metadata.title,
            subtitle = "5 ch",
            cover_type = "series",
            cover_id = sid,
            last_modified = created.lastModified,
        }
    end

    local mp_cc = CoverCache.new{ covers_dir = TEST_TMP .. "/mp_covers", max_files = 100, max_bytes = 5 * 1024 * 1024 }
    local page_handler = function(missing, _s, _e, attempted)
        local r = mp_cc:fetchMissingForEntries(client, missing, { attempted = attempted })
        return r.fetched
    end

    -- Minimal KOReader UI widget stubs to run real KomgaGridMenu & KomgaListMenu updateItems()!
    local scheduled = {}
    local saved_preload, saved_loaded = {}, {}
    local mkSimpleWidget = function()
        local W = {}
        W.__index = W
        function W:extend(o) o = o or {}; o.__index = o; return setmetatable(o, { __index = self }) end
        function W:new(o)
            o = setmetatable(o or {}, { __index = self })
            if o.init then o:init() end
            return o
        end
        function W:getSize() return { w = 100, h = 40 } end
        function W:paintTo() end
        function W:clear() for i = #self, 1, -1 do self[i] = nil end end
        function W:resetLayout() end
        return W
    end
    local MenuBase = mkSimpleWidget()
    function MenuBase:updatePageInfo() end
    function MenuBase:onCloseWidget() end

    local ui_stubs = {
        ["ffi/blitbuffer"] = { COLOR_WHITE = 1, COLOR_BLACK = 0, COLOR_GRAY = 2, COLOR_GRAY_9 = 3, COLOR_GRAY_3 = 4, COLOR_LIGHT_GRAY = 5 },
        ["ui/widget/container/centercontainer"] = mkSimpleWidget(),
        ["device"] = { screen = { getWidth = function() return 1072 end, getHeight = function() return 1448 end, scaleBySize = function(_, n) return n end } },
        ["ui/font"] = { getFace = function() return {} end },
        ["ui/widget/container/framecontainer"] = mkSimpleWidget(),
        ["ui/geometry"] = { new = function(_, o) o = o or {}; o.copy = function(s) return s end; o.combine = function(s) return s end; return o end },
        ["ui/gesturerange"] = mkSimpleWidget(),
        ["ui/widget/horizontalgroup"] = mkSimpleWidget(),
        ["ui/widget/horizontalspan"] = mkSimpleWidget(),
        ["ui/widget/imagewidget"] = mkSimpleWidget(),
        ["ui/widget/container/inputcontainer"] = mkSimpleWidget(),
        ["ui/widget/linewidget"] = mkSimpleWidget(),
        ["ui/widget/menu"] = MenuBase,
        ["ui/widget/textboxwidget"] = mkSimpleWidget(),
        ["ui/widget/textwidget"] = mkSimpleWidget(),
        ["ui/uimanager"] = {
            setDirty = function() end,
            scheduleIn = function(_, _delay, fn) scheduled[#scheduled + 1] = fn end,
            unschedule = function(_, fn)
                for idx = #scheduled, 1, -1 do
                    if scheduled[idx] == fn then table.remove(scheduled, idx) end
                end
            end,
        },
        ["ui/widget/verticalgroup"] = mkSimpleWidget(),
        ["ui/widget/verticalspan"] = mkSimpleWidget(),
    }
    for k, v in pairs(ui_stubs) do
        saved_preload[k] = package.preload[k]
        saved_loaded[k] = package.loaded[k]
        package.loaded[k] = nil
        package.preload[k] = function() return v end
    end
    package.loaded["ui/grid_menu"] = nil
    package.loaded["ui/list_menu"] = nil
    local KomgaGridMenu = require("ui/grid_menu")
    local KomgaListMenu = require("ui/list_menu")

    local function drainScheduled()
        while #scheduled > 0 do
            local fn = table.remove(scheduled, 1)
            fn()
        end
    end

    local grid = KomgaGridMenu:new{
        columns = 3,
        grid_rows = 3,
        page = 1,
        item_table = mp_entries,
        inner_dimen = { w = 1072, h = 1300 },
        item_group = mkSimpleWidget():new{},
        cover_cache = mp_cc,
        on_page_changed = page_handler,
    }

    -- Page 1 (items 1..9)
    grid:updateItems()
    drainScheduled()
    for i = 1, 9 do
        assertTrue(mp_entries[i].cover_path ~= nil and fileExists(mp_entries[i].cover_path),
            "Page 1 item " .. i .. " cover must be cached on disk")
    end
    assertEq(mp_entries[10].cover_path, nil, "Page 2 item 10 should not be fetched while still on Page 1")

    -- Turn to Page 2 (items 10..18)
    grid.page = 2
    grid:updateItems()
    drainScheduled()
    for i = 10, 18 do
        assertTrue(mp_entries[i].cover_path ~= nil and fileExists(mp_entries[i].cover_path),
            "Page 2 item " .. i .. " cover must be fetched & cached on disk!")
    end
    assertEq(mp_entries[19].cover_path, nil, "Page 3 item 19 should not be fetched while on Page 2")

    -- Turn to Page 3 (items 19..20)
    grid.page = 3
    grid:updateItems()
    drainScheduled()
    for i = 19, 20 do
        assertTrue(mp_entries[i].cover_path ~= nil and fileExists(mp_entries[i].cover_path),
            "Page 3 item " .. i .. " cover must be fetched & cached on disk!")
    end
    assertEq(grid:getPageNumber(10), 2, "getPageNumber(10) in 3x3 grid must be page 2")
    assertEq(grid:getPageNumber(19), 3, "getPageNumber(19) in 3x3 grid must be page 3")

    -- Flip BACK to Page 1 -> MUST hit disk cache with ZERO additional HTTP thumbnail requests!
    grid.page = 1
    grid:updateItems()
    drainScheduled()
    local st_after = client:requestJson(BASE_URL .. "/__mock/stats", { no_retry = true })
    for i = 1, 20 do
        local key = string.format("series_ser-mp-%02d", i)
        assertEq(st_after.thumbnail_request_counts[key], 1,
            "Cover " .. key .. " must be fetched exactly once (no re-fetch on flip-back)")
    end
    grid:onCloseWidget()

    -- Also verify KomgaListMenu fetches covers on Page 2 (items 7..12) using a fresh CoverCache!
    local mp_cc_list = CoverCache.new{ covers_dir = TEST_TMP .. "/mp_covers_list", max_files = 100 }
    local list_entries = {}
    for i = 1, 14 do
        list_entries[i] = {
            text = string.format("List Manga %02d", i),
            subtitle = "5 ch",
            cover_type = "series",
            cover_id = string.format("ser-mp-%02d", i),
            last_modified = "2026-03-02T10:00:00Z",
        }
    end
    local list_menu = KomgaListMenu:new{
        list_rows = 6,
        page = 1,
        item_table = list_entries,
        inner_dimen = { w = 1072, h = 1300 },
        item_group = mkSimpleWidget():new{},
        cover_cache = mp_cc_list,
        on_page_changed = function(missing, _s, _e, attempted)
            local r = mp_cc_list:fetchMissingForEntries(client, missing, { attempted = attempted })
            return r.fetched
        end,
    }
    list_menu:updateItems()
    drainScheduled()
    assertTrue(list_entries[1].cover_path ~= nil and fileExists(list_entries[1].cover_path))
    assertEq(list_entries[7].cover_path, nil)
    list_menu.page = 2
    list_menu:updateItems()
    drainScheduled()
    for i = 7, 12 do
        assertTrue(list_entries[i].cover_path ~= nil and fileExists(list_entries[i].cover_path),
            "List Page 2 item " .. i .. " cover must be fetched!")
    end
    list_menu:onCloseWidget()

    -- Restore package state cleanly
    for k in pairs(ui_stubs) do
        package.preload[k] = saved_preload[k]
        package.loaded[k] = saved_loaded[k]
    end
    package.loaded["ui/grid_menu"] = nil
    package.loaded["ui/list_menu"] = nil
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
