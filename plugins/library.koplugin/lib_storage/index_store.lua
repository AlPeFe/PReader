-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Index Persistence (SQLite, or a line-delimited file without it)
-- The index used to be one `return { ... }` Lua chunk, which LuaJIT refuses to compile from about
-- 25,000 files on ("more than 65536 constants"). Neither format here is ever executed as code.

local PathUtil = require("lib_common/pathutil")

local ok_log, logger = pcall(require, "logger")

local IndexStore = {}

IndexStore.SCHEMA_VERSION = 2

-- Column order is the on-disk order of both formats: bump SCHEMA_VERSION when changing it.
local COLUMNS = {
    { "path", "TEXT" },
    { "filename", "TEXT" },
    { "ext", "TEXT" },
    { "size", "REAL" },
    { "mtime", "REAL" },
    { "root_dir", "TEXT" },
    { "folder_kind", "TEXT" },
    { "kind", "TEXT" },
    { "title", "TEXT" },
    { "author", "TEXT" },
    { "comicinfo", "TEXT" },
    { "meta_checked", "REAL" }, -- 1 once ComicInfo.xml / the EPUB package has been looked at
    { "percent_finished", "REAL" },
    { "status", "TEXT" },
    { "last_open", "REAL" },
    { "pages", "REAL" },
    { "sdr_mtime", "REAL" },
}
local COMICINFO_FIELDS = { "series", "volume", "number", "title", "writer", "year" }
local COMICINFO_NUMERIC = { volume = true, number = true, year = true }

local function warn(...)
    if ok_log and logger then logger.warn("VisualLibrary index:", ...) end
end
IndexStore.warn = warn

local function encodeComicInfo(ci)
    if type(ci) ~= "table" then return nil end
    local parts = {}
    for i, field in ipairs(COMICINFO_FIELDS) do
        parts[i] = ci[field] ~= nil and (tostring(ci[field]):gsub("%c", " ")) or ""
    end
    return table.concat(parts, "\31")
end

local function decodeComicInfo(str)
    if type(str) ~= "string" or str == "" then return nil end
    local ci, i = {}, 0
    for value in (str .. "\31"):gmatch("([^\31]*)\31") do
        i = i + 1
        local field = COMICINFO_FIELDS[i]
        if field and value ~= "" then
            ci[field] = COMICINFO_NUMERIC[field] and tonumber(value) or value
        end
    end
    return next(ci) and ci or nil
end

local function columnValue(rec, name)
    if name == "comicinfo" then return encodeComicInfo(rec.comicinfo) end
    return rec[name]
end

local function setColumn(rec, i, value)
    local name, sql_type = COLUMNS[i][1], COLUMNS[i][2]
    if value == nil then return end
    if name == "comicinfo" then
        rec.comicinfo = decodeComicInfo(value)
    elseif sql_type == "REAL" then
        rec[name] = tonumber(value)
    else
        rec[name] = value
    end
end

local function moveAside(path)
    os.remove(path .. ".bad")
    os.rename(path, path .. ".bad")
end

local function fileExists(path)
    local fh = io.open(path, "rb")
    if fh then fh:close() end
    return fh ~= nil
end

--------------------------------------------------------------------------------
-- SQLite
--------------------------------------------------------------------------------
local Sqlite = {}
Sqlite.__index = Sqlite

local function loadSqlite()
    local ok, SQ3 = pcall(require, "lua-ljsqlite3/init")
    return ok and SQ3 or nil
end

-- Run fn(conn) with a short-lived connection. Returns pcall-style results.
function Sqlite:_with(fn)
    local ok_open, conn = pcall(self.SQ3.open, self.path)
    if not ok_open then return false, conn end
    local ok, res = pcall(function()
        conn:set_busy_timeout(3000)
        local version = tonumber(conn:rowexec("PRAGMA user_version"))
        if version ~= IndexStore.SCHEMA_VERSION then
            local defs = {}
            for i, col in ipairs(COLUMNS) do
                defs[i] = col[1] .. " " .. col[2] .. (i == 1 and " PRIMARY KEY NOT NULL" or "")
            end
            conn:exec("DROP TABLE IF EXISTS files; DROP TABLE IF EXISTS meta;"
                .. "CREATE TABLE files (" .. table.concat(defs, ", ") .. ");"
                .. "CREATE TABLE meta (name TEXT PRIMARY KEY NOT NULL, value REAL);"
                .. "PRAGMA user_version = " .. IndexStore.SCHEMA_VERSION)
        end
        return fn(conn)
    end)
    pcall(conn.close, conn)
    return ok, res
end

local function columnNames()
    local names = {}
    for i, col in ipairs(COLUMNS) do names[i] = col[1] end
    return table.concat(names, ", ")
end

local function recordFromRow(row)
    local rec = {}
    for i = 1, #COLUMNS do setColumn(rec, i, row[i]) end
    return rec
end

function Sqlite:load()
    if not fileExists(self.path) then return nil end
    local ok, res = self:_with(function(conn)
        local files = {}
        local stmt = conn:prepare("SELECT " .. columnNames() .. " FROM files")
        local row = {}
        while stmt:step(row) do
            local rec = recordFromRow(row)
            files[rec.path] = rec
        end
        stmt:close()
        return {
            last_scan_at = tonumber(conn:rowexec("SELECT value FROM meta WHERE name = 'last_scan_at'")) or 0,
            files = files,
        }
    end)
    if ok then return res end
    warn("cannot read", self.path, res)
    moveAside(self.path)
    return nil, tostring(res)
end

function Sqlite:loadOne(path)
    if not fileExists(self.path) then return nil end
    local ok, res = self:_with(function(conn)
        local stmt = conn:prepare("SELECT " .. columnNames() .. " FROM files WHERE path = ?")
        stmt:bind1(1, path)
        local row = stmt:step({})
        local rec = row and recordFromRow(row) or nil
        stmt:close()
        return rec
    end)
    if ok then return res end
    warn("cannot read", self.path, res)
    return nil
end

-- changes: { full = bool, changed = { [path] = true }, deleted = { [path] = true } }
function Sqlite:save(data, changes)
    local ok, err = self:_with(function(conn)
        conn:exec("PRAGMA synchronous = NORMAL; BEGIN IMMEDIATE")
        local ok_tx, tx_err = pcall(function()
            if changes.full then conn:exec("DELETE FROM files") end
            local marks = {}
            for i = 1, #COLUMNS do marks[i] = "?" end
            local put = conn:prepare("INSERT OR REPLACE INTO files (" .. columnNames()
                .. ") VALUES (" .. table.concat(marks, ",") .. ")")
            for path in pairs(changes.full and data.files or changes.changed) do
                local rec = data.files[path]
                if rec then
                    for i, col in ipairs(COLUMNS) do put:bind1(i, columnValue(rec, col[1])) end
                    put:step()
                    put:clearbind():reset()
                end
            end
            put:close()
            if not changes.full then
                local del = conn:prepare("DELETE FROM files WHERE path = ?")
                for path in pairs(changes.deleted) do
                    del:bind1(1, path)
                    del:step()
                    del:clearbind():reset()
                end
                del:close()
            end
            if data.last_scan_at then
                local meta = conn:prepare("INSERT OR REPLACE INTO meta (name, value) VALUES ('last_scan_at', ?)")
                meta:bind1(1, data.last_scan_at)
                meta:step()
                meta:close()
            end
        end)
        if not ok_tx then
            pcall(conn.exec, conn, "ROLLBACK")
            error(tx_err, 0)
        end
        conn:exec("COMMIT")
    end)
    if not ok then
        warn("cannot write", self.path, err)
        return false, tostring(err)
    end
    return true
end

--------------------------------------------------------------------------------
-- Line-delimited text (one tab-separated record per line)
--------------------------------------------------------------------------------
local Text = {}
Text.__index = Text

local TEXT_MAGIC = "PREADER-LIBRARY"
local ESCAPES = { ["\\"] = "\\\\", ["\t"] = "\\t", ["\n"] = "\\n", ["\r"] = "\\r" }
local UNESCAPES = { ["\\"] = "\\", t = "\t", n = "\n", r = "\r" }

local function escapeField(value)
    if value == nil then return "" end
    if type(value) == "number" then
        return value == math.floor(value) and string.format("%.0f", value) or string.format("%.17g", value)
    end
    return (tostring(value):gsub("[\\\t\n\r]", ESCAPES))
end

function Text:load()
    local fh = io.open(self.path, "rb")
    if not fh then return nil end
    local magic, version, last_scan, count = (fh:read("*l") or ""):match("^([%w%-]+)\t(%d+)\t(%d+)\t(%d+)$")
    if magic ~= TEXT_MAGIC or tonumber(version) ~= IndexStore.SCHEMA_VERSION then
        fh:close()
        warn("unrecognized index file", self.path)
        moveAside(self.path)
        return nil, "unrecognized index file"
    end
    local files, loaded, skipped = {}, 0, 0
    for line in fh:lines() do
        local rec, i = {}, 0
        for field in (line .. "\t"):gmatch("([^\t]*)\t") do
            i = i + 1
            if COLUMNS[i] and field ~= "" then
                setColumn(rec, i, (field:gsub("\\(.)", UNESCAPES)))
            end
        end
        if i == #COLUMNS and rec.path then
            files[rec.path] = rec
            loaded = loaded + 1
        else
            skipped = skipped + 1
        end
    end
    fh:close()
    local err
    if skipped > 0 or loaded ~= tonumber(count) then
        err = string.format("damaged index: %d of %s records read", loaded, count)
        warn(err)
    end
    return { last_scan_at = tonumber(last_scan) or 0, files = files }, err
end

function Text:save(data)
    local tmp = self.path .. ".tmp"
    local fh, err = io.open(tmp, "wb")
    if not fh then
        warn("cannot write", tmp, err)
        return false, err
    end
    local count = 0
    for _ in pairs(data.files) do count = count + 1 end
    local ok_w, w_err = fh:write(string.format("%s\t%d\t%.0f\t%d\n",
        TEXT_MAGIC, IndexStore.SCHEMA_VERSION, data.last_scan_at or 0, count))
    local fields = {}
    for _, rec in pairs(data.files) do
        if not ok_w then break end
        for i, col in ipairs(COLUMNS) do fields[i] = escapeField(columnValue(rec, col[1])) end
        ok_w, w_err = fh:write(table.concat(fields, "\t"), "\n")
    end
    local ok_c, c_err = fh:close()
    if not ok_w or not ok_c then
        os.remove(tmp)
        warn("cannot write", tmp, w_err or c_err)
        return false, w_err or c_err
    end
    local ok_rn, rn_err = os.rename(tmp, self.path)
    if not ok_rn then
        os.remove(tmp)
        warn("cannot replace", self.path, rn_err)
        return false, rn_err
    end
    return true
end

--------------------------------------------------------------------------------
-- opts: path (exact file), base_path (extension added per backend), backend ("sqlite" | "text")
function IndexStore.open(opts)
    local SQ3 = opts.backend ~= "text" and loadSqlite() or nil
    if opts.backend == "sqlite" and not SQ3 then
        return nil, "SQLite unavailable"
    end
    local path = opts.path or (opts.base_path and opts.base_path .. (SQ3 and ".sqlite3" or ".tsv"))
    if not path then return nil, "no path" end
    local dir = PathUtil.splitPath(path)
    if dir ~= "" then PathUtil.ensureDir(dir) end
    if SQ3 then
        return setmetatable({ path = path, SQ3 = SQ3, incremental = true }, Sqlite)
    end
    return setmetatable({ path = path }, Text)
end

return IndexStore
