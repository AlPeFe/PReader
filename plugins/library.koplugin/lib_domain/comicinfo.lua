-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Lightweight Safe ZIP Peeker for ComicInfo.xml & First Cover Image
-- Reads ZIP Central Directory safely with strict entry/size guardrails (no zip-bomb amplification,
-- no path traversal, no XXE/entity expansion). Supports Stored (0) and Deflate (8 via zlib FFI).

local ok_ffi, ffi = pcall(require, "ffi")

local ComicInfo = {}

ComicInfo.MAX_CD_BYTES = 2 * 1024 * 1024     -- 2 MB central directory cap
ComicInfo.MAX_ENTRIES = 2000                  -- max ZIP entries inspected
ComicInfo.MAX_XML_BYTES = 64 * 1024           -- 64 KB ComicInfo.xml / OPF cap
ComicInfo.MAX_OPF_BYTES = 512 * 1024          -- 512 KB EPUB package document cap
ComicInfo.MAX_COVER_BYTES = 8 * 1024 * 1024   -- 8 MB cover image extraction cap
ComicInfo.MAX_COVER_PIXELS = 40 * 1000 * 1000 -- 40 MP decoded image cap (decompression bomb guard)

local IMAGE_EXTS = {
    jpg = true,
    jpeg = true,
    png = true,
    webp = true,
    gif = true,
}

-- Lazy-initialized zlib FFI binding for raw DEFLATE (method 8) decompression.
local zlib_lib = nil
local zlib_init_tried = false

local function getZlib()
    if zlib_init_tried then return zlib_lib end
    zlib_init_tried = true
    if not ok_ffi or not ffi then return nil end
    local ok_def = pcall(function()
        ffi.cdef[[
            typedef struct z_stream_s {
                const unsigned char *next_in;
                unsigned int avail_in;
                unsigned long total_in;
                unsigned char *next_out;
                unsigned int avail_out;
                unsigned long total_out;
                const char *msg;
                void *state;
                void *zalloc;
                void *zfree;
                void *opaque;
                int data_type;
                unsigned long adler;
                unsigned long reserved;
            } preader_z_stream;
            const char *zlibVersion(void);
            int inflateInit2_(preader_z_stream *strm, int windowBits, const char *version, int stream_size);
            int inflate(preader_z_stream *strm, int flush);
            int inflateEnd(preader_z_stream *strm);
        ]]
    end)
    if not ok_def then return nil end
    for _, name in ipairs({ "z", "libz.so.1", "libz.so" }) do
        local ok_load, lib = pcall(ffi.load, name)
        if ok_load and lib then
            zlib_lib = lib
            return zlib_lib
        end
    end
    return nil
end

-- Safe bounded raw DEFLATE decompression (prevents zip-bomb expansion beyond `max_out_bytes`).
local function inflateRaw(compressed, expected_size, max_out_bytes)
    local lib = getZlib()
    if not lib then return nil, "zlib unavailable" end
    if type(compressed) ~= "string" or #compressed == 0 then
        return nil, "empty compressed buffer"
    end
    local limit = math.min(tonumber(max_out_bytes) or ComicInfo.MAX_COVER_BYTES, ComicInfo.MAX_COVER_BYTES)
    if expected_size and expected_size > limit then
        return nil, "uncompressed size exceeds limit"
    end
    local buf_size = math.min(limit, math.max(1024, (expected_size or (#compressed * 4)) + 64))
    local out_buf = ffi.new("unsigned char[?]", buf_size)
    local strm = ffi.new("preader_z_stream")
    strm.next_in = ffi.cast("const unsigned char *", compressed)
    strm.avail_in = #compressed
    strm.next_out = out_buf
    strm.avail_out = buf_size

    local ver = lib.zlibVersion()
    local ret = lib.inflateInit2_(strm, -15, ver, ffi.sizeof("preader_z_stream"))
    if ret ~= 0 then
        return nil, "inflateInit2 failed"
    end

    local chunks = {}
    local total = 0
    local ok_done = false
    while true do
        strm.next_out = out_buf
        strm.avail_out = buf_size
        ret = lib.inflate(strm, 0) -- Z_NO_FLUSH
        local produced = buf_size - strm.avail_out
        if produced > 0 then
            total = total + produced
            if total > limit then
                lib.inflateEnd(strm)
                return nil, "inflated data exceeds safety limit"
            end
            chunks[#chunks + 1] = ffi.string(out_buf, produced)
        end
        if ret == 1 then -- Z_STREAM_END
            ok_done = true
            break
        elseif ret ~= 0 then -- error or Z_BUF_ERROR
            break
        end
        if strm.avail_in == 0 and produced == 0 then
            break
        end
    end
    lib.inflateEnd(strm)
    if not ok_done then
        return nil, "inflate incomplete"
    end
    return table.concat(chunks)
end

local function u16(s, pos)
    local b1, b2 = s:byte(pos, pos + 1)
    if not b2 then return 0 end
    return b1 + b2 * 256
end

local function u32(s, pos)
    local b1, b2, b3, b4 = s:byte(pos, pos + 3)
    if not b4 then return 0 end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

local function isSafeArchiveEntryName(name)
    if type(name) ~= "string" or name == "" or name:find("%z") then return false end
    if name:sub(1, 1) == "/" or name:sub(1, 1) == "\\" then return false end
    if name == ".." or name:find("^%.%.[/\\]") or name:find("[/\\]%.%.[/\\]") or name:find("[/\\]%.%.$") then
        return false
    end
    return true
end

-- List entries from a ZIP file's Central Directory (bounded, read-only).
function ComicInfo.listZipEntries(zip_path)
    if type(zip_path) ~= "string" or zip_path == "" then
        return nil, "invalid zip path"
    end
    local fh, err = io.open(zip_path, "rb")
    if not fh then return nil, err end

    local file_size = fh:seek("end") or 0
    if file_size < 22 then
        fh:close()
        return nil, "file too small for zip"
    end

    local tail_len = math.min(file_size, 65535 + 22)
    fh:seek("set", file_size - tail_len)
    local tail = fh:read(tail_len)
    if not tail then
        fh:close()
        return nil, "cannot read zip tail"
    end

    -- Locate End of Central Directory (PK\005\006) searching backward
    local eocd_pos = nil
    for i = #tail - 21, 1, -1 do
        if tail:byte(i) == 0x50 and tail:byte(i + 1) == 0x4B
            and tail:byte(i + 2) == 0x05 and tail:byte(i + 3) == 0x06 then
            local comment_len = u16(tail, i + 20)
            if i + 21 + comment_len <= #tail then
                eocd_pos = i
                break
            end
        end
    end
    if not eocd_pos then
        fh:close()
        return nil, "zip EOCD not found"
    end

    local total_entries = u16(tail, eocd_pos + 10)
    local cd_size = u32(tail, eocd_pos + 12)
    local cd_offset = u32(tail, eocd_pos + 16)

    if cd_size == 0 or cd_size > ComicInfo.MAX_CD_BYTES or cd_offset + cd_size > file_size then
        fh:close()
        return nil, "zip central directory out of bounds"
    end

    fh:seek("set", cd_offset)
    local cd = fh:read(cd_size)
    fh:close()
    if not cd or #cd < cd_size then
        return nil, "truncated central directory"
    end

    local entries = {}
    local pos = 1
    local count = 0
    local max_n = math.min(total_entries, ComicInfo.MAX_ENTRIES)
    while pos + 45 <= #cd and count < max_n do
        if cd:byte(pos) ~= 0x50 or cd:byte(pos + 1) ~= 0x4B
            or cd:byte(pos + 2) ~= 0x01 or cd:byte(pos + 3) ~= 0x02 then
            break
        end
        local method = u16(cd, pos + 10)
        local comp_size = u32(cd, pos + 20)
        local uncomp_size = u32(cd, pos + 24)
        local name_len = u16(cd, pos + 28)
        local extra_len = u16(cd, pos + 30)
        local comment_len = u16(cd, pos + 32)
        local local_offset = u32(cd, pos + 42)
        local name = cd:sub(pos + 46, pos + 45 + name_len)

        pos = pos + 46 + name_len + extra_len + comment_len
        count = count + 1

        if isSafeArchiveEntryName(name) and name:sub(-1) ~= "/" then
            entries[#entries + 1] = {
                name = name,
                method = method,
                comp_size = comp_size,
                uncomp_size = uncomp_size,
                local_offset = local_offset,
            }
        end
    end

    return entries
end

-- Safely read one ZIP entry's uncompressed bytes (with strict size limit).
function ComicInfo.readZipEntry(zip_path, entry, max_bytes)
    if type(entry) ~= "table" then return nil, "invalid entry" end
    local limit = tonumber(max_bytes) or ComicInfo.MAX_XML_BYTES
    if entry.uncomp_size > limit or entry.comp_size > limit then
        return nil, "entry exceeds size limit"
    end
    if entry.method ~= 0 and entry.method ~= 8 then
        return nil, "unsupported zip compression method"
    end

    local fh, err = io.open(zip_path, "rb")
    if not fh then return nil, err end

    fh:seek("set", entry.local_offset)
    local lfh = fh:read(30)
    if not lfh or #lfh < 30 or lfh:sub(1, 4) ~= "PK\003\004" then
        fh:close()
        return nil, "invalid local file header"
    end
    local name_len = u16(lfh, 27)
    local extra_len = u16(lfh, 29)
    fh:seek("set", entry.local_offset + 30 + name_len + extra_len)
    local raw = fh:read(entry.comp_size)
    fh:close()

    if not raw or #raw ~= entry.comp_size then
        return nil, "truncated zip entry payload"
    end

    if entry.method == 0 then
        return raw
    end
    return inflateRaw(raw, entry.uncomp_size, limit)
end

local function utf8Char(code)
    if not code or code < 32 or code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF) then return "" end
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 64), 0x80 + code % 64)
    elseif code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 4096), 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
    end
    return string.char(0xF0 + math.floor(code / 262144), 0x80 + math.floor(code / 4096) % 64,
        0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
end

local XML_ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

-- Safe XML entity unescape in a single pass (predefined and numeric entities only, no expansion attacks).
local function unescapeXml(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("&(#?[xX]?%w+);", function(ent)
        local hex = ent:match("^#[xX](%x+)$")
        if hex then return utf8Char(tonumber(hex, 16)) end
        local dec = ent:match("^#(%d+)$")
        if dec then return utf8Char(tonumber(dec)) end
        return XML_ENTITIES[ent]
    end))
end

local function extractXmlTag(xml, tag)
    -- Match <Tag>value</Tag> or <Tag attr="...">value</Tag>
    local val = xml:match("<" .. tag .. "%f[%s>]%s*[^>]*>(.-)</" .. tag .. "%s*>")
    if not val then return nil end
    val = unescapeXml(val):gsub("^%s+", ""):gsub("%s+$", "")
    if val == "" then return nil end
    return val
end

-- Parse ComicInfo.xml content string into a structured metadata table.
function ComicInfo.parseXml(xml)
    if type(xml) ~= "string" or xml == "" or #xml > ComicInfo.MAX_XML_BYTES then
        return nil
    end
    local series = extractXmlTag(xml, "Series")
    local volume = extractXmlTag(xml, "Volume")
    local number = extractXmlTag(xml, "Number")
    local title = extractXmlTag(xml, "Title")
    local writer = extractXmlTag(xml, "Writer")
    local year = extractXmlTag(xml, "Year")
    if not series and not volume and not number and not title then
        return nil
    end
    return {
        series = series,
        volume = volume and tonumber(volume) or nil,
        number = number and tonumber(number) or nil,
        number_raw = number,
        title = title,
        writer = writer,
        year = year and tonumber(year) or nil,
    }
end

-- Peek `ComicInfo.xml` inside a CBZ archive (safe, bounded, returns nil if absent or invalid).
function ComicInfo.readFromCbz(cbz_path)
    local entries = ComicInfo.listZipEntries(cbz_path)
    if not entries then return nil end
    local target = nil
    for _, e in ipairs(entries) do
        local low = e.name:lower()
        if low == "comicinfo.xml" or low:match("/comicinfo%.xml$") then
            -- Prefer root-level ComicInfo.xml
            if not target or #e.name < #target.name then
                target = e
            end
        end
    end
    if not target then return nil end
    local xml = ComicInfo.readZipEntry(cbz_path, target, ComicInfo.MAX_XML_BYTES)
    if not xml then return nil end
    return ComicInfo.parseXml(xml)
end

local function findEntry(entries, name)
    for _, e in ipairs(entries) do
        if e.name == name then return e end
    end
    return nil
end

local function xmlAttr(tag, name)
    local v = tag:match("%f[%w]" .. name .. '%s*=%s*"([^"]*)"') or tag:match("%f[%w]" .. name .. "%s*=%s*'([^']*)'")
    return v and unescapeXml(v) or nil
end

-- Resolve an href relative to the OPF document into a ZIP entry name.
local function resolveHref(opf_name, href)
    href = href:gsub("[#?].*$", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    local parts = {}
    for seg in ((opf_name:match("^(.*/)") or "") .. href):gmatch("[^/]+") do
        if seg == ".." then
            parts[#parts] = nil
        elseif seg ~= "." then
            parts[#parts + 1] = seg
        end
    end
    return table.concat(parts, "/")
end

-- Read title, author and declared cover from an EPUB package document (bounded, never expands entities).
function ComicInfo.readEpubPackage(epub_path, entries)
    entries = entries or ComicInfo.listZipEntries(epub_path)
    if not entries then return nil end
    local container = findEntry(entries, "META-INF/container.xml")
    local xml = container and ComicInfo.readZipEntry(epub_path, container, ComicInfo.MAX_XML_BYTES)
    local opf_name = xml and xml:match("<[%w:]*rootfile%s[^>]*full%-path%s*=%s*[\"']([^\"']+)[\"']")
    local opf_entry = opf_name and findEntry(entries, unescapeXml(opf_name))
    local opf = opf_entry and ComicInfo.readZipEntry(epub_path, opf_entry, ComicInfo.MAX_OPF_BYTES)
    if not opf then return nil end

    local authors = {}
    for value in opf:gmatch("<dc:creator[^>]*>(.-)</dc:creator%s*>") do
        value = unescapeXml(value):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
        if value ~= "" and #authors < 3 then authors[#authors + 1] = value end
    end

    -- EPUB 3 marks the cover with properties="cover-image", EPUB 2 with <meta name="cover" content="id"/>
    local cover_id, cover_href
    for tag in opf:gmatch("<[%w:]*meta%s[^>]*>") do
        if xmlAttr(tag, "name") == "cover" then
            cover_id = xmlAttr(tag, "content")
            break
        end
    end
    for tag in opf:gmatch("<[%w:]*item%s[^>]*>") do
        local props = " " .. (xmlAttr(tag, "properties") or "") .. " "
        if props:find(" cover-image ", 1, true) then
            cover_href = xmlAttr(tag, "href")
            break
        elseif cover_id and xmlAttr(tag, "id") == cover_id then
            cover_href = xmlAttr(tag, "href")
        end
    end

    local title = extractXmlTag(opf, "dc:title")
    return {
        title = title and title:gsub("%s+", " ") or nil,
        author = #authors > 0 and table.concat(authors, ", ") or nil,
        cover_name = cover_href and resolveHref(opf_entry.name, cover_href) or nil,
    }
end

-- Natural key for sorting archive image pages (0001.jpg < 0002.jpg < 0010.jpg).
local function naturalKey(s)
    return (tostring(s or ""):lower():gsub("%d+", function(d)
        return string.format("%08d", tonumber(d) or 0)
    end))
end

-- Verify image bytes start with a valid JPEG, PNG, WebP, or GIF signature.
function ComicInfo.detectImageFormat(bytes)
    if type(bytes) ~= "string" or #bytes < 12 then return nil end
    if bytes:byte(1) == 0xFF and bytes:byte(2) == 0xD8 and bytes:byte(3) == 0xFF then
        return "jpg"
    elseif bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
        return "png"
    elseif bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
        return "webp"
    elseif bytes:sub(1, 6) == "GIF87a" or bytes:sub(1, 6) == "GIF89a" then
        return "gif"
    end
    return nil
end

-- Read image dimensions from the header alone. Returns `width, height`, or nil when unknown.
function ComicInfo.imageDimensions(bytes)
    local fmt = ComicInfo.detectImageFormat(bytes)
    local function be16(pos)
        local a, b = bytes:byte(pos, pos + 1)
        return b and a * 256 + b or nil
    end
    if fmt == "png" and #bytes >= 24 then
        return be16(17) * 65536 + be16(19), be16(21) * 65536 + be16(23)
    elseif fmt == "gif" then
        return u16(bytes, 7), u16(bytes, 9)
    elseif fmt == "jpg" then
        local pos = 3
        while pos + 8 <= #bytes do
            if bytes:byte(pos) ~= 0xFF then return nil end
            local marker = bytes:byte(pos + 1)
            if marker == 0xFF then
                pos = pos + 1 -- fill byte
            elseif marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
                return be16(pos + 7), be16(pos + 5)
            else
                pos = pos + 2 + be16(pos + 2)
            end
        end
    elseif fmt == "webp" and #bytes >= 30 then
        local kind = bytes:sub(13, 16)
        if kind == "VP8X" then
            return 1 + u16(bytes, 25) + bytes:byte(27) * 65536, 1 + u16(bytes, 28) + bytes:byte(30) * 65536
        elseif kind == "VP8 " then
            return u16(bytes, 27) % 16384, u16(bytes, 29) % 16384
        elseif kind == "VP8L" then
            local bits = u32(bytes, 22)
            return 1 + bits % 16384, 1 + math.floor(bits / 16384) % 16384
        end
    end
    return nil
end

-- Extract the first/cover image bytes from a CBZ or EPUB archive safely.
-- Returns `bytes, ext` or `nil, err`.
function ComicInfo.extractCoverImage(archive_path)
    local entries, err = ComicInfo.listZipEntries(archive_path)
    if not entries then return nil, err end

    local is_epub = archive_path:lower():sub(-5) == ".epub"
    local candidates = {}
    -- The cover declared by the book itself beats any filename guess ("cover_publisher_logo.png"...)
    local opf = is_epub and ComicInfo.readEpubPackage(archive_path, entries) or nil
    local declared_cover = opf and opf.cover_name or nil

    for _, e in ipairs(entries) do
        local low = e.name:lower()
        local base = low:match("([^/]+)$") or low
        if not low:find("^__macosx/") and base:sub(1, 1) ~= "." then
            local ext = base:match("%.([^%.]+)$")
            if ext and IMAGE_EXTS[ext] and e.uncomp_size > 0 and e.uncomp_size <= ComicInfo.MAX_COVER_BYTES then
                local priority = 50
                if e.name == declared_cover then
                    priority = 1
                elseif base:find("cover", 1, true) then
                    priority = 10
                elseif low:find("cover", 1, true) then
                    priority = 20
                elseif is_epub and (low:find("title", 1, true) or low:find("front", 1, true)) then
                    priority = 30
                end
                candidates[#candidates + 1] = {
                    entry = e,
                    priority = priority,
                    nat = naturalKey(e.name),
                }
            end
        end
    end

    if #candidates == 0 then
        return nil, "no image entries in archive"
    end

    table.sort(candidates, function(a, b)
        if a.priority ~= b.priority then return a.priority < b.priority end
        return a.nat < b.nat
    end)

    -- Try top 3 candidates in case the first is unreadable/unsupported method
    local tries = math.min(3, #candidates)
    for i = 1, tries do
        local bytes = ComicInfo.readZipEntry(archive_path, candidates[i].entry, ComicInfo.MAX_COVER_BYTES)
        if bytes then
            local fmt = ComicInfo.detectImageFormat(bytes)
            if fmt then
                return bytes, fmt
            end
        end
    end

    return nil, "failed to extract valid cover image"
end

return ComicInfo
