#!/usr/bin/env luajit
-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library ("Biblioteca Visual") — Comprehensive Stress, Accuracy & Security Suite
-- Runs standalone under plain `luajit`: `luajit PReader/spec/preader/test_library.lua PReader`
-- When a desktop KOReader runtime is available ($PREADER_RUNTIME, or ../build_cache/linux_runtime/lib/koreader)
-- the last test runs this same file inside it (`--runtime`), with the real SQLite, MuPDF and widgets.

local ffi = require("ffi")

local repo_root = arg[1]
if not repo_root or repo_root == "" then
    local script_path = arg[0] or "spec/preader/test_library.lua"
    local script_dir = script_path:match("^(.*)/[^/]+$") or "."
    repo_root = script_dir:gsub("/spec/preader$", "")
    if repo_root == script_dir then repo_root = "." end
end

local IN_RUNTIME = arg[2] == "--runtime"
if IN_RUNTIME then require("setupkoenv") end

local plugin_root = repo_root .. "/plugins/library.koplugin"
package.path = plugin_root .. "/?.lua;" .. package.path

--------------------------------------------------------------------------------
-- Minimal POSIX FFI `lfs` shim for real filesystem tests under standalone LuaJIT
--------------------------------------------------------------------------------
if not IN_RUNTIME then ffi.cdef[[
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
]] end

local C = ffi.C
local fake_mtimes = {}

local function makeLfsShim()
    local lfs = {}
    function lfs.mkdir(path)
        return C.mkdir(path, 493) == 0
    end
    function lfs.realpath(path)
        local buf = ffi.new("char[4096]")
        local res = C.realpath(path, buf)
        if res == nil then return nil end
        return ffi.string(res)
    end
    function lfs.attributes(path, field)
        if type(path) ~= "string" then return nil end
        local d = C.opendir(path)
        if d ~= nil then
            C.closedir(d)
            local a = { mode = "directory", size = 0, modification = fake_mtimes[path] or 1700000000 }
            return field and a[field] or a
        end
        local fh = io.open(path, "rb")
        if not fh then return nil end
        local sz = fh:seek("end") or 0
        fh:close()
        local a = { mode = "file", size = sz, modification = fake_mtimes[path] or 1700000000 }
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

if not IN_RUNTIME then
    package.preload["libs/libkoreader-lfs"] = makeLfsShim
    package.preload["lfs"] = makeLfsShim
    package.loaded["gettext"] = function(s) return s end
end

--------------------------------------------------------------------------------
-- Minimal Stored-ZIP Builder (pure Lua, creates genuine valid CBZ/EPUB archives)
--------------------------------------------------------------------------------
local function packU16(n)
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function packU32(n)
    return string.char(
        n % 256,
        math.floor(n / 256) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 16777216) % 256
    )
end

local function writeStoredZip(dest_path, files_map)
    local parts = {}
    local cd_parts = {}
    local offset = 0
    local count = 0

    for _, entry in ipairs(files_map) do
        local name = entry.name
        local data = entry.data
        local lfh = "PK\003\004"
            .. packU16(20) -- version
            .. packU16(0)  -- flags
            .. packU16(0)  -- method 0 (stored)
            .. packU16(0) .. packU16(0) -- mod time/date
            .. packU32(0)  -- crc32 (unused by reader)
            .. packU32(#data)
            .. packU32(#data)
            .. packU16(#name)
            .. packU16(0)
            .. name
            .. data
        parts[#parts + 1] = lfh

        local cdh = "PK\001\002"
            .. packU16(20) .. packU16(20)
            .. packU16(0) .. packU16(0)
            .. packU16(0) .. packU16(0)
            .. packU32(0)
            .. packU32(#data)
            .. packU32(#data)
            .. packU16(#name)
            .. packU16(0) .. packU16(0)
            .. packU16(0) .. packU16(0)
            .. packU32(0)
            .. packU32(offset)
            .. name
        cd_parts[#cd_parts + 1] = cdh

        offset = offset + #lfh
        count = count + 1
    end

    local cd_blob = table.concat(cd_parts)
    local eocd = "PK\005\006"
        .. packU16(0) .. packU16(0)
        .. packU16(count) .. packU16(count)
        .. packU32(#cd_blob)
        .. packU32(offset)
        .. packU16(0)

    local fh = assert(io.open(dest_path, "wb"))
    fh:write(table.concat(parts))
    fh:write(cd_blob)
    fh:write(eocd)
    fh:close()
end

--------------------------------------------------------------------------------
-- Load library.koplugin modules
--------------------------------------------------------------------------------
local L10n = require("lib_common/l10n")
local PathUtil = require("lib_common/pathutil")
local Settings = require("lib_common/settings")
local ComicInfo = require("lib_domain/comicinfo")
local SeriesGrouper = require("lib_domain/series_grouper")
local LibraryIndex = require("lib_storage/library_index")
local CoverCache = require("lib_storage/cover_cache")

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

local tmp_count, tmp_dirs = 0, {}
local function finish()
    for _, dir in ipairs(tmp_dirs) do os.execute("rm -rf " .. dir) end
    print(string.format("\nVisual Cover Library Test Summary: %d passed, %d failed", passed, failed))
    os.exit(failed > 0 and 1 or 0)
end

local function tmpDir(name)
    tmp_count = tmp_count + 1
    local dir = string.format("/tmp/preader_lib_%s_%d_%d_%d", name, os.time(), math.floor(os.clock() * 1e6), tmp_count)
    PathUtil.ensureDir(dir)
    tmp_dirs[#tmp_dirs + 1] = dir
    return dir
end

local function writeFile(path, data)
    PathUtil.ensureDir((PathUtil.splitPath(path)))
    local fh = assert(io.open(path, "wb"))
    fh:write(data)
    fh:close()
end

local function exists(path)
    local fh = io.open(path, "rb")
    if fh then fh:close() end
    return fh ~= nil
end

local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s (expected %s, got %s)", msg or "mismatch", tostring(expected), tostring(actual)), 2)
    end
end

local function makeMangaFile(path, root_dir, extra)
    local _, base = PathUtil.splitPath(path)
    local rec = {
        path = path,
        filename = base,
        ext = PathUtil.extension(path),
        root_dir = root_dir or "/mnt/onboard/Manga",
        kind = "manga",
        size = 1024,
        mtime = 1700000000,
    }
    if extra then
        for k, v in pairs(extra) do rec[k] = v end
    end
    return rec
end

local function makeBookFile(path, root_dir, extra)
    local _, base = PathUtil.splitPath(path)
    local rec = {
        path = path,
        filename = base,
        ext = PathUtil.extension(path),
        root_dir = root_dir or "/mnt/onboard/Libros",
        kind = "books",
        size = 2048,
        mtime = 1700000000,
    }
    if extra then
        for k, v in pairs(extra) do rec[k] = v end
    end
    return rec
end

-- 40,000 files, most of them in 650 manga series
local function makeHugeIndex(n)
    local files = {}
    for i = 1, n do
        local is_book = i % 40 == 0
        local series = i % 650
        local path = is_book and string.format("/mnt/onboard/Libros/Autor %d/Libro ñ %d.epub", i % 300, i)
            or string.format("/mnt/onboard/Manga/Serie %03d/Serie %03d Cap. %d.cbz", series, series, i)
        files[path] = (is_book and makeBookFile or makeMangaFile)(path, nil, {
            folder_kind = is_book and "books" or "manga", mtime = 1700000000 + i, size = 5000000000 + i,
            percent_finished = (i % 7) / 10, status = i % 7 > 0 and "reading" or "new", last_open = i, pages = 200,
            sdr_mtime = 0, meta_checked = 1,
            author = is_book and "García \"Gabo\"\tMárquez\\" or nil,
            comicinfo = i % 3 == 0 and not is_book and { series = "Serie", volume = 2, number = 10.5, title = "Tab\there" } or nil,
        })
    end
    return files
end

local function checkHugeRoundTrip(backend)
    local dir = tmpDir("huge")
    local path = dir .. "/index"
    local index = assert(LibraryIndex.open({ path = path, backend = backend }))
    index:ensureLoaded()
    local files = makeHugeIndex(40000)
    index.data = { last_scan_at = 1700001234, files = files }
    index._full = true
    local t0 = os.clock()
    assertEq(index:flush(), true, "flush")
    local t1 = os.clock()
    local reloaded = LibraryIndex.open({ path = path, backend = backend })
    local data, err = reloaded:ensureLoaded()
    local t2 = os.clock()
    assertEq(err, nil, "load error")
    assertEq(reloaded:getFileCount(), 40000, "all records are back")
    assertEq(data.last_scan_at, 1700001234, "last_scan_at")
    for p, rec in pairs(files) do
        local got = data.files[p]
        for k, v in pairs(rec) do
            if k ~= "comicinfo" and got[k] ~= v then
                error(string.format("%s of %s: expected %s, got %s", k, p, tostring(v), tostring(got[k])))
            end
        end
        assertEq(type(got.size), "number", "plain Lua numbers")
        if rec.comicinfo then
            assertEq(got.comicinfo.number, 10.5, "ComicInfo number")
            assertEq(got.comicinfo.title, "Tab here", "ComicInfo title without control characters")
        else
            assertEq(got.comicinfo, nil, "no ComicInfo")
        end
    end

    -- A later session changes one record and removes another
    local one, two = "/mnt/onboard/Manga/Serie 001/Serie 001 Cap. 1.cbz", "/mnt/onboard/Manga/Serie 002/Serie 002 Cap. 2.cbz"
    assertEq(reloaded:refreshFileProgress(one, { percent = 0.42 }), true, "update one record")
    reloaded:removeRecord(two)
    local t3 = os.clock()
    assertEq(reloaded:flush(), true, "incremental flush")
    local t4 = os.clock()
    local third = LibraryIndex.open({ path = path, backend = backend })
    assertEq(third:getRecord(one).percent_finished, 0.42, "changed record")
    assertEq(third:getRecord(two), nil, "removed record")
    assertEq(third:getFileCount(), 39999, "nothing else touched")
    print(string.format("       [BENCH] 40,000 records (%s): save %.2f s, load %.2f s, save one change %.3f s",
        backend, t1 - t0, t2 - t1, t4 - t3))
    os.execute("rm -rf " .. dir)
end

--------------------------------------------------------------------------------
-- Inside the KOReader runtime: SQLite, MuPDF/TurboJPEG and the real widgets
--------------------------------------------------------------------------------
if IN_RUNTIME then
    G_defaults = require("luadefaults"):open()
    G_reader_settings = require("luasettings"):open(require("datastorage"):getDataDir() .. "/settings.reader.lua")
    -- Not through require("device"): some desktop distributions ship a `hwdetect` that looks like a Kobo
    local Device = require("device/sdl/device")
    package.loaded["device"] = Device
    Device:init()
    require("document/canvascontext"):init(Device)
    local Blitbuffer = require("ffi/blitbuffer")
    local UIManager = require("ui/uimanager")
    local Screen = Device.screen

    -- A 1600x2400 page: blue, with a red band in the middle
    local function bigJpeg(path)
        local bb = Blitbuffer.new(1600, 2400, Blitbuffer.TYPE_BBRGB32)
        bb:paintRectRGB32(0, 0, 1600, 2400, Blitbuffer.ColorRGB32(20, 40, 200, 0xFF))
        bb:paintRectRGB32(0, 800, 1600, 800, Blitbuffer.ColorRGB32(200, 30, 30, 0xFF))
        assert(bb:writeToFile(path, "jpg", 90))
        bb:free()
        local fh = assert(io.open(path, "rb"))
        local data = fh:read("*a")
        fh:close()
        return data
    end

    test("Runtime: SQLite index saves and loads 40,000 records", function() checkHugeRoundTrip("sqlite") end)

    test("Runtime: a damaged SQLite index is reported, set aside and rebuilt", function()
        local dir = tmpDir("baddb")
        writeFile(dir .. "/index", "SQLite format 3\0" .. string.rep("garbage", 500))
        local index = LibraryIndex.open({ path = dir .. "/index", backend = "sqlite" })
        local data, err = index:ensureLoaded()
        assert(err, "the error is returned")
        assertEq(next(data.files), nil, "starts empty")
        assert(exists(dir .. "/index.bad"), "damaged file kept aside")
        index:putRecord(makeBookFile("/x/a.epub"))
        assertEq(index:flush(), true, "works again")
        assertEq(LibraryIndex.open({ path = dir .. "/index", backend = "sqlite" }):getFileCount(), 1, "rebuilt")
        os.execute("rm -rf " .. dir)
    end)

    test("Runtime: a 1600x2400 CBZ cover is scaled, rendered and never enters ImageWidget's cache", function()
        local dir = tmpDir("bigcover")
        local jpeg = bigJpeg(dir .. "/page.jpg")
        writeStoredZip(dir .. "/One Piece Vol. 01.cbz", { { name = "001.jpg", data = jpeg } })
        writeFile(dir .. "/Roto.cbz", "this is not a zip")
        local cache = CoverCache.new({ covers_dir = dir .. "/covers" })
        local cards = {
            { type = "book", path = dir .. "/One Piece Vol. 01.cbz", title = "One Piece" },
            { type = "book", path = dir .. "/Roto.cbz", title = "Roto" },
        }
        local entries, extractions = {}, 0
        for i, card in ipairs(cards) do
            entries[i] = {
                title = card.title, text = card.title,
                peek_cover = function() return cache:resolveCover(card, { cache_only = true }) end,
                resolve_cover = function()
                    extractions = extractions + 1
                    return cache:resolveCover(card)
                end,
            }
        end

        local ImageWidget = require("ui/widget/imagewidget")
        local cached_images = 0
        local ImageCache
        for i = 1, 60 do
            local name, value = debug.getupvalue(ImageWidget._loadfile, i)
            if name == "ImageCache" then ImageCache = value end
        end
        assert(ImageCache, "ImageWidget's cache")
        local orig_insert = ImageCache.insert
        ImageCache.insert = function(self, id, ...)
            if tostring(id):find("covers", 1, true) then cached_images = cached_images + 1 end
            return orig_insert(self, id, ...)
        end

        local LibraryGridMenu = require("lib_ui/grid_menu")
        local menu = LibraryGridMenu:new{ title = "Test", item_table = entries }
        UIManager:show(menu)
        UIManager:forceRePaint()
        local tile = menu.layout[1][1]
        assertEq(tile.cover.has_image, false, "first paint shows a placeholder")
        assertEq(extractions, 0, "nothing extracted while painting")
        menu._cover_step()
        assertEq(extractions, 1, "one cover per tick")
        assertEq(tile.cover.has_image, true, "cover shown")
        menu._cover_step()
        assertEq(menu.layout[1][2].cover.has_image, false, "damaged file keeps its title placeholder")
        assertEq(menu._cover_step, nil, "job finished")
        UIManager:forceRePaint()

        local w, h = ComicInfo.imageDimensions(assert(io.open(entries[1].cover_path, "rb")):read("*a"))
        assertEq(w, 360, "thumbnail width")
        assertEq(h, 540, "thumbnail height")
        assertEq(cached_images, 0, "covers bypass the 8 MB image cache")
        -- Crop to fill: the blue background reaches all four corners, and the middle is red
        local dimen = tile.cover.dimen
        for __, pos in ipairs({ { 4, 4 }, { dimen.w - 5, 4 }, { 4, dimen.h - 5 }, { dimen.w - 5, dimen.h - 5 } }) do
            local color = Screen.bb:getPixel(dimen.x + pos[1], dimen.y + pos[2]):getColorRGB32()
            assert(color.b > 150 and color.r < 80, "white band at " .. pos[1] .. "," .. pos[2])
        end
        local middle = Screen.bb:getPixel(dimen.x + math.floor(dimen.w / 2), dimen.y + math.floor(dimen.h / 2)):getColorRGB32()
        assert(middle.r > 150 and middle.b < 80, "middle of the cover")

        -- A broken file is not tried again, not even in the next session
        menu:updateItems(1)
        assertEq(menu._cover_step, nil, "nothing left to extract")
        cache:flushIndex()
        local __, pending = CoverCache.new({ covers_dir = dir .. "/covers" }):resolveCover(cards[2], { cache_only = true })
        assertEq(pending, nil, "failure remembered on disk")

        UIManager:close(menu)
        ImageCache.insert = orig_insert
        os.execute("rm -rf " .. dir)
    end)

    test("Runtime: an EPUB shows the cover declared in its OPF, not the publisher logo", function()
        local dir = tmpDir("epubcover")
        local jpeg = bigJpeg(dir .. "/page.jpg")
        writeStoredZip(dir .. "/libro.epub", {
            { name = "mimetype", data = "application/epub+zip" },
            { name = "META-INF/container.xml", data = '<?xml version="1.0"?><container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles><rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>' },
            { name = "OPS/book.opf", data = '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Libro</dc:title><meta name="cover" content="img7"/></metadata><manifest><item id="img7" href="a/z.jpg" media-type="image/jpeg"/><item id="logo" href="cover_publisher_logo.jpg" media-type="image/jpeg"/><item id="t" href="t.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="t"/></spine></package>' },
            { name = "OPS/cover_publisher_logo.jpg", data = "\255\216\255\224" .. string.rep("logo", 50) },
            { name = "OPS/a/z.jpg", data = jpeg },
            { name = "OPS/t.xhtml", data = '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title></head><body><p>Hola</p></body></html>' },
        })
        local cache = CoverCache.new({ covers_dir = dir .. "/covers" })
        local card = { type = "book", path = dir .. "/libro.epub" }
        for __, opts in ipairs({ { force = true }, { force = true, skip_document_registry = true } }) do
            local path = assert(cache:resolveCover(card, opts), "cover found")
            local w, h = ComicInfo.imageDimensions(assert(io.open(path, "rb")):read("*a"))
            assertEq(w .. "x" .. h, "360x540", "the declared cover")
        end
        os.execute("rm -rf " .. dir)
    end)

    finish()
end

--------------------------------------------------------------------------------
-- 1. Multi-Folder Settings & Extension Classification
--------------------------------------------------------------------------------
test("Settings: multi-folder add/update/remove & auto/books/manga classification", function()
    local mem = {}
    local store = {
        readSetting = function(_, k) return mem[k] end,
        saveSetting = function(_, k, v) mem[k] = v end,
        flush = function() end,
    }
    local s = Settings.open({ store = store })
    assertEq(s:get("grid_columns"), 3, "default grid_columns")
    assertEq(s:get("grid_rows"), 2, "default grid_rows")
    assertEq(s:get("open_on_startup"), false, "default open_on_startup")

    assert(s:addFolder("/mnt/onboard/Libros", "books"))
    assert(s:addFolder("/mnt/onboard/Manga", "manga"))
    assert(s:addFolder("/mnt/onboard/Komga", "auto"))
    assertEq(#s:getFolders(), 3, "3 folders added")

    assert(s:updateFolderKind("/mnt/onboard/Komga", "manga"))
    local f3 = s:getFolders()[3]
    assertEq(f3.kind, "manga", "updated folder kind")

    assert(s:removeFolder("/mnt/onboard/Libros"))
    assertEq(#s:getFolders(), 2, "2 folders after removal")

    -- Auto mode classification
    assertEq(Settings.classifyExtension("cbz", "auto"), "manga", "cbz->manga")
    assertEq(Settings.classifyExtension("CBR", "auto"), "manga", "CBR->manga")
    assertEq(Settings.classifyExtension("cb7", "auto"), "manga", "cb7->manga")
    assertEq(Settings.classifyExtension("epub", "auto"), "books", "epub->books")
    assertEq(Settings.classifyExtension("PDF", "auto"), "books", "PDF->books")
    assertEq(Settings.classifyExtension("mobi", "auto"), "books", "mobi->books")
    assertEq(Settings.classifyExtension("azw3", "auto"), "books", "azw3->books")
    assertEq(Settings.classifyExtension("fb2", "auto"), "books", "fb2->books")
    assertEq(Settings.classifyExtension("djvu", "auto"), "books", "djvu->books")
    assertEq(Settings.classifyExtension("jpg", "auto"), nil, "jpg ignored")
    assertEq(Settings.classifyExtension("tachibk", "auto"), nil, "tachibk ignored")

    -- Explicit folder tag overrides
    assertEq(Settings.classifyExtension("pdf", "manga"), "manga", "pdf inside manga folder -> manga")
    assertEq(Settings.classifyExtension("cbz", "books"), "books", "cbz inside books folder -> books")
end)

--------------------------------------------------------------------------------
-- 2. Flat-Folder Nasty Spanish/English/Scanlation Naming Variations
--------------------------------------------------------------------------------
test("SeriesGrouper: collapses messy flat-folder One Piece variations into ONE sorted series", function()
    local root = "/mnt/onboard/Manga"
    local files = {
        makeMangaFile(root .. "/One Piece Extra.cbz", root),
        makeMangaFile(root .. "/One Piece - Cap. 10.5.cbz", root),
        makeMangaFile(root .. "/One Piece - Cap. 10.cbz", root),
        makeMangaFile(root .. "/One Piece 04.cbr", root),
        makeMangaFile(root .. "/ONE PIECE - Cap 003.cbz", root),
        makeMangaFile(root .. "/One.Piece.Tomo.02.(Planeta).cbz", root),
        makeMangaFile(root .. "/One Piece Vol. 01 [ESP].cbz", root),
    }

    local cards = SeriesGrouper.clusterSeries(files)
    assertEq(#cards, 1, "All 7 One Piece variations must collapse into 1 series card")
    local op = cards[1]
    assertEq(op.total_count, 7, "7 items in One Piece")
    -- Exact reading order: Vol. 1, Vol. 2, Cap. 3, Cap. 4, Cap. 10, Cap. 10.5, Extra
    assertEq(op.items[1].order.volume, 1, "1st is Vol 1")
    assertEq(op.items[2].order.volume, 2, "2nd is Vol 2")
    assertEq(op.items[3].order.chapter, 3, "3rd is Cap 3")
    assertEq(op.items[4].order.chapter, 4, "4th is Cap 4")
    assertEq(op.items[5].order.chapter, 10, "5th is Cap 10")
    assertEq(op.items[6].order.chapter, 10.5, "6th is Cap 10.5")
    assertEq(op.items[7].order.is_extra, true, "7th is Extra")
    assertEq(op.items[7].order.chapter, nil, "Extra has no chapter num")
end)

test("SeriesGrouper: Berserk / Chainsaw Man / Mob Psycho 100 / scanlation tags & v2 revision", function()
    local root = "/mnt/onboard/Manga"
    local files = {
        -- Berserk chaos
        makeMangaFile(root .. "/[ScanGroup] Berserk v01 (Digital) (2021) [HQ].cbz", root),
        makeMangaFile(root .. "/Berserk Vol. 02 [Planeta].cbz", root),
        makeMangaFile(root .. "/Berserk_T02_c001-010_{r2}_KCC.cbz", root),
        makeMangaFile(root .. "/Berserk - #003 (RAW) v2.cbz", root),
        -- Chainsaw Man chaos
        makeMangaFile(root .. "/Chainsaw Man 01 de 12 [ESP].cbz", root),
        makeMangaFile(root .. "/Chainsaw_Man_Ep_12.cbz", root),
        makeMangaFile(root .. "/Chainsaw Man - Ch 45.5.cbz", root),
        -- Title with number preserved
        makeMangaFile(root .. "/Mob Psycho 100 Vol. 01.cbz", root),
        makeMangaFile(root .. "/Mob Psycho 100 Vol. 02 [ESP].cbz", root),
        -- Fuzzy typo + diacritic + article variations
        makeMangaFile(root .. "/Sekitou Elergy - Cap 01.cbz", root),
        makeMangaFile(root .. "/Sekitou Elegy - Cap 02.cbz", root),
        makeMangaFile(root .. "/The Café Terrace and Its Goddesses Ch. 1.cbz", root),
        makeMangaFile(root .. "/Cafe Terrace and Its Goddesses Ch. 2.cbz", root),
    }

    local cards = SeriesGrouper.clusterSeries(files)
    assertEq(#cards, 5, "Expected exactly 5 distinct series (Berserk, Chainsaw Man, Mob Psycho 100, Sekitou, Cafe Terrace)")

    local by_key = {}
    for _, c in ipairs(cards) do by_key[c.compact_key] = c end

    local berserk = by_key["berserk"]
    assert(berserk, "Berserk cluster missing")
    assertEq(berserk.total_count, 4, "Berserk should have 4 files")
    -- Verify `#003 (RAW) v2` was NOT misparsed as volume 2!
    local found_ch3 = false
    for _, it in ipairs(berserk.items) do
        if it.filename:find("#003", 1, true) then
            assertEq(it.order.chapter, 3, "#003 chapter must be 3")
            assertEq(it.order.volume, nil, "trailing v2 revision must NOT become volume 2")
            found_ch3 = true
        end
    end
    assert(found_ch3, "#003 file present")

    local csm = by_key["chainsawman"]
    assert(csm and csm.total_count == 3, "Chainsaw Man should have 3 files")
    assertEq(csm.items[1].order.volume, 1, "01 de 12 -> 1st")
    assertEq(csm.items[2].order.chapter, 12, "Ep 12 -> 2nd")
    assertEq(csm.items[3].order.chapter, 45.5, "Ch 45.5 -> 3rd")

    local mob = by_key["mobpsycho100"]
    assert(mob and mob.total_count == 2, "Mob Psycho 100 preserved number 100 in series key")
end)

--------------------------------------------------------------------------------
-- 3. Real User NAS MangaMihon Fixtures (from read-only recon of polapernas.local)
--------------------------------------------------------------------------------
test("SeriesGrouper: real NAS MangaMihon multi-source fixtures + sequel guardrails", function()
    local root = "/mnt/onboard/MangaMihon/downloads"
    local files = {
        -- Multi-source Oshi no Ko + Syncthing conflict suffix + uppercase folder
        makeMangaFile(root .. "/AnzManga (ES)/Oshi no Ko/118_854cab_Mi Note 10 Lite_Jun-16-0418-2026_1.cbz", root),
        makeMangaFile(root .. "/AnzManga (ES)/Oshi no Ko/106_a46216.cbz", root),
        makeMangaFile(root .. "/Manual/OSHI NO KO/Capítulo 10.cbz", root),

        -- Multi-source Love Hina (Manual ES + MangaDex EN)
        makeMangaFile(root .. "/Manual/Love Hina/Capítulo 24.cbz", root),
        makeMangaFile(root .. "/MangaDex (EN)/Love Hina/Vol.1 Ch.1_abc123.cbz", root),

        -- Romaji folder + English filename (Koi To Uso / Love And Lies)
        makeMangaFile(root .. "/Manual/Koi To Uso/Love And Lies Tomo 10.cbz", root),
        makeMangaFile(root .. "/Manual/Koi To Uso/Love And Lies Tomo 02.cbz", root),
        makeMangaFile(root .. "/Manual/Koi To Uso/Love And Lies Tomo 06.cbz", root),

        -- Case-differing multi-source long Romaji title
        makeMangaFile(root .. "/Manual/Kimi No Koto Ga Dai Dai Dai Dai Daisuki Na 100-nin No Kanojo/Capitulo 203.cbz", root),
        makeMangaFile(root .. "/LeerMangaEsp (ES)/Kimi no koto ga Dai Dai Dai Dai Daisuki na 100-nin no Kanojo/Capitulo 199.cbz", root),

        -- Macron ū + colon-as-underscore + decimal chapter
        makeMangaFile(root .. "/HeavenManga (ES)/Super no Ura de Yani Sū Futari/Capítulo_ 26.2_9fecd8.cbz", root),
        makeMangaFile(root .. "/HeavenManga (ES)/Super no Ura de Yani Sū Futari/Capítulo_ 5_d7b316.cbz", root),
        makeMangaFile(root .. "/HeavenManga (ES)/Super no Ura de Yani Sū Futari/Capítulo_ 35_061aaa.cbz", root),

        -- Scanlator prefix + Vol/Ch + title + hex hash (Kokou no Hito)
        makeMangaFile(root .. "/MangaDex (ES-419)/Kokou no Hito/Soloist_Vol.8 Ch.78 - Camino Peligroso_ebe914.cbz", root),
        makeMangaFile(root .. "/MangaDex (ES-419)/Kokou no Hito/Soloist_Vol.1 Ch.5 - A Vista_915148.cbz", root),
        makeMangaFile(root .. "/MangaDex (ES-419)/Kokou no Hito/Soloist_Vol.1 Ch.4 - Escalada Imaginaria_80d3b1.cbz", root),

        -- Double-bracket scanlator + decimal chapter (To Love Ru Darkness)
        makeMangaFile(root .. "/MangaDex (ES-419)/To Love Ru Darkness/Lust no Fansub_Vol.1 Ch.0_a94869.cbz", root),
        makeMangaFile(root .. "/MangaDex (ES-419)/To Love Ru Darkness/[[ToLoveRu]]_Vol.18 Ch.75_a12e22.cbz", root),

        -- Decimal Extra chapter (Kagurabachi)
        makeMangaFile(root .. "/Manual/Kagurabachi/Capítulo 93.cbz", root),
        makeMangaFile(root .. "/Manual/Kagurabachi/Capítulo 92.50 Extra.cbz", root),
        makeMangaFile(root .. "/Manual/Kagurabachi/Capítulo 26 Confianza.cbz", root),

        -- Spaceless vs spaced + [Author] bracket tag (TayuTayu)
        makeMangaFile(root .. "/Manual/TayuTayu/TayuTayu 1-10.PDF", root),
        makeMangaFile(root .. "/NHentai.xxx (ALL)/[Yamatogawa] Tayu Tayu/Chapter 11.cbz", root),

        -- SEQUEL GUARDRAILS (MUST STAY SEPARATE!)
        makeMangaFile(root .. "/NovelCool (ES)/Nana To Kaoru/Capítulo 60_9c32ab.cbz", root),
        makeMangaFile(root .. "/NovelCool (EN)/NANA TO KAORU_ BLACK LABEL/Vol.15 Ch.122_baf433.cbz", root),
        makeMangaFile(root .. "/Manual/genshiken/Genshiken Tomo 01.cbz", root),
        makeMangaFile(root .. "/NovelCool (EN)/GENSHIKEN NIDAIME - THE SOCIETY FOR THE STUDY OF MODERN VISUAL CULTURE II/Chapter 103_29aa10.cbz", root),
    }

    local cards = SeriesGrouper.clusterSeries(files)
    -- Expected 13 distinct series:
    -- 1. Oshi no Ko (3)
    -- 2. Love Hina (2)
    -- 3. Koi To Uso (3)
    -- 4. 100-nin no Kanojo (2)
    -- 5. Super no Ura de Yani Su Futari (3)
    -- 6. Kokou no Hito (3)
    -- 7. To Love Ru Darkness (2)
    -- 8. Kagurabachi (3)
    -- 9. TayuTayu (2)
    -- 10. Nana To Kaoru (1)
    -- 11. NANA TO KAORU: BLACK LABEL (1)
    -- 12. genshiken (1)
    -- 13. GENSHIKEN NIDAIME ... (1)
    assertEq(#cards, 13, "Expected 13 clean series from real NAS MangaMihon fixtures")

    local by_comp = {}
    for _, c in ipairs(cards) do by_comp[c.compact_key] = c end

    -- Oshi no Ko: display title prefers nice mixed case "Oshi no Ko" over "OSHI NO KO"!
    local onk = by_comp["oshinoko"]
    assert(onk, "Oshi no Ko series exists")
    assertEq(onk.title, "Oshi no Ko", "Prefers mixed-case 'Oshi no Ko' over 'OSHI NO KO'")
    assertEq(onk.total_count, 3, "Oshi no Ko merged across AnzManga + Manual")
    assertEq(onk.items[1].order.chapter, 10, "Oshi no Ko 1st = Ch 10")
    assertEq(onk.items[2].order.chapter, 106, "Oshi no Ko 2nd = Ch 106")
    assertEq(onk.items[3].order.chapter, 118, "Oshi no Ko 3rd = Ch 118 (Syncthing conflict stripped)")

    -- Koi To Uso sorted Tomo 2, 6, 10
    local ktu = by_comp["koitouso"]
    assert(ktu and ktu.total_count == 3, "Koi To Uso grouped by series folder")
    assertEq(ktu.items[1].order.volume, 2, "Tomo 2 first")
    assertEq(ktu.items[2].order.volume, 6, "Tomo 6 second")
    assertEq(ktu.items[3].order.volume, 10, "Tomo 10 third")

    -- Super no Ura sorted 5, 26.2, 35
    local snu = by_comp["supernouradeyanisufutari"]
    assert(snu and snu.total_count == 3, "Macron ū folded properly")
    assertEq(snu.items[1].order.chapter, 5, "Ch 5")
    assertEq(snu.items[2].order.chapter, 26.2, "Ch 26.2")
    assertEq(snu.items[3].order.chapter, 35, "Ch 35")

    -- Kokou no Hito sorted Vol.1 Ch.4, Vol.1 Ch.5, Vol.8 Ch.78
    local knh = by_comp["kokounohito"]
    assert(knh and knh.total_count == 3, "Kokou no Hito grouped despite Soloist_ scanlator prefix")
    assertEq(knh.items[1].order.chapter, 4, "Ch 4")
    assertEq(knh.items[2].order.chapter, 5, "Ch 5")
    assertEq(knh.items[3].order.chapter, 78, "Ch 78")

    -- Kagurabachi sorted 26, 92.5 Extra, 93
    local kgb = by_comp["kagurabachi"]
    assert(kgb and kgb.total_count == 3, "Kagurabachi 3 chapters")
    assertEq(kgb.items[1].order.chapter, 26, "Ch 26")
    assertEq(kgb.items[2].order.chapter, 92.5, "Ch 92.50 Extra")
    assertEq(kgb.items[2].order.is_extra, true, "Ch 92.50 marked extra")
    assertEq(kgb.items[3].order.chapter, 93, "Ch 93")

    -- TayuTayu merged across Manual/TayuTayu and [Yamatogawa] Tayu Tayu
    local tayu = by_comp["tayutayu"]
    assert(tayu and tayu.total_count == 2, "TayuTayu merged across spaceless & [Yamatogawa] folders")

    -- Sequel guardrails verified!
    assert(by_comp["nanatokaoru"], "Nana To Kaoru exists")
    assert(by_comp["nanatokaorublacklabel"], "Nana To Kaoru Black Label kept separate!")
    assert(by_comp["genshiken"], "Genshiken exists")
    assert(by_comp["genshikennidaimethesocietyforthestudyofmodernvisualcultureii"], "Genshiken Nidaime kept separate!")
end)

test("SeriesGrouper: category folders (Seinen/) do not collapse unrelated series & Books stay standalone", function()
    local mroot = "/mnt/onboard/Manga"
    local broot = "/mnt/onboard/Libros"
    local mixed = {
        -- Category folder containing 3 distinct manga series
        makeMangaFile(mroot .. "/Seinen/Monster Vol 01.cbz", mroot),
        makeMangaFile(mroot .. "/Seinen/Vagabond Vol 01.cbz", mroot),
        makeMangaFile(mroot .. "/Seinen/Vinland Saga Vol 01.cbz", mroot),
        -- Standalone books that MUST NEVER merge
        makeBookFile(broot .. "/Dune.epub", broot),
        makeBookFile(broot .. "/Dune Messiah.epub", broot),
        makeBookFile(broot .. "/El Quijote.epub", broot),
        makeBookFile(broot .. "/El Quijote Parte 2.epub", broot),
        makeBookFile(broot .. "/Designing Data Intensive Applications by Martin Kleppmann.pdf", broot),
    }

    local all_cards, series_cards, book_cards = SeriesGrouper.group(mixed)
    assertEq(#series_cards, 3, "Category folder Seinen/ must split into 3 distinct manga series")
    assertEq(#book_cards, 5, "All 5 books must remain standalone book cards")
    assertEq(#all_cards, 8, "8 total cards")
end)

--------------------------------------------------------------------------------
-- 4. ComicInfo.xml & Safe Cover Extraction from Genuine CBZ Archive
--------------------------------------------------------------------------------
test("ComicInfo: reads ComicInfo.xml & extracts cover image safely while rejecting traversal entries", function()
    local tmp_dir = tmpDir("zip_test")
    PathUtil.ensureDir(tmp_dir)
    local cbz_path = tmp_dir .. "/weird_filename_999.cbz"
    local fake_jpg = "\255\216\255\224\000\016JFIF\000\001\001\000\000\001\000\001\000\000TESTJPEGDATA"
    local xml = [[<?xml version="1.0"?>
<ComicInfo>
  <Series>Vagabond &amp; Blade</Series>
  <Volume>4</Volume>
  <Number>32.5</Number>
  <Title>El camino del guerrero</Title>
  <Writer>Takehiko Inoue</Writer>
</ComicInfo>]]

    writeStoredZip(cbz_path, {
        { name = "../evil_traversal.jpg", data = fake_jpg },
        { name = "ComicInfo.xml", data = xml },
        { name = "002_page.jpg", data = fake_jpg .. "P2" },
        { name = "001_cover.jpg", data = fake_jpg .. "COVER" },
    })

    local ci = ComicInfo.readFromCbz(cbz_path)
    assert(ci, "ComicInfo parsed")
    assertEq(ci.series, "Vagabond & Blade", "XML entity unescaped")
    assertEq(ci.volume, 4, "ComicInfo volume")
    assertEq(ci.number, 32.5, "ComicInfo number")
    assertEq(ci.title, "El camino del guerrero", "ComicInfo title")

    local bytes, fmt = ComicInfo.extractCoverImage(cbz_path)
    assert(bytes, "Cover extracted from CBZ")
    assertEq(fmt, "jpg", "Detected JPEG magic")
    assert(bytes:find("COVER", 1, true), "Picked 001_cover.jpg over 002_page.jpg and ignored ../evil_traversal.jpg")

    -- Verify SeriesGrouper honors ComicInfo.xml <Series>
    local cards = SeriesGrouper.clusterSeries({
        makeMangaFile(cbz_path, tmp_dir, { comicinfo = ci }),
    })
    assertEq(#cards, 1, "1 series")
    assertEq(cards[1].title, "Vagabond & Blade", "Series title taken from ComicInfo.xml")
    assertEq(cards[1].items[1].order.volume, 4, "Volume from ComicInfo.xml")
    assertEq(cards[1].items[1].order.chapter, 32.5, "Chapter from ComicInfo.xml")

    os.remove(cbz_path)
end)

--------------------------------------------------------------------------------
-- 5. 40,000-File Scale Benchmark (Speed < 3.0s & Bounded Memory)
--------------------------------------------------------------------------------
test("Benchmark: 40,000 files grouped & sorted in < 3.0s with bounded memory", function()
    local files = {}
    local root = "/mnt/onboard/Manga"
    local patterns = {
        function(s, i) return string.format("%s/%s/Capítulo %d_%06x.cbz", root, s, i, i * 17) end,
        function(s, i) return string.format("%s/%s Vol. %02d [ESP].cbz", root, s, i) end,
        function(s, i) return string.format("%s/%s - Cap %03d (Digital).cbz", root, s, i) end,
        function(s, i) return string.format("%s/MangaDex (ES)/%s/Fansub_Vol.%d Ch.%d_%06x.cbz", root, s, math.floor(i / 10) + 1, i, i * 31) end,
    }

    -- 39,000 manga files across 650 series (60 chapters each) + 1,000 standalone books = 40,000 files!
    local idx = 0
    for s = 1, 650 do
        local sname = string.format("Manga Series %03d", s)
        local pat = patterns[(s % #patterns) + 1]
        for ch = 1, 60 do
            idx = idx + 1
            local p = pat(sname, ch)
            local _, base = PathUtil.splitPath(p)
            files[idx] = {
                path = p,
                filename = base,
                ext = "cbz",
                root_dir = root,
                kind = "manga",
                size = 5000000,
                mtime = 1700000000 + ch,
                status = (ch <= 20) and "complete" or "new",
                percent_finished = (ch <= 20) and 1.0 or 0,
                last_open = (ch == 20) and (1700001000 + s) or 0,
            }
        end
    end
    for b = 1, 1000 do
        idx = idx + 1
        local p = string.format("/mnt/onboard/Libros/Novela %04d.epub", b)
        files[idx] = {
            path = p,
            filename = string.format("Novela %04d.epub", b),
            ext = "epub",
            root_dir = "/mnt/onboard/Libros",
            kind = "books",
            size = 1200000,
            mtime = 1700000000 + b,
            status = "new",
            percent_finished = 0,
            last_open = 0,
        }
    end
    assertEq(#files, 40000, "Generated exactly 40,000 files")

    collectgarbage("collect")
    local mem_before_kb = collectgarbage("count")
    local t0 = os.clock()
    local all_cards, series_cards, book_cards = SeriesGrouper.group(files, { fuzzy_grouping = true })
    local elapsed = os.clock() - t0
    collectgarbage("collect")
    local mem_after_kb = collectgarbage("count")

    print(string.format(
        "       [BENCH] 40,000 files -> %d series + %d books in %.3f s (Lua heap delta: %.1f MB)",
        #series_cards, #book_cards, elapsed, (mem_after_kb - mem_before_kb) / 1024
    ))

    assertEq(#series_cards, 650, "650 series cards")
    assertEq(#book_cards, 1000, "1000 book cards")
    assertEq(#all_cards, 1650, "1650 total cards")
    assert(elapsed < 3.0, string.format("40k grouping took %.3fs (must be < 3.0s)", elapsed))
    assert((mem_after_kb - mem_before_kb) < 120 * 1024, "Lua heap delta must stay well under 120 MB")
end)

--------------------------------------------------------------------------------
-- 6. Incremental Index Scan (Add / Skip / Modify / Prune) + DocSettings + Sandbox Security
--------------------------------------------------------------------------------
test("LibraryIndex: incremental scan (add/modify/delete) + DocSettings progress + Continue Reading", function()
    local base_dir = tmpDir("scan_test")
    local manga_dir = base_dir .. "/Manga/One Piece"
    local books_dir = base_dir .. "/Libros"
    local idx_path = base_dir .. "/preader_library_index.lua"
    PathUtil.ensureDir(manga_dir)
    PathUtil.ensureDir(books_dir)

    local f1 = manga_dir .. "/Capítulo 1.cbz"
    local f2 = manga_dir .. "/Capítulo 2.cbz"
    local f3 = manga_dir .. "/Capítulo 3.cbz"
    local b1 = books_dir .. "/Dune.epub"

    local function writeDummy(p, content, mtime)
        local fh = assert(io.open(p, "wb"))
        fh:write(content)
        fh:close()
        fake_mtimes[p] = mtime
    end

    writeDummy(f1, "ch1", 1000)
    writeDummy(f2, "ch2", 1001)
    writeDummy(b1, "book1", 1002)

    -- Mock DocSettings (proving we NEVER raw-loadfile .sdr!)
    local mock_progress = {
        [f1] = { percent_finished = 1.0, summary = { status = "complete" }, last_open = 5000 },
        [f2] = { percent_finished = 0.45, summary = { status = "reading" }, last_open = 6000 },
        [b1] = { percent_finished = 0.25, summary = { status = "reading" }, last_open = 5500 },
    }
    local mock_ds = {
        hasSidecarFile = function(_, p) return mock_progress[p] ~= nil end,
        open = function(_, p)
            local rec = mock_progress[p]
            return {
                readSetting = function(_, k) return rec and rec[k] or nil end,
            }
        end,
    }

    local folders = {
        { path = base_dir .. "/Manga", kind = "manga", label = "Manga" },
        { path = base_dir .. "/Libros", kind = "books", label = "Libros" },
    }

    local index = LibraryIndex.open({ path = idx_path, doc_settings = mock_ds })
    local st1 = index:scanFolders(folders, { parse_comicinfo = false })
    assertEq(st1.added, 3, "Initial scan adds 3 files")
    assertEq(st1.skipped, 0, "Initial scan skips 0")

    -- Re-scan unchanged -> 100% O(1) skipped!
    local st2 = index:scanFolders(folders, { parse_comicinfo = false })
    assertEq(st2.skipped, 3, "Unchanged re-scan skips all 3 in O(1)")
    assertEq(st2.added, 0, "0 added")
    assertEq(st2.updated, 0, "0 updated")

    -- Add f3, modify f2 (new size + mtime), delete b1
    writeDummy(f3, "ch3", 1003)
    writeDummy(f2, "ch2_modified_longer", 2000)
    os.remove(b1)

    local st3 = index:scanFolders(folders, { parse_comicinfo = false })
    assertEq(st3.added, 1, "Added f3")
    assertEq(st3.updated, 1, "Updated f2")
    assertEq(st3.skipped, 1, "Skipped unchanged f1")
    assertEq(st3.pruned, 1, "Pruned deleted b1")

    -- Verify series progress aggregation & Continue Reading target!
    local cards = index:queryCards({ tab = "manga", sort_by = "recent" })
    assertEq(#cards, 1, "1 One Piece series")
    local op = cards[1]
    assertEq(op.total_count, 3, "3 chapters")
    assertEq(op.completed_count, 1, "1 completed")
    assertEq(op.reading_count, 1, "1 reading")
    assertEq(op.unread_count, 1, "1 unread")
    assertEq(op.status, "reading", "Series status is reading")
    assertEq(op.continue_item.path, f2, "Continue Reading picks in-progress Cap 2")

    -- Finish Cap 2 -> Continue Reading should advance to unread Cap 3!
    mock_progress[f2] = { percent_finished = 1.0, summary = { status = "complete" }, last_open = 7000 }
    index:refreshFileProgress(f2)
    local cards2 = index:queryCards({ tab = "manga" })
    assertEq(cards2[1].completed_count, 2, "2/3 completed")
    assertEq(cards2[1].continue_item.path, f3, "Continue Reading advances to Cap 3")

    -- Reload persisted index from disk & verify persistence
    local index_reloaded = LibraryIndex.open({ path = idx_path, doc_settings = mock_ds })
    assertEq(index_reloaded:getFileCount(), 3, "Reloaded 3 files from persisted index")

    os.remove(f1); os.remove(f2); os.remove(f3); os.remove(idx_path)
end)

test("LibraryIndex: sandboxed loader blocks os.execute RCE and Lua bytecode chunks", function()
    local rce_path = "/tmp/preader_lib_evil_rce.lua"
    local marker = "/tmp/preader_lib_rce_marker"
    os.remove(marker)
    local fh = assert(io.open(rce_path, "wb"))
    fh:write('os.execute("touch ' .. marker .. '"); return { files = { pwned = true } }\n')
    fh:close()

    local data, err = LibraryIndex.safeLoadTable(rce_path)
    os.remove(rce_path)
    local m = io.open(marker, "rb")
    assert(m == nil, "CRITICAL: os.execute ran inside sandboxed index loader!")
    assert(data == nil, "Malicious index file must return nil (err=" .. tostring(err) .. ")")

    -- Bytecode rejection (ESC \27 magic)
    local bc_path = "/tmp/preader_lib_evil_bc.lua"
    local bc = string.dump(function() return { files = { bc = true } } end)
    local bfh = assert(io.open(bc_path, "wb"))
    bfh:write(bc)
    bfh:close()

    local bc_data, bc_err = LibraryIndex.safeLoadTable(bc_path)
    os.remove(bc_path)
    assert(bc_data == nil, "Bytecode chunk must be rejected")
    assert(tostring(bc_err):find("bytecode", 1, true), "Error should mention bytecode rejection")
end)

--------------------------------------------------------------------------------
-- 7. Cover Cache Priority, LRU Eviction & Path Traversal Containment
--------------------------------------------------------------------------------
test("CoverCache: folder cover priority, CBZ extraction, LRU eviction & path traversal rejection", function()
    local base = tmpDir("cover_test")
    local cache_dir = base .. "/preader_library_covers"
    local series_dir = base .. "/SeriesWithCover"
    PathUtil.ensureDir(cache_dir)
    PathUtil.ensureDir(series_dir)

    local fake_jpg = "\255\216\255\224\000\016JFIF\000\001\001\000\000\001\000\001\000\000" .. string.rep("A", 200)

    -- 1. Folder .cover.jpg takes top priority
    local folder_cov = series_dir .. "/.cover.jpg"
    local f = assert(io.open(folder_cov, "wb"))
    f:write(fake_jpg)
    f:close()

    local now_ts = 1000
    local cache = CoverCache.new({
        covers_dir = cache_dir,
        max_bytes = 600,
        max_files = 2,
        clock_fn = function()
            now_ts = now_ts + 1
            return now_ts
        end,
    })

    local resolved = cache:resolveCover({
        type = "series",
        id = "series_abc",
        primary_dir = series_dir,
        folders = { [series_dir] = true },
    })
    assertEq(resolved, PathUtil.canonicalize(folder_cov), "Folder .cover.jpg has top priority")

    -- 2. LRU eviction by max_files = 2 & max_bytes = 600
    local p1 = assert(cache:putCover("k001", fake_jpg, "jpg"))
    local p2 = assert(cache:putCover("k002", fake_jpg, "jpg"))
    -- Touch k001 so k002 becomes LRU!
    assertEq(cache:getCoverPath("k001"), p1, "k001 cache hit refreshes atime")
    -- Adding k003 must evict k002 (LRU), keeping k001 and k003!
    local p3 = assert(cache:putCover("k003", fake_jpg, "jpg"))
    assert(io.open(p1, "rb") ~= nil, "k001 survived LRU eviction")
    assert(io.open(p3, "rb") ~= nil, "k003 present on disk")
    assert(io.open(p2, "rb") == nil, "k002 was genuinely deleted from disk by LRU eviction")

    -- 3. Path traversal & unsafe key rejections
    local bad_keys = { "../evil", "a/b", "a\\b", "bad\0key", "..", "", "/etc/passwd", "foo..bar" }
    for _, bad in ipairs(bad_keys) do
        local res, err = cache:putCover(bad, fake_jpg, "jpg")
        assert(res == nil, "Unsafe cover key MUST be rejected: " .. tostring(bad) .. " (err=" .. tostring(err) .. ")")
    end
    local within_sibling = PathUtil.isWithinBaseDir("/tmp/cache", "/tmp/cache_evil/x.jpg")
    assertEq(within_sibling, false, "Sibling prefix trick must be rejected")

    -- 4. Clear deletes cached files from disk
    cache:clear()
    assert(io.open(p1, "rb") == nil, "clear() deleted p1")
    assert(io.open(p3, "rb") == nil, "clear() deleted p3")
    os.remove(folder_cov)
end)

--------------------------------------------------------------------------------
-- 8. Spanish Localization Check
--------------------------------------------------------------------------------
test("L10n: translates Biblioteca Visual UI strings to Spanish and falls back to English", function()
    G_reader_settings = {
        readSetting = function(_, k)
            if k == "language" then return "es" end
            return nil
        end,
    }
    assertEq(L10n.t("All"), "Todo", "All -> Todo")
    assertEq(L10n.t("Books"), "Libros", "Books -> Libros")
    assertEq(L10n.t("Reading"), "Leyendo", "Reading -> Leyendo")
    assertEq(L10n.t("Unread"), "No leídos", "Unread -> No leídos")
    assertEq(L10n.t("Completed"), "Terminados", "Completed -> Terminados")
    assertEq(L10n.template("Continue reading (%1)", "Cap. 12"), "Continuar leyendo (Cap. 12)", "Continue reading template")
    assertEq(L10n.template("%1/%2 read", 14, 28), "14/28 leídos", "14/28 leídos")

    G_reader_settings = {
        readSetting = function(_, k)
            if k == "language" then return "en" end
            return nil
        end,
    }
    assertEq(L10n.t("All"), "All", "English passthrough")
    G_reader_settings = nil
end)

--------------------------------------------------------------------------------
-- 9. Static Verification: luajit -bl on EVERY .lua + Top-Level Internal require() + Zero dofile()
--------------------------------------------------------------------------------
local ALL_PLUGIN_FILES = {
    "_meta.lua",
    "main.lua",
    "lib_common/l10n.lua",
    "lib_common/pathutil.lua",
    "lib_common/settings.lua",
    "lib_domain/comicinfo.lua",
    "lib_domain/series_grouper.lua",
    "lib_storage/index_store.lua",
    "lib_storage/library_index.lua",
    "lib_storage/cover_cache.lua",
    "lib_ui/components.lua",
    "lib_ui/grid_menu.lua",
    "lib_ui/series_view.lua",
    "lib_ui/settings_menu.lua",
    "lib_ui/library_browser.lua",
}

test("Static/Bytecode: luajit -bl compiles EVERY file in library.koplugin", function()
    for _, rel in ipairs(ALL_PLUGIN_FILES) do
        local full = plugin_root .. "/" .. rel
        local f = io.open(full, "rb")
        assert(f ~= nil, "Missing plugin file: " .. full)
        f:close()
        local rc = os.execute(string.format('luajit -bl %q >/dev/null', full))
        assert(rc == 0 or rc == true, "luajit -bl failed on " .. rel)
    end
end)

test("Static/Security: ZERO dofile(), NO top-level require('dispatcher'), & ALL internal lib_* require() at top level", function()
    for _, rel in ipairs(ALL_PLUGIN_FILES) do
        local full = plugin_root .. "/" .. rel
        local fh = assert(io.open(full, "rb"))
        local src = fh:read("*a")
        fh:close()

        assert(not src:find("[^%w_]dofile%s*%("), "Forbidden dofile() found in " .. rel)

        local seen_function = false
        local line_no = 0
        for line in (src .. "\n"):gmatch("(.-)\n") do
            line_no = line_no + 1
            local code = line:gsub("%-%-.*$", "")
            if code:find("^%s*local%s+function%s+") or code:find("^%s*function%s+") then
                seen_function = true
            end
            local req_mod = code:match('require%s*%(?%s*["\'](lib_[^"\']+)["\']')
            if req_mod and seen_function then
                error(string.format("Lazy internal require(%q) inside function at %s:%d", req_mod, rel, line_no))
            end
            -- Verify ZERO top-level require("dispatcher") to prevent circular require during PluginLoader boot!
            if not seen_function and code:match('require%s*%(?%s*["\']dispatcher["\']') then
                error(string.format("Top-level require('dispatcher') forbidden at %s:%d (circular require risk)", rel, line_no))
            end
            -- Verify ZERO shadowing of `local _ = ...` gettext helper inside files that bind `_`!
            if src:find("local%s+_%s*=") then
                if code:match("%f[%a]for%s+_%s*,")
                    or code:match("%f[%a]for%s+[%w_]+%s*,%s*_%f[^%w_]")
                    or (code:match("%f[%a]local%s+_%s*,") or code:match("%f[%a]local%s+[%w_]+%s*,%s*_%f[^%w_]"))
                    or code:match("function%s*%([^%)]*%f[%w_]_%f[^%w_]")
                then
                    error(string.format("Shadowing gettext helper '_' at %s:%d: %s", rel, line_no, code))
                end
            end
            -- Also verify ZERO unprefixed collision requires to komga subdirs (common/, domain/, storage/)
            local any_req = code:match('require%s*%(?%s*["\']([^"\']+)["\']')
            if any_req and (
                any_req:sub(1, 7) == "common/"
                or any_req:sub(1, 7) == "domain/"
                or any_req:sub(1, 8) == "storage/"
            ) then
                error(string.format("Colliding module require(%q) in %s:%d", any_req, rel, line_no))
            end
        end
    end
end)

test("Settings: default Libros/Manga folders, and a home folder fallback without loose text files", function()
    local dir = tmpDir("folders")
    local saved_defaults = Settings.DEFAULT_FOLDERS
    Settings.DEFAULT_FOLDERS = {
        { path = dir .. "/Libros", kind = "books", label = "Libros" },
        { path = dir .. "/Manga", kind = "manga", label = "Manga" },
    }
    G_reader_settings = { readSetting = function(_, k) return k == "home_dir" and dir or nil end }
    local ok, err = pcall(function()
        local s = Settings.open({ store = {} })
        writeFile(dir .. "/LICENSE.txt", "text")
        writeFile(dir .. "/novela.epub", "epub")
        local folders, fallback = s:getEffectiveFolders()
        assertEq(#folders, 1, "home folder while the defaults do not exist")
        assertEq(fallback, true, "fallback flag")
        local index = LibraryIndex.open({ path = dir .. "/idx" })
        assertEq(index:scanFolders(folders).total, 1, "loose .txt files are not books")

        PathUtil.ensureDir(dir .. "/Libros"); PathUtil.ensureDir(dir .. "/Manga")
        folders = s:getEffectiveFolders()
        assertEq(#folders, 2, "both defaults preselected")
        assertEq(folders[1].kind .. "," .. folders[2].kind, "books,manga", "with their type")
        os.execute("rmdir " .. dir .. "/Libros")
        folders, fallback = s:getEffectiveFolders()
        assertEq(#folders .. "," .. folders[1].path, "1," .. dir, "only Manga (created by Komga): the books elsewhere stay")
        assertEq(fallback, true, "fallback flag"); assertEq(#s:getVisibleFolders(), 0, "shown as the home folder")
        PathUtil.ensureDir(dir .. "/Libros")
        s:removeFolder(dir .. "/Libros"); s:removeFolder(dir .. "/Manga")
        assertEq(#s:getEffectiveFolders(), 0, "removing them is respected")
    end)
    Settings.DEFAULT_FOLDERS = saved_defaults
    G_reader_settings = nil
    os.execute("rm -rf " .. dir)
    assert(ok, err)
end)

test("Search: every word, any order, no accents or hyphens, never the library folders", function()
    local index = LibraryIndex.open({ path = tmpDir("search") .. "/idx" })
    local root = "/mnt/onboard/Manga"
    index:putRecord(makeMangaFile(root .. "/Super no Ura de Yani Sū Futari/Capítulo_ 5_d7b316.cbz", root))
    index:putRecord(makeMangaFile(root .. "/Spider-Man/Spider-Man 01.cbz", root))
    index:putRecord(makeMangaFile(root .. "/Berserk/Berserk Vol. 01.cbz", root,
        { comicinfo = { series = "Berserk", writer = "Kentarō Miura", title = "El espadachín negro" } }))
    index:putRecord(makeBookFile("/mnt/onboard/Libros/Terror/It.epub", nil, { author = "Stephen King" }))
    index:putRecord(makeBookFile("/mnt/onboard/Libros/cien.epub", nil, { title = "Cien años de soledad", author = "Gabriel García Márquez" }))
    local function search(query)
        local titles = {}
        for i, card in ipairs(index:queryCards({ search = query, sort_by = "title" })) do titles[i] = card.title end
        return table.concat(titles, "|")
    end
    assertEq(search("futari YANI su"), "Super no Ura de Yani Sū Futari", "all words in any order")
    assertEq(search("spider man"), "Spider-Man", "hyphen as space")
    assertEq(search("spiderman"), "Spider-Man", "no separator at all")
    assertEq(search("miura kentaro"), "Berserk", "author")
    assertEq(search("espadachin"), "Berserk", "chapter title")
    assertEq(search("garcia anos"), "Cien años de soledad", "title and author together")
    assertEq(search("king terror"), "It", "author and immediate folder")
    assertEq(search("berserk futari"), "", "every word must match")
    assertEq(search("manga"), "", "the library folder does not match everything")
    assertEq(search("libros"), "", "nor does /Libros")
    assertEq(search("onboard"), "", "nor does the full path")
    assertEq(#index:queryCards({ search = " -- " }), 5, "nothing to search for: no filter")
end)

test("Continue Reading: follows the last opened chapter and never jumps back", function()
    local function pick(states)
        local files = {}
        for i, st in ipairs(states) do
            files[i] = makeMangaFile(string.format("/m/Serie/Serie Cap. %d.cbz", i), "/m",
                { percent_finished = st[1], status = st[1] == 1 and "complete" or st[1] > 0 and "reading" or "new", last_open = st[2] })
        end
        local __, series = SeriesGrouper.group(files)
        return series[1].continue_item.order.chapter
    end
    assertEq(pick({ { 0, 0 }, { 0, 0 } }), 1, "unread series: first chapter")
    assertEq(pick({ { 0.3, 100 }, { 1, 200 }, { 0.5, 300 }, { 0, 0 } }), 3, "last opened, although chapter 1 is half read")
    assertEq(pick({ { 0.3, 100 }, { 1, 200 }, { 1, 300 }, { 0, 0 }, { 0, 0 } }), 4, "last one finished: next unread")
    assertEq(pick({ { 0, 0 }, { 0, 0 }, { 1, 300 }, { 1, 100 }, { 0, 0 } }), 5, "skips chapters already read")
    assertEq(pick({ { 0, 0 }, { 1, 300 } }), 1, "nothing left after it: first unread")
    assertEq(pick({ { 1, 100 }, { 1, 300 } }), 1, "all read: start again")
end)

test("LibraryIndex: 40,000 records survive a save and load without LuaJIT's 65536 constants limit", function()
    checkHugeRoundTrip("text")
end)

test("LibraryIndex: reports damaged files and imports the old Lua index once", function()
    local dir = tmpDir("damaged")
    local path = dir .. "/idx"
    local index = LibraryIndex.open({ path = path, backend = "text" })
    index:putRecord(makeBookFile("/b/uno.epub")); index:putRecord(makeBookFile("/b/dos\twith tab\nand line.epub"))
    index:flush()
    assert(LibraryIndex.open({ path = path, backend = "text" }):getRecord("/b/dos\twith tab\nand line.epub"), "escaped paths")
    local data = assert(io.open(path, "rb")):read("*a")
    writeFile(path, data:sub(1, -20))
    local __, err = LibraryIndex.open({ path = path, backend = "text" }):ensureLoaded()
    assert(tostring(err):find("1 of 2", 1, true), "truncated file reported: " .. tostring(err))
    writeFile(path, "return { os.exit(1) }")
    __, err = LibraryIndex.open({ path = path, backend = "text" }):ensureLoaded()
    assert(err, "unknown format reported")
    assert(exists(path .. ".bad"), "and set aside")

    local legacy = dir .. "/preader_library_index.lua"
    writeFile(legacy, 'return { last_scan_at = 5, files = { ["/b/a.epub"] = { path = "/b/a.epub", filename = "a.epub", ext = "epub", kind = "books", percent_finished = 0.5 } } }')
    index = LibraryIndex.open({ path = path, backend = "text", legacy_path = legacy })
    assertEq(index:getRecord("/b/a.epub").percent_finished, 0.5, "imported")
    index:flush()
    assertEq(exists(legacy), false, "old file removed after saving the new one")
    assertEq(LibraryIndex.open({ path = path, backend = "text" }):getFileCount(), 1, "saved in the new format")
    os.execute("rm -rf " .. dir)
end)

test("LibraryIndex: scan yields per entry, can be cancelled without pruning, and reads EPUB metadata", function()
    local dir = tmpDir("yield")
    for i = 1, 5 do writeFile(string.format("%s/lib/Serie/Serie %d.cbz", dir, i), "x") end
    writeStoredZip(dir .. "/lib/x.epub", {
        { name = "META-INF/container.xml", data = '<container><rootfiles><rootfile full-path="b.opf"/></rootfiles></container>' },
        { name = "b.opf", data = "<package><metadata><dc:title>Pedro P&#225;ramo</dc:title><dc:creator>Juan Rulfo</dc:creator></metadata></package>" },
    })
    local folders = { { path = dir .. "/lib", kind = "auto" } }
    local index = LibraryIndex.open({ path = dir .. "/idx" })
    local co, yields = coroutine.create(function()
        return index:scanFolders(folders, { yield = function() coroutine.yield() end })
    end), 0
    local ok, stats
    repeat
        ok, stats = coroutine.resume(co)
        assert(ok, stats)
        yields = yields + 1
    until coroutine.status(co) == "dead"
    assert(yields >= 6, "yields at every entry")
    assertEq(stats.added, 6, "all files found")
    assertEq(stats.changed, true, "reports changes")
    assertEq(index:getRecord(dir .. "/lib/x.epub").title, "Pedro Páramo", "EPUB title")
    assertEq(index:getRecord(dir .. "/lib/x.epub").author, "Juan Rulfo", "EPUB author")

    local calls = 0
    stats = index:scanFolders(folders, { yield = function() calls = calls + 1; return calls < 2 end })
    assertEq(stats.cancelled, true, "cancelled")
    assertEq(index:getFileCount(), 6, "a cancelled scan forgets nothing")
    assertEq(index:scanFolders(folders).changed, false, "nothing changed, nothing to repaint")
    os.execute("rm -rf " .. dir)
end)

test("LibraryIndex: live progress updates the card in place, and the next scan reads the .sdr", function()
    local dir = tmpDir("live")
    local file = dir .. "/lib/Serie/Serie 1.cbz"
    writeFile(file, "x"); writeFile(dir .. "/lib/Serie/Serie 2.cbz", "x")
    local sdr = {}
    local ds = {
        hasSidecarFile = function(_, p) return sdr[p] ~= nil end,
        open = function(_, p) return { readSetting = function(_, k) return sdr[p][k] end } end,
    }
    local index = LibraryIndex.open({ path = dir .. "/idx", doc_settings = ds })
    index:scanFolders({ { path = dir .. "/lib", kind = "manga" } })
    local card = index:queryCards({})[1]
    sdr[file] = { percent_finished = 0.1 } -- what the previous session left on disk
    index:refreshFileProgress(file, { percent = 0.6, status = "reading", pages = 20 })
    assertEq(index:getRecord(file).percent_finished, 0.6, "live value, not the one on disk")
    assertEq(index:queryCards({})[1], card, "same card, no regrouping")
    assertEq(card.status, "reading", "card updated")
    assert(math.abs(card.progress_ratio - 0.3) < 1e-9, "series progress")
    index:refreshFileProgress(file, { percent = 1 })
    assertEq(card.completed_count, 1, "finished")
    assertEq(card.continue_item.filename, "Serie 2.cbz", "next chapter")
    index:flush()

    sdr[file] = { percent_finished = 0.8 }
    -- The index is not loaded when a book opened elsewhere is closed
    local other = LibraryIndex.open({ path = dir .. "/idx", doc_settings = ds })
    assertEq(other:refreshFileProgress("/not/in/library.epub", { percent = 1 }), false, "unknown file")
    other:scanFolders({ { path = dir .. "/lib", kind = "manga" } })
    assertEq(other:getRecord(file).percent_finished, 0.8, "the scan takes over from the .sdr")
    os.execute("rm -rf " .. dir)
end)

--------------------------------------------------------------------------------
-- Covers, with an injected renderer
--------------------------------------------------------------------------------
-- PNG header is enough: the fake renderer only needs the dimensions
local function fakePng(w, h, extra)
    local function be32(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) end
    return "\137PNG\r\n\026\n" .. be32(13) .. "IHDR" .. be32(w) .. be32(h) .. "\8\2\0\0\0" .. (extra or "")
end

local function fakeRenderer(log)
    local function bitmap(w, h)
        return {
            getWidth = function() return w end, getHeight = function() return h end,
            free = function() log.alive = log.alive - 1 end,
            writeToFile = function(_, path)
                log.written = w .. "x" .. h
                writeFile(path, fakePng(w, h))
                return true
            end,
        }
    end
    log.alive, log.decoded = 0, 0
    return {
        renderImageData = function(_, data)
            log.decoded = log.decoded + 1
            local w, h = ComicInfo.imageDimensions(data)
            if not w then error("cannot decode") end
            log.alive = log.alive + 1
            return bitmap(w, h)
        end,
        scaleBlitBuffer = function(_, _bb, w, h)
            log.alive = log.alive + 1
            return bitmap(w, h)
        end,
    }
end

test("CoverCache: 1600x2400 covers are stored as thumbnails, keyed by path, mtime and size", function()
    local dir = tmpDir("scale")
    local cbz, log = dir .. "/One Piece 01.cbz", {}
    writeStoredZip(cbz, { { name = "001.png", data = fakePng(1600, 2400) } })
    local cache = CoverCache.new({ covers_dir = dir .. "/covers", renderer = fakeRenderer(log) })
    local card = { type = "book", path = cbz }
    local opts = { skip_document_registry = true }

    local none, pending = cache:resolveCover(card, { cache_only = true })
    assertEq(none, nil, "not extracted while painting"); assertEq(pending, true, "worth extracting")
    local first = assert(cache:resolveCover(card, opts))
    assertEq(log.written, "360x540", "scaled before touching the disk")
    assertEq(log.alive, 0, "bitmaps freed")
    assertEq(cache:resolveCover(card, opts), first, "cached")
    assertEq(log.decoded, 1, "decoded once")

    fake_mtimes[cbz] = 1800000000
    local second = assert(cache:resolveCover(card, opts))
    assert(second ~= first, "a replaced file gets a new cover")
    cache:resolveCover(card, { force = true, skip_document_registry = true })
    assertEq(log.decoded, 3, "refreshing extracts again")

    local w, h = CoverCache.thumbnailSize(3000, 1000)
    assertEq(w .. "x" .. h, "360x120", "wide image")
    w, h = CoverCache.thumbnailSize(200, 300)
    assertEq(w .. "x" .. h, "200x300", "never enlarged")
    fake_mtimes[cbz] = nil
    os.execute("rm -rf " .. dir)
end)

test("CoverCache: failures and crashes are remembered, and an older cache is wiped", function()
    local dir = tmpDir("failed")
    local covers, log = dir .. "/covers", {}
    writeStoredZip(dir .. "/bad.cbz", { { name = "001.jpg", data = "\255\216\255\224" .. string.rep("x", 90) } })
    local card, opts = { type = "book", path = dir .. "/bad.cbz" }, { skip_document_registry = true }
    writeFile(covers .. "/0123456789abcdef.jpg", "full size cover of the first version")
    writeFile(covers .. "/_index.lua", "return {}")

    local cache = CoverCache.new({ covers_dir = covers, renderer = fakeRenderer(log) })
    assertEq(exists(covers .. "/0123456789abcdef.jpg"), false, "covers from the old schema removed")
    assertEq(cache:resolveCover(card, opts), nil, "no cover")
    assertEq(cache:resolveCover(card, opts), nil, "still none")
    assertEq(log.decoded, 1, "tried only once")
    cache:flushIndex()
    cache = CoverCache.new({ covers_dir = covers, renderer = fakeRenderer(log) })
    local __, pending = cache:resolveCover(card, { cache_only = true })
    assertEq(pending, nil, "not even after a restart")
    fake_mtimes[card.path] = 1800000001
    __, pending = cache:resolveCover(card, { cache_only = true })
    assertEq(pending, true, "until the file changes")

    writeFile(covers .. "/_extracting", CoverCache.keyForFile(card.path) .. "\n")
    cache = CoverCache.new({ covers_dir = covers, renderer = fakeRenderer(log) })
    __, pending = cache:resolveCover(card, { cache_only = true })
    assertEq(pending, nil, "a file that took the app down is not opened again")
    fake_mtimes[card.path] = nil
    os.execute("rm -rf " .. dir)
end)

test("CoverCache: EPUB asks the document engine first, then the cover declared in the OPF", function()
    local dir = tmpDir("epub")
    local epub, log = dir .. "/libro.epub", {}
    writeStoredZip(epub, {
        { name = "META-INF/container.xml", data = '<container><rootfiles><rootfile full-path="OPS/b.opf"/></rootfiles></container>' },
        { name = "OPS/b.opf", data = '<package><metadata><meta name="cover" content="c"/></metadata><manifest><item id="l" href="cover_publisher_logo.png"/><item id="c" href="img/z.png"/></manifest></package>' },
        { name = "OPS/cover_publisher_logo.png", data = fakePng(100, 50) },
        { name = "OPS/img/z.png", data = fakePng(800, 1200) },
    })
    local renderer, opened, engine_cover = fakeRenderer(log), 0, true
    package.loaded["document/documentregistry"] = {
        registry = {},
        openDocument = function()
            opened = opened + 1
            return {
                getCoverPageImage = function() return engine_cover and renderer:renderImageData(fakePng(1000, 2000)) end,
                close = function() end,
            }
        end,
    }
    local cache = CoverCache.new({ covers_dir = dir .. "/covers", renderer = renderer })
    local card = { type = "book", path = epub }
    local ok, err = pcall(function()
        assert(cache:resolveCover(card, {}))
        assertEq(opened, 1, "engine first"); assertEq(log.written, "270x540", "engine cover")
        engine_cover = false
        assert(cache:resolveCover(card, { force = true }))
        assertEq(opened, 2, "engine tried"); assertEq(log.written, "360x540", "then the OPF cover, not the logo")
        assertEq(exists(dir .. "/covers/_extracting"), false, "crash marker removed")
        assertEq(log.alive, 0, "bitmaps freed")
    end)
    package.loaded["document/documentregistry"] = nil
    os.execute("rm -rf " .. dir)
    assert(ok, err)
end)

--------------------------------------------------------------------------------
-- UI text
--------------------------------------------------------------------------------
local function readSource(rel)
    local fh = assert(io.open(plugin_root .. "/" .. rel, "rb"))
    local src = fh:read("*a")
    fh:close()
    return src
end

test("L10n: every UI string of the plugin has a Spanish translation with the same placeholders", function()
    local checked = 0
    for _, rel in ipairs(ALL_PLUGIN_FILES) do
        if rel ~= "lib_common/l10n.lua" then
            local src = readSource(rel):gsub("\n%s*%-%-[^\n]*", "")
            local function check(literal)
                local msgid = assert(loadstring('return "' .. literal .. '"'))()
                local es = L10n.ES[msgid]
                checked = checked + 1
                if not es then error(string.format("untranslated string in %s: %q", rel, msgid)) end
                for n = 1, 9 do
                    assertEq(es:find("%" .. n, 1, true) ~= nil, msgid:find("%" .. n, 1, true) ~= nil,
                        "placeholder %" .. n .. " of " .. msgid)
                end
            end
            for __, pattern in ipairs({
                '%f[%w_]_%(%s*"(.-[^\\])"', '%f[%w_]T%(%s*"(.-[^\\])"', 'L10n%.t%(%s*"(.-[^\\])"',
                'L10n%.template%(%s*"(.-[^\\])"', 'label_key%s*=%s*"(.-)"',
            }) do
                for literal in src:gmatch(pattern) do check(literal) end
            end
            -- Text given to a widget without going through the translation function
            for __, field in ipairs({ "text", "title", "title_text", "ok_text", "cancel_text", "input_hint", "description" }) do
                local literal = src:match("[^%w_]" .. field .. '%s*=%s*"(%a[^"]+)"')
                if literal then error(string.format("%s: %s = %q is not translatable", rel, field, literal)) end
            end
        end
    end
    assert(checked > 90, "the scan found the strings (" .. checked .. ")")
    assertEq(L10n.ES["Untitled"], "Sin título", "Untitled")
end)

test("UI: no emoji or symbol glyphs, icons come from KOReader's SVG files", function()
    for _, rel in ipairs(ALL_PLUGIN_FILES) do
        local line_no = 0
        for line in (readSource(rel) .. "\n"):gmatch("(.-)\n") do
            line_no = line_no + 1
            -- 4-byte UTF-8 (emoji), U+2300-U+27BF (symbols, dingbats, shapes), U+21BA/U+21BB (reload arrows)
            local bad = line:find("\240") or line:find("\226[\140-\158]") or line:find("\226\134[\186\187]")
            if bad then error(string.format("symbol glyph at %s:%d: %s", rel, line_no, line)) end
        end
    end
end)

test("Series labels: clean Vol. / Cap. wording and no repeated status", function()
    G_reader_settings = { readSetting = function(_, k) return k == "language" and "es" or nil end }
    local ok, err = pcall(function()
        local function label(name)
            return SeriesGrouper.shortLabel(select(2, SeriesGrouper.group({ makeMangaFile("/m/S/" .. name, "/m") }))[1].items[1])
        end
        assertEq(label("S Vol. 03.cbz"), "Vol. 3", "volume")
        assertEq(label("S Cap. 010.5.cbz"), "Cap. 10.5", "chapter")
        assertEq(label("S Vol. 2 Cap. 7.cbz"), "Vol. 2 · Cap. 7", "both")
    end)
    G_reader_settings = nil
    assert(ok, err)
end)

--------------------------------------------------------------------------------
-- Stubbed KOReader UI
--------------------------------------------------------------------------------
local function withStubs(fn)
    local env = { tasks = {}, shown = {}, events = {}, actions = {}, dirty = {} }
    local saved_modules, saved_path = {}, package.path
    function env.stub(name, mod)
        if saved_modules[name] == nil then saved_modules[name] = package.loaded[name] or false end
        package.loaded[name] = mod
        return mod
    end
    local Widget = {}
    Widget.__index = Widget
    function Widget:extend(o)
        o = setmetatable(o or {}, self)
        o.__index = o
        return o
    end
    function Widget:new(o)
        o = self:extend(o)
        if o.init then o:init() end
        return o
    end
    function Widget:getSize() return self.dimen or { w = self.width or 10, h = self.height or 10 } end
    function Widget:copy()
        local o = setmetatable({}, getmetatable(self))
        for k, v in pairs(self) do o[k] = v end
        return o
    end
    function Widget:combine() return self end
    function Widget:free() end
    function Widget:update() end
    function Widget:resetLayout() end
    function Widget:clear() for i = #self, 1, -1 do self[i] = nil end end
    env.Widget = Widget

    env.stub("device", { screen = {
        scaleBySize = function(_, n) return math.floor(n) end,
        getWidth = function() return 1072 end,
        getHeight = function() return 1448 end,
    } })
    env.stub("ffi/blitbuffer", {})
    env.stub("ui/font", { getFace = function() return {} end })
    env.stub("ui/event", { new = function(_, name, ...) return { name = name, args = { ... } } end })
    env.stub("ui/time", { now = function() return os.clock() * 1000 end, ms = function(n) return n end })
    env.stub("logger", { dbg = function() end, info = function() end, warn = function() end, err = function() end })
    env.stub("ui/trapper", { wrap = function(_, f) f() end, info = function() return true end, clear = function() end })
    env.stub("dispatcher", { registerAction = function(_, name, spec) env.actions[name] = spec end })
    local UIManager = env.stub("ui/uimanager", {
        show = function(_, w) env.shown[#env.shown + 1] = w end,
        close = function(_, w)
            for i = #env.shown, 1, -1 do
                if env.shown[i] == w then table.remove(env.shown, i) end
            end
            if w.onCloseWidget then w:onCloseWidget() end
        end,
        setDirty = function(_, _w, f) env.dirty[#env.dirty + 1] = type(f) == "function" and { f() } or { f } end,
        scheduleIn = function(_, _delay, f) env.tasks[#env.tasks + 1] = f end,
        nextTick = function(_, f) env.tasks[#env.tasks + 1] = f end,
        unschedule = function(_, f)
            for i = #env.tasks, 1, -1 do
                if env.tasks[i] == f then table.remove(env.tasks, i) end
            end
        end,
        broadcastEvent = function(_, ev) env.events[#env.events + 1] = ev.name end,
        getTopmostVisibleWidget = function() return env.shown[#env.shown] end,
    })
    env.UIManager = UIManager
    function env.tick() -- run what is scheduled now, not what that schedules
        local tasks = env.tasks
        env.tasks = {}
        for _, f in ipairs(tasks) do f() end
        return #tasks
    end
    for _, name in ipairs({
        "geometry", "gesturerange", "widget/button", "widget/buttondialog", "widget/confirmbox",
        "widget/container/centercontainer", "widget/container/framecontainer", "widget/container/inputcontainer",
        "widget/container/leftcontainer", "widget/container/topcontainer", "widget/container/widgetcontainer",
        "widget/doublespinwidget", "widget/horizontalgroup", "widget/horizontalspan", "widget/iconbutton",
        "widget/iconwidget", "widget/imagewidget", "widget/infomessage", "widget/inputdialog", "widget/linewidget",
        "widget/pathchooser", "widget/progresswidget", "widget/spinwidget", "widget/textboxwidget",
        "widget/textviewer", "widget/textwidget", "widget/titlebar", "widget/verticalgroup", "widget/verticalspan",
    }) do
        env.stub("ui/" .. name, Widget:extend{})
    end
    local Menu = env.stub("ui/widget/menu", Widget:extend{ page = 1 })
    function Menu:init()
        self.show_parent, self.title_bar = self, self.custom_title_bar
        self.dimen = Widget:new{ w = 1072, h = 1448 }
        self.inner_dimen, self.item_group, self.content_group = self.dimen, Widget:new{}, Widget:new{}
        self.page_info, self.return_button = Widget:new{}, Widget:new{}
        self.page = 1
        self:_recalculateDimen()
        if self.item_table.current then self.page = self:getPageNumber(self.item_table.current) end
        self:updateItems(1)
    end
    function Menu:updatePageInfo() end
    function Menu:onCloseWidget() end
    function Menu:onClose() UIManager:close(self) end
    function Menu:onGotoPage(page) self.page = page; self:updateItems(1) end
    function Menu:switchItemTable(title, items, itemnumber, _match, subtitle)
        self.title, self.subtitle = title, subtitle or self.subtitle
        self.item_table = items
        if itemnumber ~= -1 then self.page = 1 end
        self:updateItems(1)
    end

    -- Fresh UI modules, bound to these stubs
    for _, rel in ipairs(ALL_PLUGIN_FILES) do
        local name = rel:match("^(lib_ui/.*)%.lua$")
        if name then env.stub(name, nil) end
    end
    local ok, err = pcall(fn, env)
    package.path = saved_path
    for name, mod in pairs(saved_modules) do package.loaded[name] = mod or nil end
    G_reader_settings = nil
    assert(ok, err)
end

local function loadMain()
    -- Same as PluginLoader: package.path only has the plugin while main.lua is being loaded
    return assert(loadfile(plugin_root .. "/main.lua"))()
end

test("Cover job: placeholders first, one cover per tick, cancelled on page change and close", function()
    withStubs(function(env)
        local LibraryGridMenu = require("lib_ui/grid_menu")
        local dir = tmpDir("job")
        local cover = dir .. "/cover.png"
        writeFile(cover, fakePng(360, 540))
        local extracted, entries = {}, {}
        for i = 1, 14 do
            entries[i] = {
                title = "Serie " .. i,
                -- 3 is already known to have no cover, 2 is found not to have one
                peek_cover = function() return nil, i ~= 3 and not (i == 2 and extracted[2]) end,
                resolve_cover = function() extracted[#extracted + 1] = i; return i ~= 2 and cover or nil end,
            }
        end
        local closed, flushed = 0, 0
        local menu = LibraryGridMenu:new{
            item_table = entries,
            on_closed = function() closed = closed + 1 end,
            on_covers_done = function() flushed = flushed + 1 end,
        }
        env.UIManager:show(menu)
        assertEq(menu.page_num, 3, "3x2 by default: 14 items in 3 pages")
        assertEq(menu.dithered, true, "color waveform")
        assertEq(env.dirty[1][3], true, "dithered refresh")
        assertEq(#extracted, 0, "nothing extracted while building the page")
        env.tick()
        assertEq(#extracted, 1, "one per tick")
        assertEq(entries[1].cover_path, cover, "kept for this session")
        env.tick()
        assertEq(menu.layout[1][2].cover.has_image, false, "no cover: placeholder stays")

        env.shown[#env.shown + 1] = {} -- a dialog on top
        env.tick()
        assertEq(#extracted, 2, "paused under a dialog")
        env.shown[#env.shown] = nil

        menu:onGotoPage(2)
        assertEq(#env.tasks, 1, "job of page 1 cancelled")
        env.tick()
        assertEq(extracted[3], 7, "page 2 starts with its own covers")
        while env.tick() > 0 do end
        assertEq(#extracted, 8, "6 covers of page 2, one of them already counted")
        assert(flushed >= 1, "cache index saved at the end")

        menu:onGotoPage(1)
        while env.tick() > 0 do end
        assertEq(table.concat(extracted, ",", 9), "4,5,6", "back on page 1: only what was missing, failures not retried")

        menu:onGotoPage(3)
        assertEq(#env.tasks, 1, "working on page 3")
        env.UIManager:close(menu)
        assertEq(#env.tasks, 0, "cancelled on close"); assertEq(closed, 1, "close hook")
        os.execute("rm -rf " .. dir)
    end)
end)

test("Browser: opens on a tab with content, visible search and filter, ways out of empty pages, restored state", function()
    withStubs(function(env)
        local dir = tmpDir("browser")
        G_reader_settings = { readSetting = function(_, k) return k == "language" and "es" or nil end }
        local s = Settings.open({ store = {} })
        s:set("default_tab", "completed")
        local index = LibraryIndex.open({ path = dir .. "/idx" })
        for i = 1, 9 do
            index:putRecord(makeMangaFile(string.format("/m/%s/%s Vol. 1.cbz", ("abcdefghi"):sub(i, i):rep(7), ("abcdefghi"):sub(i, i):rep(7)), "/m"))
        end
        index:putRecord(makeBookFile("/l/Dune.epub"))
        local opened, scans = nil, 0
        local plugin = {
            settings = s, index = index, cover_cache = CoverCache.new({ covers_dir = dir .. "/covers", renderer = false }),
            openBookFile = function(_, path) opened = path end,
            startBackgroundScan = function() scans = scans + 1; return true end,
            cancelBackgroundScan = function() end,
            isScanDue = function() return false end,
        }
        local LibraryBrowser = require("lib_ui/library_browser")
        LibraryBrowser.show(plugin)
        local menu = env.shown[1]
        assertEq(#menu.item_table, 10, "empty tab replaced by Todo")
        assertEq(menu.subtitle, "10 elementos • Ordenar por: Reciente", "subtitle")
        assertEq(scans, 1, "background scan on open")
        assert(menu.on_search, "search button in the title bar")
        LibraryBrowser.show(plugin)
        assertEq(#env.shown, 1, "never opened twice")

        local entry
        for _, e in ipairs(menu.item_table) do if e.title == "Dune" then entry = e end end
        assertEq(entry.format_badge, "EPUB", "format on books"); assertEq(entry.status_badge, nil, "no badge for unread")
        assertEq(menu.item_table[1].format_badge, nil, "no format on manga"); assertEq(menu.item_table[1].subtitle, "1 volumen", "no repetition")
        entry.callback()
        assertEq(opened, "/l/Dune.epub", "book opened")

        menu.search_callback("nada de nada")
        assertEq(#menu.item_table, 0, "no results")
        assertEq(menu.empty_state().buttons[1].text, "Limpiar búsqueda", "way out of a search")
        menu.empty_state().buttons[1].callback()
        assertEq(#menu.item_table, 10, "search cleared")

        menu:onGotoPage(2)
        menu.item_table[8].callback()
        assertEq(#env.shown, 2, "series view on top")
        local state = LibraryBrowser.captureState()
        assertEq(state.page, 2, "page"); assert(state.series.path, "series")
        LibraryBrowser.closeAll()
        assertEq(#env.shown, 0, "nothing left on the window stack"); assertEq(LibraryBrowser.captureState(), nil, "closed")

        state.search = ""
        LibraryBrowser.show(plugin, state)
        assertEq(#env.shown, 2, "browser and series reopened"); assertEq(env.shown[1].page, 2, "same page")
        assertEq(scans, 1, "no new scan right after a book")
        LibraryBrowser.closeAll({})
        assertEq(#env.shown, 2, "another plugin instance does not close it")
        LibraryBrowser.closeAll(plugin)

        s:set("default_tab", "all")
        LibraryBrowser.show(plugin, { tab = "books", search = "aaaaaaa", page = 1 })
        assertEq(env.shown[1].empty_state().buttons[2].text, "Ver todo", "way out of an empty tab")
        env.shown[1].search_callback("aaaaaaa")
        assertEq(#env.shown[1].item_table, 1, "found in another tab")
        LibraryBrowser.closeAll()
        os.execute("rm -rf " .. dir)
    end)
end)

test("Covers: page shaped and cut only at the bottom, with a filter chip or a tall header too", function()
    withStubs(function(env)
        local LibraryGridMenu = require("lib_ui/grid_menu")
        local dir = tmpDir("framing")
        local cover = dir .. "/cover.png"
        writeFile(cover, fakePng(360, 540))
        local heights = {}
        for _, banner_h in ipairs({ 0, 90, 170, 330 }) do
            local menu = LibraryGridMenu:new{
                item_table = { { title = "One Piece", cover_path = cover } },
                top_banner_builder = function() return env.Widget:new{ dimen = { w = 1072, h = banner_h } } end,
            }
            local box = menu.layout[1][1].cover
            local ratio = box.width / box.height
            assert(ratio >= 0.61 and ratio <= 0.69, "banner " .. banner_h .. ": ratio " .. ratio)
            assert(box.height < menu.item_height, "fits in its row")
            assertEq(box.has_image, true, "image")
            assertEq(box[1].center_y_ratio, 0, "aligned to the top")
            heights[#heights + 1] = menu.item_height
        end
        assert(heights[1] > heights[2] and heights[2] > heights[3] and heights[3] > heights[4], "rows follow the banner")
        os.execute("rm -rf " .. dir)
    end)
end)

test("Settings dialog: shows the folders and the start screen really in use", function()
    withStubs(function(env)
        local global = { language = "es", home_dir = "/tmp", start_with = "library" }
        G_reader_settings = {
            readSetting = function(_, k) return global[k] end,
            saveSetting = function(_, k, v) global[k] = v end,
        }
        local saved_defaults = Settings.DEFAULT_FOLDERS
        Settings.DEFAULT_FOLDERS = {}
        local s = Settings.open({ store = {} })
        local plugin = { settings = s, cover_cache = { getStats = function() return { files = 0, bytes = 0 } end } }
        local SettingsMenu = require("lib_ui/settings_menu")
        local function button(text)
            for _, row in ipairs(env.shown[#env.shown].buttons) do
                if row[1].text:find(text, 1, true) then return row[1] end
            end
            error("no button " .. text)
        end
        SettingsMenu.showSettingsDialog(plugin)
        assertEq(button("Carpetas").text, "Carpetas de biblioteca: 1", "the home folder counts")
        assertEq(button("Abrir al iniciar").checked_func(), true, "KOReader starts with the library")
        button("Abrir al iniciar").callback()
        assertEq(button("Abrir al iniciar").checked_func(), false, "turned off for real")
        assertEq(global.start_with, "filemanager", "also in KOReader's own setting")
        button("Abrir al iniciar").callback()
        assertEq(button("Abrir al iniciar").checked_func(), true, "and on again")
        global.start_with = "history"
        button("Abrir al iniciar").callback()
        assertEq(global.start_with, "history", "another start screen is left alone")
        Settings.DEFAULT_FOLDERS = saved_defaults
    end)
end)

test("Browser: one tap to Komga while it is enabled, and removable Unread / Completed filters", function()
    withStubs(function(env)
        local dir = tmpDir("komga_tab")
        G_reader_settings = { readSetting = function(_, k) return k == "language" and "es" or nil end }
        local s = Settings.open({ store = {} })
        local index = LibraryIndex.open({ path = dir .. "/idx" })
        index:putRecord(makeBookFile("/l/Dune.epub"))
        local plugin = {
            ui = { komga = {} }, settings = s, index = index,
            cover_cache = CoverCache.new({ covers_dir = dir .. "/covers", renderer = false }),
            startBackgroundScan = function() return true end,
            cancelBackgroundScan = function() end,
        }
        local LibraryBrowser = require("lib_ui/library_browser")
        -- Tappable boxes of the banner by label, and their labels in order
        local function boxes()
            local found, labels = {}, {}
            local function walk(w)
                if type(w) ~= "table" then return end
                if w.callback and w.content then
                    local label = w.content.text or w.content[1].text
                    found[label] = w
                    labels[#labels + 1] = label
                    return
                end
                for _, child in ipairs(w) do walk(child) end
            end
            walk(env.shown[1]._active_banner)
            return found, table.concat(labels, "|")
        end

        LibraryBrowser.show(plugin)
        local found, labels = boxes()
        assertEq(labels, "Todo|Libros|Manga|Leyendo|Komga", "top bar")
        found["Komga"].callback()
        assertEq(env.events[#env.events], "KomgaBrowse", "Komga told to open")
        assertEq(#env.shown, 1, "library still below, to come back to")

        env.shown[1].onLeftButtonTap()
        assertEq(env.shown[2].title, "Opciones de Biblioteca", "title of the menu")
        local unread
        for _, row in ipairs(env.shown[2].buttons) do
            for _, b in ipairs(row) do if b.text == "No leídos" then unread = b end end
        end
        unread.callback()
        assertEq(#env.shown, 1, "menu closed"); assertEq(s:get("default_tab"), "unread", "filter on")
        found, labels = boxes()
        local chip = "Filtro: «No leídos» · 1 resultado"
        assertEq(labels, "Todo|Libros|Manga|Leyendo|Komga|" .. chip, "active filter in sight")
        found[chip].callback()
        assertEq(s:get("default_tab"), "all", "filter off")
        LibraryBrowser.closeAll()

        plugin.ui.komga = nil
        LibraryBrowser.show(plugin)
        assertEq(select(2, boxes()), "Todo|Libros|Manga|Leyendo", "nothing to tap when Komga is disabled")
        LibraryBrowser.closeAll()
        os.execute("rm -rf " .. dir)
    end)
end)

test("main.lua: menu entry, startup, live progress, manga mode and return to the library", function()
    withStubs(function(env)
        local dir = tmpDir("main")
        env.stub("datastorage", {
            getSettingsDir = function() return dir .. "/settings" end,
            getCacheDir = function() return dir .. "/cache" end,
        })
        local store = { open_on_startup = true }
        env.stub("luasettings", { open = function() return {
            readSetting = function(_, k) return store[k] end,
            saveSetting = function(_, k, v) store[k] = v end,
            flush = function() end,
        } end })
        local manga, book = dir .. "/Manga/Serie/Serie 1.cbz", dir .. "/Libros/b.epub"
        writeFile(manga, "x"); writeFile(book, "x")
        store.folders = { { path = dir .. "/Manga", kind = "manga" }, { path = dir .. "/Libros", kind = "books" } }
        local reader_opened, fm_shown = nil, nil
        env.stub("apps/reader/readerui", { showReader = function(_, f) reader_opened = f end })
        env.stub("apps/filemanager/filemanager", { showFiles = function(_, d, f) fm_shown = f end })
        env.stub("document/documentregistry", { hasProvider = function(_, f) return not f:find("xyz$") end })
        -- PluginLoader events reach the plugin as methods
        local function fileManager()
            local items, post = {}, {}
            return { menu = { registerToMainMenu = function(_, p) p:addToMainMenu(items) end }, items = items, post = post,
                registerPostInitCallback = function(_, f) post[#post + 1] = f end }
        end
        local function boot(Plugin, ui)
            local plugin = Plugin:new{ ui = ui }
            for _, f in ipairs(ui.post or {}) do f() end
            local shown = #env.shown
            env.tick()
            return plugin, #env.shown > shown
        end
        local function reader(file, settings, percent)
            local ui = {
                document = { file = file }, manga = { manga_mode = false }, toggled = false,
                doc_settings = { readSetting = function(_, k) return settings[k] end },
                view = { footer = { percent_finished = percent } },
            }
            function ui.handleEvent(_, ev) if ev.name == "ToggleMangaMode" then ui.toggled = ev.args[1] end end
            function ui.onClose() ui.closed = true end
            return ui
        end

        -- "Start with last document": closing it must not open the library
        local Plugin = loadMain()
        boot(Plugin, reader(book, {}, 0))
        local __, opened = boot(Plugin, fileManager())
        assertEq(opened, false, "exit not hijacked")

        -- Normal start with "open on startup"
        Plugin = loadMain()
        local ui = fileManager()
        local plugin
        plugin, opened = boot(Plugin, ui)
        assertEq(opened, true, "opened on startup, without ui.file_chooser")
        plugin:showBrowser()
        assertEq(#env.shown, 1, "only once")
        for _ = 1, 50 do env.tick() end
        assertEq(plugin.index:getFileCount(), 2, "background scan filled the empty index")
        assertEq(#env.shown[1].item_table, 2, "and the browser")

        -- Menu entry
        local item = ui.items.preader_library
        assertEq(item.sub_item_table_func or item.sub_item_table, nil, "no submenu")
        plugin:onCloseWidget()
        assertEq(#env.shown, 0, "closed with its file manager")
        item.callback()
        assertEq(#env.shown, 1, "tap opens the library")
        env.shown[1]:onClose()
        item.hold_callback()
        assertEq(#env.shown, 1, "hold opens the settings"); env.shown = {}
        assert(env.actions.preader_open_library and env.actions.preader_scan_library, "dispatcher actions")

        -- Unknown and missing files keep the library open
        plugin:showBrowser()
        plugin:openBookFile(dir .. "/missing.cbz")
        writeFile(dir .. "/a.xyz", "x"); plugin:openBookFile(dir .. "/a.xyz")
        assertEq(reader_opened, nil, "nothing opened"); assertEq(#env.shown, 3, "library and two messages")
        env.shown[3], env.shown[2] = nil, nil

        -- Open a manga from the library
        plugin:openBookFile(manga)
        assertEq(reader_opened, manga, "opened"); assertEq(#env.shown, 0, "library closed first")
        assertEq(env.events[#env.events], "SetupShowReader", "custom menus told to close")
        local rd = reader(manga, { percent_finished = 0.1, summary = { status = "reading" } }, 0.75)
        local rd_plugin = boot(Plugin, rd)
        rd_plugin:onReaderReady()
        assertEq(rd.toggled, true, "right to left on first open")
        rd_plugin:onCloseDocument()
        assertEq(rd_plugin.index:getRecord(manga).percent_finished, 0.75, "live percentage, not the stale 0.1")
        __, opened = boot(Plugin, fileManager())
        assertEq(opened, true, "back to the library")
        env.shown[1]:onClose()
        __, opened = boot(Plugin, fileManager())
        assertEq(opened, false, "only right after the book")

        -- The reader's own choice and books are respected
        plugin:openBookFile(manga)
        rd = reader(manga, { manga_mode = false }, 0); boot(Plugin, rd):onReaderReady()
        assertEq(rd.toggled, false, "manga mode turned off by the user")
        rd = reader(book, {}, 0); rd_plugin = boot(Plugin, rd); rd_plugin:onReaderReady()
        assertEq(rd.toggled, false, "not for books")

        -- "Show in file manager" over an open book
        rd_plugin:openInFileManager(manga)
        assertEq(rd.closed, true, "book closed first"); assertEq(fm_shown, manga, "then the folder")
        __, opened = boot(Plugin, fileManager())
        assertEq(opened, false, "without coming back to the library")
        os.execute("rm -rf " .. dir)
    end)
end)

test("_meta.lua: no deprecated name field", function()
    local meta = assert(loadfile(plugin_root .. "/_meta.lua"))()
    assertEq(meta.name, nil, "name")
    assert(meta.fullname and meta.description, "fullname and description")
end)

--------------------------------------------------------------------------------
-- The same file inside the real runtime
--------------------------------------------------------------------------------
local function shellQuote(str) return "'" .. str:gsub("'", "'\\''") .. "'" end

local real = require("libs/libkoreader-lfs").realpath
local runtime = os.getenv("PREADER_RUNTIME") or (real(repo_root) .. "/../build_cache/linux_runtime/lib/koreader")
if not exists(runtime .. "/setupkoenv.lua") or not exists(runtime .. "/luajit") then
    print("[SKIP] Runtime tests (SQLite, real image scaling): no KOReader runtime at " .. runtime)
else
    local home = tmpDir("ko_home")
    local pipe = io.popen(string.format("cd %s && KO_HOME=%s SDL_VIDEODRIVER=offscreen EMULATE_READER_W=1072 EMULATE_READER_H=1448 "
        .. "./luajit %s %s --runtime 2>&1; echo exit:$?", shellQuote(runtime), shellQuote(home),
        shellQuote(real(arg[0])), shellQuote(real(repo_root))))
    local output = pipe:read("*a")
    pipe:close()
    os.execute("rm -rf " .. home)
    for line in output:gmatch("[^\n]+") do
        if line:find("^%[PASS%]") then passed = passed + 1 end
        if line:find("^%[FAIL%]") then failed = failed + 1 end
        if line:find("^%[[PF]A[SI][SL]%]") or line:find("[BENCH]", 1, true) then print(line) end
    end
    if not output:find("Test Summary", 1, true) then
        failed = failed + 1
        print("[FAIL] Runtime tests did not finish:\n" .. output:sub(-2000))
    end
end

finish()
