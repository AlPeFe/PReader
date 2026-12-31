-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Deterministic Full-Series Download Planner
-- Disambiguates colliding filenames across the entire set so names never depend on selection order.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local DownloadPath = require("domain/download_path")

local DownloadPlan = {}

local function tryLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    ok, lfs = pcall(require, "lfs")
    if ok and lfs then return lfs end
    return nil
end

-- Check whether a destination file already exists and looks valid (non-zero, and valid magic for CBZ/PDF).
function DownloadPlan.isValidExistingFile(path, ext)
    if type(path) ~= "string" or path == "" then return false end
    local lfs = tryLfs()
    if lfs and lfs.attributes then
        local attr = lfs.attributes(path)
        if not attr or attr.mode ~= "file" or (attr.size or 0) <= 0 then
            return false
        end
    end
    local fh = io.open(path, "rb")
    if not fh then return false end
    local head = fh:read(4)
    local size = fh:seek("end") or 0
    fh:close()
    if size <= 0 or not head then return false end
    local lower_ext = type(ext) == "string" and ext:lower() or (path:match("(%.[^/%.]+)$") or ""):lower()
    if lower_ext == ".cbz" or lower_ext == ".epub" then
        return head == "PK\003\004"
    elseif lower_ext == ".pdf" then
        return head == "%PDF"
    end
    return true
end

local function makeBookNaming(book, naming, library_names)
    naming = naming or {}
    local lib_name = naming.library_name
    if (not lib_name or lib_name == "") and type(library_names) == "table" and book.libraryId then
        lib_name = library_names[book.libraryId]
    end
    return {
        template = naming.template,
        flat = naming.flat,
        use_library_subfolder = naming.use_library_subfolder,
        use_series_subfolder = naming.use_series_subfolder,
        library_name = lib_name,
        title = book.title,
        extension = book.extension or ".cbz",
    }
end

-- Resolve unique, deterministic destinations for all `books` under `root`.
-- First pass computes base destinations; any duplicate destination causes ALL colliding
-- entries to receive a deterministic `-<book.id>` suffix (never order-dependent).
-- Returns list of { book, dest, dir, filename, exists } in input order.
function DownloadPlan.resolve(books, root, naming, opts)
    opts = opts or {}
    local check_existing = opts.check_existing ~= false
    local library_names = opts.library_names

    local base_dests = {}
    local counts = {}
    local book_namings = {}

    for i, b in ipairs(books or {}) do
        local n = makeBookNaming(b, naming, library_names)
        book_namings[i] = n
        local dest, dir, filename = DownloadPath.forBook(root, b.seriesTitle, b.sort, nil, n)
        base_dests[i] = { dest = dest, dir = dir, filename = filename }
        if dest then
            local k = dest:lower()
            counts[k] = (counts[k] or 0) + 1
        end
    end

    local plan = {}
    for i, b in ipairs(books or {}) do
        local base = base_dests[i]
        local dest, dir, filename = base.dest, base.dir, base.filename
        if dest and (counts[dest:lower()] or 0) > 1 then
            dest, dir, filename = DownloadPath.forBook(root, b.seriesTitle, b.sort, b.id, book_namings[i])
        end
        local exists = false
        if check_existing and dest then
            exists = DownloadPlan.isValidExistingFile(dest, b.extension)
        end
        plan[#plan + 1] = {
            book = b,
            dest = dest,
            dir = dir,
            filename = filename,
            exists = exists,
        }
    end
    return plan
end

return DownloadPlan
