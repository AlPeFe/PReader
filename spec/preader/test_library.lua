#!/usr/bin/env luajit
-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library ("Biblioteca Visual") — Comprehensive Stress, Accuracy & Security Suite
-- Runs standalone under plain `luajit`: `luajit PReader/spec/preader/test_library.lua PReader`

local ffi = require("ffi")

local repo_root = arg[1]
if not repo_root or repo_root == "" then
    local script_path = arg[0] or "spec/preader/test_library.lua"
    local script_dir = script_path:match("^(.*)/[^/]+$") or "."
    repo_root = script_dir:gsub("/spec/preader$", "")
    if repo_root == script_dir then repo_root = "." end
end

local plugin_root = repo_root .. "/plugins/library.koplugin"
package.path = plugin_root .. "/?.lua;" .. package.path

--------------------------------------------------------------------------------
-- Minimal POSIX FFI `lfs` shim for real filesystem tests under standalone LuaJIT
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
]]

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

package.preload["libs/libkoreader-lfs"] = makeLfsShim
package.preload["lfs"] = makeLfsShim
package.loaded["gettext"] = function(s) return s end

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
    assertEq(s:get("grid_rows"), 3, "default grid_rows")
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
    local tmp_dir = "/tmp/preader_lib_zip_test_" .. tostring(os.time())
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
    local base_dir = "/tmp/preader_lib_scan_test_" .. tostring(os.time())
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
    local base = "/tmp/preader_lib_cover_test_" .. tostring(os.time())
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
    "lib_storage/library_index.lua",
    "lib_storage/cover_cache.lua",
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

test("PluginLoader boot simulation: main.lua loads, restores package.path, and initializes in FileManager & ReaderUI modes", function()
    local saved_path = package.path
    local stub_mods = {}
    local function stub(name, mod)
        stub_mods[name] = package.loaded[name]
        package.loaded[name] = mod
    end

    local fake_screen = {
        scaleBySize = function(_, n) return n end,
        getWidth = function() return 1072 end,
        getHeight = function() return 1448 end,
    }
    local function makeWidgetClass()
        local cls = {}
        cls.__index = cls
        function cls:extend(o)
            o = o or {}
            setmetatable(o, self)
            o.__index = o
            return o
        end
        function cls:new(o)
            o = o or {}
            setmetatable(o, self)
            if o.init then o:init() end
            return o
        end
        return cls
    end
    local registered_actions = {}
    local next_ticks = {}

    stub("device", { screen = fake_screen, home_dir = "/tmp" })
    stub("ffi/blitbuffer", {
        COLOR_WHITE = 1, COLOR_BLACK = 0, COLOR_GRAY = 2,
        COLOR_LIGHT_GRAY = 3, COLOR_DARK_GRAY = 4, COLOR_GRAY_E = 5,
    })
    stub("ui/geometry", makeWidgetClass())
    stub("ui/gesturerange", makeWidgetClass())
    stub("ui/font", { getFace = function() return {} end })
    stub("ui/uimanager", {
        show = function() end,
        close = function() end,
        setDirty = function() end,
        nextTick = function(_, fn) next_ticks[#next_ticks + 1] = fn end,
    })
    stub("ui/trapper", { wrap = function(_, fn) fn() end, info = function() end, clear = function() end })
    stub("logger", { dbg = function() end, info = function() end, warn = function() end, err = function() end })
    stub("dispatcher", {
        registerAction = function(_, name, spec) registered_actions[name] = spec end,
    })
    stub("datastorage", {
        getSettingsDir = function() return "/tmp/preader_boot_sim_settings" end,
        getCacheDir = function() return "/tmp/preader_boot_sim_cache" end,
        getDataDir = function() return "/tmp/preader_boot_sim_data" end,
    })
    stub("luasettings", {
        open = function()
            local store = {}
            return {
                readSetting = function(_, k) return store[k] end,
                saveSetting = function(_, k, v) store[k] = v end,
                flush = function() end,
            }
        end,
    })
    for _, wname in ipairs({
        "ui/widget/container/widgetcontainer",
        "ui/widget/container/centercontainer",
        "ui/widget/container/framecontainer",
        "ui/widget/container/inputcontainer",
        "ui/widget/horizontalgroup",
        "ui/widget/horizontalspan",
        "ui/widget/verticalgroup",
        "ui/widget/verticalspan",
        "ui/widget/imagewidget",
        "ui/widget/linewidget",
        "ui/widget/menu",
        "ui/widget/textboxwidget",
        "ui/widget/textwidget",
        "ui/widget/textviewer",
        "ui/widget/button",
        "ui/widget/buttondialog",
        "ui/widget/confirmbox",
        "ui/widget/infomessage",
        "ui/widget/inputdialog",
        "ui/widget/pathchooser",
        "ui/widget/spinwidget",
    }) do
        stub(wname, makeWidgetClass())
    end

    -- Simulate exact PluginLoader behavior: prepend plugin_root, load main.lua, then RESTORE package.path!
    package.path = plugin_root .. "/?.lua;" .. saved_path
    local VisualLibrary = assert(loadfile(plugin_root .. "/main.lua"))()
    package.path = saved_path

    -- 1. FileManager mode (ui.document == nil, ui.file_chooser ~= nil)
    local fm_menu_items = {}
    local fm_plugin = VisualLibrary:new{
        ui = {
            file_chooser = {},
            menu = {
                registerToMainMenu = function(_, p) p:addToMainMenu(fm_menu_items) end,
            },
        },
    }
    assert(fm_menu_items.preader_library ~= nil, "Registered menu_items.preader_library in FileManager")
    assert(type(fm_menu_items.preader_library.sub_item_table_func()) == "table", "Settings submenu builds cleanly after package.path restore")
    assert(registered_actions.preader_open_library ~= nil, "Dispatcher registered preader_open_library")
    assert(registered_actions.preader_scan_library ~= nil, "Dispatcher registered preader_scan_library")

    -- 2. ReaderUI mode (ui.document ~= nil, ui.file_chooser == nil)
    local rd_menu_items = {}
    local rd_plugin = VisualLibrary:new{
        ui = {
            document = { file = "/tmp/nonexistent.cbz" },
            menu = {
                registerToMainMenu = function(_, p) p:addToMainMenu(rd_menu_items) end,
            },
        },
    }
    assert(rd_menu_items.preader_library ~= nil, "Registered menu_items.preader_library in ReaderUI")
    rd_plugin:onCloseDocument() -- must not crash

    -- Restore package.loaded
    for k, prev in pairs(stub_mods) do
        package.loaded[k] = prev
    end
end)

test("Multi-page covers: LibraryGridMenu resolves & displays covers across Page 1, Page 2, Page 3 (Grid & List) without re-extracting on flip-back", function()
    local saved_path = package.path
    local stub_mods = {}
    local function stub(name, mod)
        stub_mods[name] = package.loaded[name]
        package.loaded[name] = mod
    end

    local fake_screen = {
        scaleBySize = function(_, n) return n end,
        getWidth = function() return 1072 end,
        getHeight = function() return 1448 end,
    }
    local function makeWidgetClass()
        local cls = {}
        cls.__index = cls
        function cls:extend(o)
            o = o or {}
            setmetatable(o, self)
            o.__index = o
            return o
        end
        function cls:new(o)
            o = o or {}
            setmetatable(o, self)
            if o.init then o:init() end
            return o
        end
        function cls:getSize() return { w = self.w or 100, h = self.h or 40 } end
        function cls:copy() return { w = self.w or 1072, h = self.h or 1448, combine = function(a) return a end } end
        function cls:clear()
            for i = #self, 1, -1 do self[i] = nil end
        end
        function cls:resetLayout() end
        function cls:updatePageInfo() end
        return cls
    end

    local rendered_cover_files = {}
    local ImageWidgetStub = makeWidgetClass()
    function ImageWidgetStub:init()
        rendered_cover_files[#rendered_cover_files + 1] = self.file
    end

    stub("device", { screen = fake_screen, home_dir = "/tmp" })
    stub("ffi/blitbuffer", {
        COLOR_WHITE = 1, COLOR_BLACK = 0, COLOR_GRAY = 2,
        COLOR_LIGHT_GRAY = 3, COLOR_DARK_GRAY = 4, COLOR_GRAY_E = 5,
    })
    stub("ui/geometry", makeWidgetClass())
    stub("ui/gesturerange", makeWidgetClass())
    stub("ui/font", { getFace = function() return {} end })
    stub("ui/uimanager", { show = function() end, close = function() end, setDirty = function() end })
    for _, wname in ipairs({
        "ui/widget/container/widgetcontainer",
        "ui/widget/container/centercontainer",
        "ui/widget/container/framecontainer",
        "ui/widget/container/inputcontainer",
        "ui/widget/horizontalgroup",
        "ui/widget/horizontalspan",
        "ui/widget/verticalgroup",
        "ui/widget/verticalspan",
        "ui/widget/linewidget",
        "ui/widget/menu",
        "ui/widget/textboxwidget",
        "ui/widget/textwidget",
    }) do
        stub(wname, makeWidgetClass())
    end
    stub("ui/widget/imagewidget", ImageWidgetStub)

    -- Create 21 genuine CBZ series files (3 grid pages at 3x3 = 9 + 9 + 3)
    local base_dir = "/tmp/preader_lib_multipage_test_" .. tostring(os.time())
    local manga_dir = base_dir .. "/Manga"
    local covers_dir = base_dir .. "/covers"
    PathUtil.ensureDir(manga_dir)
    PathUtil.ensureDir(covers_dir)

    local fake_jpg = "\255\216\255\224\000\016JFIF\000\001\001\000\000\001\000\001\000\000"
    local cache = CoverCache.new({ covers_dir = covers_dir, max_mb = 16, max_files = 100 })
    local resolve_calls = {}
    local item_table = {}
    local created_paths = {}

    for i = 1, 21 do
        local sdir = string.format("%s/Series %02d", manga_dir, i)
        PathUtil.ensureDir(sdir)
        local cbz = string.format("%s/Cap 01.cbz", sdir)
        writeStoredZip(cbz, {
            { name = "001.jpg", data = fake_jpg .. string.format("SERIES_%02d", i) },
        })
        created_paths[#created_paths + 1] = cbz

        local card = {
            type = "series",
            id = string.format("series_%02d", i),
            title = string.format("Series %02d", i),
            primary_dir = sdir,
            representative_path = cbz,
            format_badge = "MANGA",
        }
        resolve_calls[i] = 0
        item_table[i] = {
            text = card.title,
            title = card.title,
            format_badge = "MANGA",
            resolve_cover = function()
                resolve_calls[i] = resolve_calls[i] + 1
                return cache:resolveCover(card, { skip_document_registry = true })
            end,
        }
    end

    -- Load LibraryGridMenu fresh under stubs
    local prev_gm = package.loaded["lib_ui/grid_menu"]
    package.loaded["lib_ui/grid_menu"] = nil
    package.path = plugin_root .. "/?.lua;" .. saved_path
    local LibraryGridMenu = require("lib_ui/grid_menu")
    package.path = saved_path

    local menu = LibraryGridMenu:new{
        item_table = item_table,
        view_mode = "grid",
        columns = 3,
        grid_rows = 3,
        list_rows = 7,
        page = 1,
        inner_dimen = { w = 1072, h = 1448 },
        item_group = makeWidgetClass():new{},
        content_group = makeWidgetClass():new{},
        is_borderless = true,
        no_title = true,
    }

    -- Page 1 (items 1..9)
    rendered_cover_files = {}
    menu.page = 1
    menu:updateItems(1)
    assertEq(menu.page_num, 3, "21 items at 3x3 = 3 pages")
    assertEq(#rendered_cover_files, 9, "Page 1 rendered 9 covers")
    for i = 1, 9 do
        assertEq(resolve_calls[i], 1, "Page 1 item resolved once: " .. i)
        assert(item_table[i].cover_path ~= nil, "Page 1 item cover_path populated: " .. i)
    end
    for i = 10, 21 do
        assertEq(resolve_calls[i], 0, "Page 2/3 items not yet resolved on Page 1: " .. i)
    end

    -- Page 2 (items 10..18)
    rendered_cover_files = {}
    menu.page = 2
    menu:updateItems(1)
    assertEq(#rendered_cover_files, 9, "Page 2 rendered 9 covers")
    for i = 10, 18 do
        assertEq(resolve_calls[i], 1, "Page 2 item resolved once: " .. i)
        assert(item_table[i].cover_path ~= nil, "Page 2 item cover_path populated: " .. i)
        assert(io.open(item_table[i].cover_path, "rb") ~= nil, "Page 2 cover exists on disk: " .. i)
    end

    -- Page 3 (items 19..21)
    rendered_cover_files = {}
    menu.page = 3
    menu:updateItems(1)
    assertEq(#rendered_cover_files, 3, "Page 3 rendered remaining 3 covers")
    for i = 19, 21 do
        assertEq(resolve_calls[i], 1, "Page 3 item resolved once: " .. i)
        assert(item_table[i].cover_path ~= nil, "Page 3 item cover_path populated: " .. i)
    end

    -- Flip back to Page 1 -> ZERO re-extractions (memoized cover_path reused!)
    rendered_cover_files = {}
    menu.page = 1
    menu:updateItems(1)
    assertEq(#rendered_cover_files, 9, "Page 1 flip-back still renders all 9 covers")
    for i = 1, 9 do
        assertEq(resolve_calls[i], 1, "Page 1 item NOT re-extracted on flip-back: " .. i)
    end

    -- Switch to List view on Page 2 (items 8..14 at 7 rows/page) -> renders all 7 covers!
    rendered_cover_files = {}
    menu.view_mode = "list"
    menu.page = 2
    menu:updateItems(1)
    assertEq(#rendered_cover_files, 7, "List view Page 2 renders all 7 covers")

    -- Cleanup
    cache:clear()
    for _, p in ipairs(created_paths) do os.remove(p) end
    package.loaded["lib_ui/grid_menu"] = prev_gm
    for k, prev in pairs(stub_mods) do
        package.loaded[k] = prev
    end
end)

--------------------------------------------------------------------------------
-- Summary
--------------------------------------------------------------------------------
print(string.format("\nVisual Cover Library Test Summary: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
