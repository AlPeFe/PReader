-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Hardened Path Sanitizer & Containment Guard
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local PathUtil = {}

-- Illegal on FAT32/exFAT (Kobo) and POSIX path separators + control chars (incl. NUL).
local ILLEGAL = '[\\/:%*%?"<>|%z%c]'

-- Default maximum single filename/folder component length in UTF-8 bytes.
PathUtil.MAX_COMPONENT_BYTES = 180

-- FAT32 / Windows reserved device names (case-insensitive, bare or before a dot).
local RESERVED_NAMES = {
    CON = true, PRN = true, AUX = true, NUL = true,
    COM1 = true, COM2 = true, COM3 = true, COM4 = true, COM5 = true,
    COM6 = true, COM7 = true, COM8 = true, COM9 = true,
    LPT1 = true, LPT2 = true, LPT3 = true, LPT4 = true, LPT5 = true,
    LPT6 = true, LPT7 = true, LPT8 = true, LPT9 = true,
}

local VALID_COVER_KINDS = {
    series = true,
    book = true,
    collection = true,
    readlist = true,
}

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

-- Clamp a string to at most `max_bytes` without slicing in the middle of a UTF-8 sequence.
function PathUtil.clampUtf8Bytes(str, max_bytes)
    max_bytes = max_bytes or PathUtil.MAX_COMPONENT_BYTES
    if type(str) ~= "string" or #str <= max_bytes then
        return str or ""
    end
    if max_bytes <= 0 then return "" end
    local i = max_bytes
    -- Walk back while pointing to a UTF-8 continuation byte (10xxxxxx = 0x80..0xBF)
    while i > 0 do
        local b = str:byte(i)
        if b < 0x80 then
            -- ASCII byte completes cleanly at i
            return str:sub(1, i)
        elseif b >= 0xC0 then
            -- Leading byte of a multi-byte sequence: check if the full sequence fits
            local seq_len = 1
            if b >= 0xF0 then
                seq_len = 4
            elseif b >= 0xE0 then
                seq_len = 3
            elseif b >= 0xC0 then
                seq_len = 2
            end
            if i + seq_len - 1 <= max_bytes then
                return str:sub(1, i + seq_len - 1)
            else
                return str:sub(1, i - 1)
            end
        end
        i = i - 1
    end
    return ""
end

-- Check whether a component base name (before first dot) is a FAT32/Windows reserved name.
function PathUtil.isReservedName(name)
    if type(name) ~= "string" or name == "" then return false end
    local base = name:match("^([^%.]+)") or name
    return RESERVED_NAMES[base:upper()] == true
end

-- Hardened FAT32 + POSIX single path component sanitizer.
-- Never returns "", ".", "..", reserved device names, NUL bytes, path separators, or > max_bytes.
function PathUtil.sanitizeComponent(name, max_bytes)
    max_bytes = max_bytes or PathUtil.MAX_COMPONENT_BYTES
    if type(name) ~= "string" or name == "" then
        return "_"
    end
    -- Strip NUL bytes explicitly first, then replace illegal chars with space
    local out = name:gsub("%z", ""):gsub(ILLEGAL, " ")
    out = out:gsub("%s+", " ")
    out = out:gsub("^[%.%s]+", "")
    out = out:gsub("[%.%s]+$", "")

    if out == "" or out == "." or out == ".." then
        return "_"
    end

    if PathUtil.isReservedName(out) then
        out = "_" .. out
    end

    out = PathUtil.clampUtf8Bytes(out, max_bytes)
    -- Re-trim trailing dots/spaces that clamping might have exposed
    out = out:gsub("[%.%s]+$", "")
    if out == "" or out == "." or out == ".." then
        return "_"
    end
    if PathUtil.isReservedName(out) then
        out = "_" .. out
        out = PathUtil.clampUtf8Bytes(out, max_bytes)
    end
    return out
end

-- Lexically normalize a POSIX path: collapse slashes, resolve '.' and '..', reject NUL bytes.
function PathUtil.normalizePath(path)
    if type(path) ~= "string" or path == "" or path:find("%z") then
        return nil, "invalid path"
    end
    local normalized = path:gsub("\\", "/")
    local is_abs = normalized:sub(1, 1) == "/"
    local parts = {}
    for seg in normalized:gmatch("[^/]+") do
        if seg == "." then
            -- skip
        elseif seg == ".." then
            if #parts > 0 and parts[#parts] ~= ".." then
                parts[#parts] = nil
            elseif not is_abs then
                parts[#parts + 1] = ".."
            end
        else
            parts[#parts + 1] = seg
        end
    end
    local joined = table.concat(parts, "/")
    if is_abs then
        return "/" .. joined
    end
    return joined == "" and "." or joined
end

-- Resolve realpath on existing prefixes when lfs.realpath is available; fallback to lexical normalization.
function PathUtil.canonicalize(path)
    local norm, err = PathUtil.normalizePath(path)
    if not norm then return nil, err end
    local lfs = tryLfs()
    if lfs and type(lfs.realpath) == "function" then
        local real = lfs.realpath(norm)
        if type(real) == "string" and real ~= "" then
            return PathUtil.normalizePath(real)
        end
        -- Walk up to the deepest existing ancestor so symlinks on base_dir are resolved
        local tail = {}
        local cur = norm
        while cur and cur ~= "/" and cur ~= "." do
            local parent, leaf = cur:match("^(.*)/([^/]+)$")
            if not leaf then break end
            table.insert(tail, 1, leaf)
            cur = (parent == "" and "/") or parent
            local anc = lfs.realpath(cur)
            if type(anc) == "string" and anc ~= "" then
                local combined = anc
                if combined:sub(-1) ~= "/" then combined = combined .. "/" end
                return PathUtil.normalizePath(combined .. table.concat(tail, "/"))
            end
        end
    end
    return norm
end

-- Strictly check whether `candidate` resides inside (or equals) `base_dir`.
-- Rejects NUL bytes, path traversal ('..'), and sibling prefix tricks (/books_evil vs /books).
function PathUtil.isWithinBaseDir(base_dir, candidate)
    if type(base_dir) ~= "string" or type(candidate) ~= "string" then
        return false, "path must be a string"
    end
    if base_dir == "" or candidate == "" or base_dir:find("%z") or candidate:find("%z") then
        return false, "empty or null-containing path"
    end
    local c_base, b_err = PathUtil.canonicalize(base_dir)
    if not c_base then return false, b_err end
    local c_cand, c_err = PathUtil.canonicalize(candidate)
    if not c_cand then return false, c_err end

    -- Strip trailing slash except for root "/"
    if c_base ~= "/" then c_base = c_base:gsub("/+$", "") end
    if c_cand ~= "/" then c_cand = c_cand:gsub("/+$", "") end

    if c_cand == c_base then
        return true, c_cand
    end
    local prefix = (c_base == "/") and "/" or (c_base .. "/")
    if c_cand:sub(1, #prefix) == prefix then
        return true, c_cand
    end
    return false, "path escapes base directory"
end

-- Safely join raw segments under `base_dir`, rejecting traversal, leading slashes, and NUL bytes.
function PathUtil.safeJoin(base_dir, ...)
    if type(base_dir) ~= "string" or base_dir == "" or base_dir:find("%z") then
        return nil, "invalid base directory"
    end
    local segs = { ... }
    local path = base_dir:gsub("/+$", "")
    for _, seg in ipairs(segs) do
        if type(seg) ~= "string" or seg == "" then
            return nil, "empty path segment"
        end
        if seg:find("%z") then
            return nil, "null byte in path segment"
        end
        if seg:sub(1, 1) == "/" or seg:sub(1, 1) == "\\" then
            return nil, "absolute path segment rejected"
        end
        if seg == ".." or seg:find("^%.%.[/\\]") or seg:find("[/\\]%.%.[/\\]") or seg:find("[/\\]%.%.$") then
            return nil, "path traversal rejected"
        end
        path = path .. "/" .. seg
    end
    local ok, canonical = PathUtil.isWithinBaseDir(base_dir, path)
    if not ok then
        return nil, canonical
    end
    return canonical
end

-- Strict allowlist check for cover cache keys (e.g., "series_0A1B2C", "book_id-123").
function PathUtil.isSafeCoverKey(key)
    if type(key) ~= "string" or #key == 0 or #key > 128 then
        return false
    end
    if key:find("%z") or key:find("%.%.", 1, true) or key:find("[/\\]") then
        return false
    end
    return key:match("^[A-Za-z0-9][A-Za-z0-9_%-]*$") ~= nil
end

-- Build and containment-verify a cover cache file path. Rejects unsafe kinds or IDs!
function PathUtil.coverFilePath(covers_dir, kind, id, ext)
    ext = ext or "jpg"
    if not VALID_COVER_KINDS[kind] then
        return nil, "invalid cover kind"
    end
    if type(id) ~= "string" or id == "" then
        return nil, "invalid cover id"
    end
    local key = kind .. "_" .. id
    if not PathUtil.isSafeCoverKey(key) then
        return nil, "unsafe cover key rejected"
    end
    if not ext:match("^[A-Za-z0-9]+$") then
        return nil, "invalid cover extension"
    end
    local full, err = PathUtil.safeJoin(covers_dir, key .. "." .. ext)
    if not full then
        return nil, err
    end
    return full, key
end

-- Build and containment-verify a streamed page cache file path.
-- Enforces allowlisted book_id key + positive integer page number!
function PathUtil.streamPageFilePath(stream_dir, book_id, page_num, ext)
    ext = ext or "jpg"
    if type(book_id) ~= "string" or book_id == "" then
        return nil, "invalid book id"
    end
    local pnum = tonumber(page_num)
    if not pnum or pnum < 1 or math.floor(pnum) ~= pnum then
        return nil, "invalid page number"
    end
    if not PathUtil.isSafeCoverKey("b_" .. book_id) then
        return nil, "unsafe book id rejected"
    end
    if not ext:match("^[A-Za-z0-9]+$") then
        return nil, "invalid page extension"
    end
    local key = string.format("page_%s_%04d", book_id, pnum)
    if not PathUtil.isSafeCoverKey(key) then
        return nil, "unsafe stream page key rejected"
    end
    local full, err = PathUtil.safeJoin(stream_dir, key .. "." .. ext)
    if not full then
        return nil, err
    end
    return full, key
end

return PathUtil
