-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Pure URL Builders & Null-Safe Komga DTO Parsers
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local L10n = require("common/l10n")

local KomgaParse = {}

-- RFC 3986 percent-encoder for BOTH path segments and query parameter values.
function KomgaParse.urlencode(s)
    return (tostring(s or ""):gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local urlencode = KomgaParse.urlencode

-- Normalize server base URL (defaults to https:// when scheme omitted).
function KomgaParse.normalizeBase(url)
    local s = tostring(url or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return "" end
    if not s:find("^%w[%w%+%.%-]*://") then
        s = "https://" .. s
    end
    return (s:gsub("/+$", ""))
end

local function appendQuery(params, key, value)
    if value == nil then return end
    if type(value) == "table" then
        for _, v in ipairs(value) do
            if v ~= nil then
                params[#params + 1] = urlencode(key) .. "=" .. urlencode(v)
            end
        end
    else
        params[#params + 1] = urlencode(key) .. "=" .. urlencode(value)
    end
end

local function withQuery(url, params)
    if #params == 0 then return url end
    return url .. "?" .. table.concat(params, "&")
end

-- Auth / user endpoints
function KomgaParse.buildUserMeV2Url(base)
    return base .. "/api/v2/users/me"
end

function KomgaParse.buildUserMeV1Url(base)
    return base .. "/api/v1/users/me"
end

function KomgaParse.buildApiKeysUrl(base)
    return base .. "/api/v2/users/me/api-keys"
end

-- Library endpoints
function KomgaParse.buildLibrariesUrl(base)
    return base .. "/api/v1/libraries"
end

-- Series endpoints (every path segment & query param percent-encoded!)
function KomgaParse.buildSeriesUrl(base, opts)
    opts = opts or {}
    local params = {}
    appendQuery(params, "search", opts.search)
    appendQuery(params, "library_id", opts.library_id)
    appendQuery(params, "read_status", opts.read_status)
    appendQuery(params, "status", opts.status)
    appendQuery(params, "sort", opts.sort or "metadata.titleSort,asc")
    if opts.unpaged then
        appendQuery(params, "unpaged", "true")
    else
        if opts.page ~= nil then appendQuery(params, "page", opts.page) end
        if opts.size ~= nil then appendQuery(params, "size", opts.size) end
    end
    return withQuery(base .. "/api/v1/series", params)
end

function KomgaParse.buildSeriesSearchUrl(base, query, page, size)
    return KomgaParse.buildSeriesUrl(base, {
        search = query or "",
        page = page or 0,
        size = size or 200,
        sort = "metadata.titleSort,asc",
    })
end

function KomgaParse.buildNewSeriesUrl(base, page, size)
    local params = {}
    appendQuery(params, "page", page or 0)
    appendQuery(params, "size", size or 100)
    return withQuery(base .. "/api/v1/series/new", params)
end

function KomgaParse.buildSeriesDetailUrl(base, seriesId)
    return base .. "/api/v1/series/" .. urlencode(seriesId)
end

function KomgaParse.buildSeriesThumbnailUrl(base, seriesId)
    return base .. "/api/v1/series/" .. urlencode(seriesId) .. "/thumbnail"
end

function KomgaParse.buildSeriesReadProgressUrl(base, seriesId)
    return base .. "/api/v1/series/" .. urlencode(seriesId) .. "/read-progress"
end

function KomgaParse.buildSeriesBooksUrl(base, seriesId, opts)
    opts = opts or {}
    local params = {}
    appendQuery(params, "sort", opts.sort or "metadata.numberSort,asc")
    appendQuery(params, "read_status", opts.read_status)
    if opts.page ~= nil or opts.size ~= nil then
        appendQuery(params, "page", opts.page or 0)
        appendQuery(params, "size", opts.size or 500)
    else
        appendQuery(params, "unpaged", "true")
    end
    return withQuery(base .. "/api/v1/series/" .. urlencode(seriesId) .. "/books", params)
end

-- Book endpoints
function KomgaParse.buildBooksUrl(base, opts)
    opts = opts or {}
    local params = {}
    appendQuery(params, "search", opts.search)
    appendQuery(params, "series_id", opts.series_id)
    appendQuery(params, "read_status", opts.read_status)
    appendQuery(params, "sort", opts.sort)
    if opts.unpaged then
        appendQuery(params, "unpaged", "true")
    else
        if opts.page ~= nil then appendQuery(params, "page", opts.page) end
        if opts.size ~= nil then appendQuery(params, "size", opts.size) end
    end
    return withQuery(base .. "/api/v1/books", params)
end

function KomgaParse.buildBooksInProgressUrl(base, page, size)
    return KomgaParse.buildBooksUrl(base, {
        read_status = "IN_PROGRESS",
        sort = "readProgress.readDate,desc",
        page = page or 0,
        size = size or 200,
    })
end

function KomgaParse.buildBooksListUrl(base)
    return base .. "/api/v1/books/list?unpaged=true"
end

function KomgaParse.buildOnDeckUrl(base, page, size)
    local params = {}
    appendQuery(params, "page", page or 0)
    appendQuery(params, "size", size or 200)
    return withQuery(base .. "/api/v1/books/ondeck", params)
end

function KomgaParse.buildLatestBooksUrl(base, page, size)
    local params = {}
    appendQuery(params, "page", page or 0)
    appendQuery(params, "size", size or 200)
    return withQuery(base .. "/api/v1/books/latest", params)
end

function KomgaParse.buildBookUrl(base, bookId)
    return base .. "/api/v1/books/" .. urlencode(bookId)
end

function KomgaParse.buildNextBookUrl(base, bookId)
    return base .. "/api/v1/books/" .. urlencode(bookId) .. "/next"
end

function KomgaParse.buildBookFileUrl(base, bookId)
    return base .. "/api/v1/books/" .. urlencode(bookId) .. "/file"
end

function KomgaParse.buildBookReadProgressUrl(base, bookId)
    return base .. "/api/v1/books/" .. urlencode(bookId) .. "/read-progress"
end

function KomgaParse.buildBookThumbnailUrl(base, bookId)
    return base .. "/api/v1/books/" .. urlencode(bookId) .. "/thumbnail"
end

function KomgaParse.buildBookPagesUrl(base, bookId)
    return base .. "/api/v1/books/" .. urlencode(bookId) .. "/pages"
end

function KomgaParse.buildBookPageUrl(base, bookId, pageNumber, convertFormat)
    local params = { "contentNegotiation=false" }
    if type(convertFormat) == "string" and convertFormat ~= "" then
        appendQuery(params, "convert", convertFormat)
    end
    return withQuery(
        base .. "/api/v1/books/" .. urlencode(bookId) .. "/pages/" .. urlencode(tostring(pageNumber)),
        params
    )
end

-- Collection endpoints
function KomgaParse.buildCollectionsUrl(base, page, size)
    local params = {}
    appendQuery(params, "page", page or 0)
    appendQuery(params, "size", size or 200)
    return withQuery(base .. "/api/v1/collections", params)
end

function KomgaParse.buildCollectionSeriesUrl(base, collectionId, page, size)
    local params = {}
    if page ~= nil or size ~= nil then
        appendQuery(params, "page", page or 0)
        appendQuery(params, "size", size or 500)
    else
        appendQuery(params, "unpaged", "true")
    end
    return withQuery(base .. "/api/v1/collections/" .. urlencode(collectionId) .. "/series", params)
end

function KomgaParse.buildCollectionThumbnailUrl(base, collectionId)
    return base .. "/api/v1/collections/" .. urlencode(collectionId) .. "/thumbnail"
end

-- Read List endpoints (every ID percent-encoded!)
function KomgaParse.buildReadListsUrl(base, page, size)
    local params = {}
    appendQuery(params, "page", page or 0)
    appendQuery(params, "size", size or 200)
    return withQuery(base .. "/api/v1/readlists", params)
end

function KomgaParse.buildReadListDetailUrl(base, readListId)
    return base .. "/api/v1/readlists/" .. urlencode(readListId)
end

function KomgaParse.buildReadListBooksUrl(base, readListId, page, size)
    local params = {}
    if page ~= nil or size ~= nil then
        appendQuery(params, "page", page or 0)
        appendQuery(params, "size", size or 500)
    else
        appendQuery(params, "unpaged", "true")
    end
    return withQuery(base .. "/api/v1/readlists/" .. urlencode(readListId) .. "/books", params)
end

function KomgaParse.buildReadListThumbnailUrl(base, readListId)
    return base .. "/api/v1/readlists/" .. urlencode(readListId) .. "/thumbnail"
end

-- Null-safe type guards: rapidjson decodes JSON null as lightuserdata, dkjson/json as userdata/function.
local function asTable(v) return type(v) == "table" and v or nil end
local function asString(v) return type(v) == "string" and v or nil end
local function asNumber(v) return type(v) == "number" and v or nil end
local function asBool(v) return v == true end

KomgaParse.asTable = asTable
KomgaParse.asString = asString
KomgaParse.asNumber = asNumber
KomgaParse.asBool = asBool

-- Map Komga mediaType (or fallback filename) to a clean lowercase extension.
local MEDIA_TYPE_EXTENSIONS = {
    ["application/zip"] = ".cbz",
    ["application/vnd.comicbook+zip"] = ".cbz",
    ["application/x-cbz"] = ".cbz",
    ["application/x-rar-compressed"] = ".cbr",
    ["application/vnd.comicbook-rar"] = ".cbr",
    ["application/vnd.rar"] = ".cbr",
    ["application/x-cbr"] = ".cbr",
    ["application/pdf"] = ".pdf",
    ["application/epub+zip"] = ".epub",
    ["application/x-7z-compressed"] = ".cb7",
    ["application/x-cb7"] = ".cb7",
}

local VALID_BOOK_EXTS = {
    [".cbz"] = true,
    [".cbr"] = true,
    [".pdf"] = true,
    [".epub"] = true,
    [".cb7"] = true,
}

function KomgaParse.extensionForMediaType(mediaType, fallbackFilename)
    if type(mediaType) == "string" then
        local norm = mediaType:match("^%s*([^;%s]+)")
        if norm then
            local ext = MEDIA_TYPE_EXTENSIONS[norm:lower()]
            if ext then return ext end
        end
    end
    if type(fallbackFilename) == "string" then
        local ext = fallbackFilename:match("(%.[^/%.]+)$")
        if ext then
            ext = ext:lower()
            if VALID_BOOK_EXTS[ext] then return ext end
        end
    end
    return ".cbz"
end

local function parseAuthors(raw)
    if type(raw) ~= "table" then return {} end
    local out = {}
    for _, a in ipairs(raw) do
        if type(a) == "table" and asString(a.name) then
            out[#out + 1] = { name = a.name, role = asString(a.role) or "" }
        elseif type(a) == "string" and a ~= "" then
            out[#out + 1] = { name = a, role = "" }
        end
    end
    return out
end

local function parseStringList(raw)
    if type(raw) ~= "table" then return {} end
    local out = {}
    for _, v in ipairs(raw) do
        if type(v) == "string" and v ~= "" then
            out[#out + 1] = v
        end
    end
    return out
end

function KomgaParse.parseLibraries(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    for _, lib in ipairs(raw) do
        if type(lib) == "table" and asString(lib.id) then
            out[#out + 1] = {
                id = lib.id,
                name = asString(lib.name) or lib.id,
                unavailable = asBool(lib.unavailable),
            }
        end
    end
    return out
end

function KomgaParse.parseSeries(s)
    if type(s) ~= "table" or not asString(s.id) then return nil end
    local md = asTable(s.metadata) or {}
    local bmd = asTable(s.booksMetadata) or {}
    return {
        id = s.id,
        libraryId = asString(s.libraryId) or "",
        name = asString(s.name) or "",
        title = asString(md.title) or asString(s.name) or L10n.t("Untitled"),
        titleSort = asString(md.titleSort) or asString(md.title) or asString(s.name) or "",
        status = asString(md.status) or "",
        summary = asString(md.summary) or asString(bmd.summary) or "",
        readingDirection = asString(md.readingDirection) or "",
        language = asString(md.language) or "",
        booksCount = asNumber(s.booksCount) or 0,
        booksReadCount = asNumber(s.booksReadCount) or 0,
        booksUnreadCount = asNumber(s.booksUnreadCount) or 0,
        booksInProgressCount = asNumber(s.booksInProgressCount) or 0,
        unread = asNumber(s.booksUnreadCount) or 0,
        oneshot = asBool(s.oneshot),
        lastModified = asString(s.lastModified) or "",
        authors = parseAuthors(bmd.authors),
        genres = parseStringList(md.genres),
        tags = parseStringList(md.tags),
    }
end

function KomgaParse.parseSeriesPage(t)
    if type(t) ~= "table" then
        return { totalPages = 1, totalElements = 0, page = 0, items = {} }
    end
    local items = {}
    local content = asTable(t.content) or {}
    for _, s in ipairs(content) do
        local parsed = KomgaParse.parseSeries(s)
        if parsed then items[#items + 1] = parsed end
    end
    return {
        totalPages = asNumber(t.totalPages) or 1,
        totalElements = asNumber(t.totalElements) or #items,
        page = asNumber(t.number) or 0,
        items = items,
    }
end

function KomgaParse.parseBook(b)
    if type(b) ~= "table" or not asString(b.id) then return nil end
    local md = asTable(b.metadata) or {}
    local media = asTable(b.media) or {}
    local rp = asTable(b.readProgress)
    local has_progress = rp ~= nil
    local completed = has_progress and asBool(rp.completed)
    local media_type = asString(media.mediaType) or ""
    local url_or_name = asString(b.url) or asString(b.name) or ""
    local ext = KomgaParse.extensionForMediaType(media_type, url_or_name)

    local number_val = asString(md.number)
    if not number_val and asNumber(md.number) then
        number_val = tostring(md.number)
    end
    local sort_val = asNumber(md.numberSort)
    if sort_val == nil then
        sort_val = tonumber(number_val) or 0
    end

    return {
        id = b.id,
        seriesId = asString(b.seriesId) or "",
        libraryId = asString(b.libraryId) or "",
        seriesTitle = asString(b.seriesTitle) or "",
        name = asString(b.name) or "",
        title = asString(md.title) or asString(b.name) or "",
        summary = asString(md.summary) or "",
        number = number_val or tostring(sort_val),
        sort = sort_val,
        pagesCount = asNumber(media.pagesCount) or 0,
        mediaType = media_type,
        mediaProfile = asString(media.mediaProfile) or "",
        extension = ext,
        sizeBytes = asNumber(b.sizeBytes) or 0,
        lastModified = asString(b.lastModified) or "",
        oneshot = asBool(b.oneshot),
        completed = completed,
        inProgress = has_progress and not completed,
        page = has_progress and (asNumber(rp.page) or 0) or 0,
        readProgress = has_progress and {
            page = asNumber(rp.page) or 0,
            completed = completed,
            readDate = asString(rp.readDate) or "",
        } or nil,
        authors = parseAuthors(md.authors),
    }
end

function KomgaParse.parseBooksPage(t)
    if type(t) ~= "table" then
        return { totalPages = 1, totalElements = 0, page = 0, items = {} }
    end
    local items = {}
    local content = asTable(t.content) or (type(t[1]) == "table" and t or {})
    for _, b in ipairs(content) do
        local parsed = KomgaParse.parseBook(b)
        if parsed then items[#items + 1] = parsed end
    end
    return {
        totalPages = asNumber(t.totalPages) or 1,
        totalElements = asNumber(t.totalElements) or #items,
        page = asNumber(t.number) or 0,
        items = items,
    }
end

function KomgaParse.parseCollectionsPage(t)
    if type(t) ~= "table" then
        return { totalPages = 1, totalElements = 0, page = 0, items = {} }
    end
    local items = {}
    local content = asTable(t.content) or {}
    for _, c in ipairs(content) do
        if type(c) == "table" and asString(c.id) then
            local sids = parseStringList(c.seriesIds)
            items[#items + 1] = {
                id = c.id,
                name = asString(c.name) or L10n.t("Untitled"),
                ordered = asBool(c.ordered),
                seriesIds = sids,
                seriesCount = #sids,
                lastModified = asString(c.lastModified) or "",
            }
        end
    end
    return {
        totalPages = asNumber(t.totalPages) or 1,
        totalElements = asNumber(t.totalElements) or #items,
        page = asNumber(t.number) or 0,
        items = items,
    }
end

function KomgaParse.parseReadList(r)
    if type(r) ~= "table" or not asString(r.id) then return nil end
    local bids = parseStringList(r.bookIds)
    return {
        id = r.id,
        name = asString(r.name) or L10n.t("Untitled"),
        summary = asString(r.summary) or "",
        ordered = asBool(r.ordered),
        bookIds = bids,
        booksCount = #bids,
        lastModified = asString(r.lastModified) or "",
    }
end

function KomgaParse.parseReadListsPage(t)
    if type(t) ~= "table" then
        return { totalPages = 1, totalElements = 0, page = 0, items = {} }
    end
    local items = {}
    local content = asTable(t.content) or {}
    for _, r in ipairs(content) do
        local parsed = KomgaParse.parseReadList(r)
        if parsed then items[#items + 1] = parsed end
    end
    return {
        totalPages = asNumber(t.totalPages) or 1,
        totalElements = asNumber(t.totalElements) or #items,
        page = asNumber(t.number) or 0,
        items = items,
    }
end

function KomgaParse.parsePages(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    for idx, p in ipairs(raw) do
        if type(p) == "table" then
            out[#out + 1] = {
                number = asNumber(p.number) or idx,
                fileName = asString(p.fileName) or "",
                mediaType = asString(p.mediaType) or "",
                width = asNumber(p.width) or 0,
                height = asNumber(p.height) or 0,
                sizeBytes = asNumber(p.sizeBytes) or 0,
            }
        end
    end
    return out
end

-- Pure helper to backfill seriesTitle / libraryId / readingDirection on single-series book lists.
function KomgaParse.applySeriesContext(books, series)
    local out = {}
    local s_title = type(series) == "table" and series.title or (type(series) == "string" and series or nil)
    local s_lib = type(series) == "table" and series.libraryId or nil
    local s_dir = type(series) == "table" and series.readingDirection or nil
    for i, b in ipairs(books or {}) do
        local copy = {}
        for k, v in pairs(b) do copy[k] = v end
        if (not copy.seriesTitle or copy.seriesTitle == "") and s_title then
            copy.seriesTitle = s_title
        end
        if (not copy.libraryId or copy.libraryId == "") and s_lib then
            copy.libraryId = s_lib
        end
        if (not copy.readingDirection or copy.readingDirection == "") and s_dir then
            copy.readingDirection = s_dir
        end
        out[i] = copy
    end
    return out
end

return KomgaParse
