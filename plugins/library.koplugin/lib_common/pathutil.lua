-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Hardened Path Containment & Deterministic Key Hashing

local ok_bit, bit = pcall(require, "bit")

local PathUtil = {}

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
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
-- Rejects NUL bytes, path traversal ('..'), symlink escapes, and sibling prefix tricks.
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

-- Strict allowlist check for cover cache keys (e.g. hex hashes or prefixed safe IDs).
function PathUtil.isSafeCoverKey(key)
    if type(key) ~= "string" or #key == 0 or #key > 128 then
        return false
    end
    if key:find("%z") or key:find("%.%.", 1, true) or key:find("[/\\]") then
        return false
    end
    return key:match("^[A-Za-z0-9][A-Za-z0-9_%-]*$") ~= nil
end

-- Build and containment-verify a cover cache file path. Rejects unsafe keys or extensions!
function PathUtil.coverFilePath(covers_dir, key, ext)
    ext = ext or "jpg"
    if not PathUtil.isSafeCoverKey(key) then
        return nil, "unsafe cover key rejected"
    end
    if type(ext) ~= "string" or not ext:match("^[A-Za-z0-9]+$") then
        return nil, "invalid cover extension"
    end
    local full, err = PathUtil.safeJoin(covers_dir, key .. "." .. ext:lower())
    if not full then
        return nil, err
    end
    return full, key
end

-- Fast, deterministic 64-bit hex hash (dual 32-bit FNV-1a + DJB2 mix) for safe cache filenames.
-- Output is strictly 16 lowercase hex characters [0-9a-f].
function PathUtil.hashKey(str)
    str = tostring(str or "")
    local h1 = 2166136261
    local h2 = 5381
    if ok_bit and bit then
        local bxor = bit.bxor
        local band = bit.band
        local lshift = bit.lshift
        local rshift = bit.rshift
        for i = 1, #str do
            local b = str:byte(i)
            -- FNV-1a 32-bit
            h1 = bxor(h1, b)
            -- Multiply by 16777619 mod 2^32 using 16-bit split to stay exact in LuaJIT
            local lo = band(h1, 0xFFFF) * 16777619
            local hi = band(rshift(h1, 16) * 16777619, 0xFFFF)
            h1 = band(lo + lshift(hi, 16), 0xFFFFFFFF)
            -- DJB2-xor 32-bit
            h2 = band(bxor(lshift(h2, 5) + h2, b), 0xFFFFFFFF)
        end
        -- Convert signed int32 from bitops to unsigned uint32 for %08x
        if h1 < 0 then h1 = h1 + 4294967296 end
        if h2 < 0 then h2 = h2 + 4294967296 end
    else
        for i = 1, #str do
            local b = str:byte(i)
            h1 = (h1 * 131 + b) % 4294967296
            h2 = (h2 * 33 + b + i) % 4294967296
        end
    end
    return string.format("%08x%08x", h1, h2)
end

-- Extract parent directory and basename cleanly from a POSIX path.
function PathUtil.splitPath(path)
    if type(path) ~= "string" then return "", "" end
    local norm = path:gsub("\\", "/"):gsub("/+$", "")
    local dir, base = norm:match("^(.*)/([^/]+)$")
    if not dir then
        return "", norm
    end
    if dir == "" then dir = "/" end
    return dir, base
end

-- Return lowercase extension without leading dot (e.g. "cbz", "pdf", "epub"), or "".
function PathUtil.extension(path)
    if type(path) ~= "string" then return "" end
    local base = path:match("([^/\\]+)$") or path
    local ext = base:match("%.([^%.]+)$")
    return ext and ext:lower() or ""
end

-- Ensure directory exists (recursive).
function PathUtil.ensureDir(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    local ok_util, util = pcall(require, "util")
    if ok_util and util and util.makePath then
        pcall(util.makePath, dir)
    end
    local lfs = tryLfs()
    if lfs and lfs.attributes and lfs.attributes(dir, "mode") == "directory" then
        return true
    end
    if lfs and lfs.mkdir then
        local accum = dir:sub(1, 1) == "/" and "/" or ""
        for seg in dir:gmatch("[^/]+") do
            accum = (accum == "" or accum == "/") and (accum .. seg) or (accum .. "/" .. seg)
            if lfs.attributes(accum, "mode") ~= "directory" then
                pcall(lfs.mkdir, accum)
            end
        end
        return lfs.attributes(dir, "mode") == "directory"
    end
    return true
end

return PathUtil
