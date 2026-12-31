-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Optional AVIF/HEIF/JXL Server-Side Converter -> Atomic STORE CBZ
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local Converter = {}

local UNSUPPORTED_MEDIA_TYPES = {
    ["image/avif"] = true,
    ["image/avif-sequence"] = true,
    ["image/heif"] = true,
    ["image/heic"] = true,
    ["image/jxl"] = true,
}

local MEDIA_TYPE_TO_EXT = {
    ["image/jpeg"] = "jpg",
    ["image/jpg"] = "jpg",
    ["image/pjpeg"] = "jpg",
    ["image/png"] = "png",
    ["image/x-png"] = "png",
    ["image/webp"] = "webp",
    ["image/gif"] = "gif",
    ["image/bmp"] = "bmp",
    ["image/tiff"] = "tif",
    ["image/jp2"] = "jp2",
}

local function normalizeMediaType(mt)
    if type(mt) ~= "string" then return nil end
    local clean = mt:match("^%s*([^;%s]+)")
    return clean and clean:lower() or nil
end

function Converter.isUnsupportedPageType(media_type)
    local norm = normalizeMediaType(media_type)
    return norm ~= nil and UNSUPPORTED_MEDIA_TYPES[norm] == true
end

function Converter.isConvertibleBook(book)
    if type(book) ~= "table" or type(book.id) ~= "string" or book.id == "" then
        return false
    end
    local profile = type(book.mediaProfile) == "string" and book.mediaProfile:upper() or ""
    if profile == "PDF" or profile == "EPUB" then
        return false
    end
    local mt = normalizeMediaType(book.mediaType)
    if mt == "application/pdf" or mt == "application/epub+zip" then
        return false
    end
    local ext = type(book.extension) == "string" and book.extension:lower() or ""
    if ext == ".pdf" or ext == ".epub" then
        return false
    end
    return true
end

function Converter.toCbzPath(dest_path)
    if type(dest_path) ~= "string" then return dest_path end
    if dest_path:sub(-4):lower() == ".cbz" then return dest_path end
    if dest_path:match("%.[^/%.]+$") then
        return (dest_path:gsub("%.[^/%.]+$", ".cbz"))
    end
    return dest_path .. ".cbz"
end

local function pageExtension(page, convert_format, content_type)
    if convert_format == "jpeg" then return "jpg" end
    if convert_format == "png" then return "png" end
    local ct = normalizeMediaType(content_type)
    if ct and MEDIA_TYPE_TO_EXT[ct] then return MEDIA_TYPE_TO_EXT[ct] end
    local mt = type(page) == "table" and normalizeMediaType(page.mediaType) or nil
    if mt and MEDIA_TYPE_TO_EXT[mt] then return MEDIA_TYPE_TO_EXT[mt] end
    if type(page) == "table" and type(page.fileName) == "string" then
        local ext = page.fileName:match("%.([A-Za-z0-9]+)$")
        if ext then return ext:lower() end
    end
    return "jpg"
end

-- Check Komga pages endpoint to see if this comic contains AVIF/HEIF/JXL pages needing conversion.
function Converter.needsConversion(client, book, target_format)
    if target_format ~= "jpeg" and target_format ~= "png" then
        return false
    end
    if not client or not Converter.isConvertibleBook(book) then
        return false
    end
    local pages, err = client:getBookPages(book.id)
    if not pages or #pages == 0 then
        return false, err
    end
    local unsupported = 0
    for _, p in ipairs(pages) do
        if Converter.isUnsupportedPageType(p.mediaType) then
            unsupported = unsupported + 1
        end
    end
    if unsupported == 0 then
        return false
    end
    return true, pages, unsupported
end

-- Download pages (converting unsupported ones server-side via ?convert=jpeg|png) and pack into
-- an uncompressed STORE .cbz using `ffi/archiver`, writing atomically to `dest_cbz .. ".part"` first.
function Converter.downloadAsStoreCbz(client, book_id, pages, target_format, dest_path, opts)
    opts = opts or {}
    if type(pages) ~= "table" or #pages == 0 then
        return nil, "no pages to convert"
    end
    local Archiver = opts.archiver
    if not Archiver then
        local ok_arch, mod = pcall(require, "ffi/archiver")
        if not ok_arch or type(mod) ~= "table" or not mod.Writer then
            return nil, "ffi/archiver unavailable"
        end
        Archiver = mod
    end

    local final_cbz = Converter.toCbzPath(dest_path)
    local part_path = final_cbz .. ".part"

    local ordered = {}
    for idx, p in ipairs(pages) do
        ordered[idx] = { page = p, number = tonumber(p.number) or idx, idx = idx }
    end
    table.sort(ordered, function(a, b)
        if a.number ~= b.number then return a.number < b.number end
        return a.idx < b.idx
    end)

    local cbz = Archiver.Writer:new()
    if not cbz:open(part_path, "zip") then
        os.remove(part_path)
        return nil, cbz.err or "failed to open CBZ writer"
    end
    if cbz.setZipCompression then
        pcall(cbz.setZipCompression, cbz, "store")
    end

    local digits = math.max(4, #tostring(#ordered))
    local mtime = os.time()
    local total_bytes = 0

    for i, entry in ipairs(ordered) do
        if opts.is_cancelled and opts.is_cancelled() then
            pcall(cbz.close, cbz)
            os.remove(part_path)
            return nil, "cancelled"
        end
        local page = entry.page
        local convert = Converter.isUnsupportedPageType(page.mediaType) and target_format or nil
        local img_bytes, dl_err, ct = client:downloadBookPage(book_id, entry.number, convert)
        if not img_bytes then
            pcall(cbz.close, cbz)
            os.remove(part_path)
            return nil, dl_err or ("failed to download page " .. tostring(entry.number))
        end
        local ext = pageExtension(page, convert, ct)
        local entry_name = string.format("%0" .. digits .. "d.%s", i, ext)
        if not cbz:addFileFromMemory(entry_name, img_bytes, mtime) then
            local w_err = cbz.err or ("failed writing page " .. tostring(entry.number))
            pcall(cbz.close, cbz)
            os.remove(part_path)
            return nil, w_err
        end
        total_bytes = total_bytes + #img_bytes
        if opts.on_progress then
            local keep = opts.on_progress(i, #ordered, total_bytes)
            if keep == false then
                pcall(cbz.close, cbz)
                os.remove(part_path)
                return nil, "cancelled"
            end
        end
    end

    cbz:close()

    -- Verify ZIP magic header before atomic rename
    local fh = io.open(part_path, "rb")
    if not fh then
        os.remove(part_path)
        return nil, "converted archive missing"
    end
    local magic = fh:read(4)
    local size = fh:seek("end") or 0
    fh:close()
    if size <= 0 or magic ~= "PK\003\004" then
        os.remove(part_path)
        return nil, "converted archive failed ZIP magic validation"
    end

    local ok_rn, rn_err = os.rename(part_path, final_cbz)
    if not ok_rn then
        os.remove(part_path)
        return nil, "rename failed: " .. tostring(rn_err)
    end
    return final_cbz
end

return Converter
