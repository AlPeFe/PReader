-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Pure Chapter Selection & Filtering Helpers
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local Selection = {}

local function bySort(a, b)
    local sa = tonumber(a.sort) or 0
    local sb = tonumber(b.sort) or 0
    if sa ~= sb then return sa < sb end
    return tostring(a.id or "") < tostring(b.id or "")
end

function Selection.allIds(books)
    local ids = {}
    for _, b in ipairs(books or {}) do
        ids[#ids + 1] = b.id
    end
    return ids
end

function Selection.unreadIds(books)
    local ids = {}
    for _, b in ipairs(books or {}) do
        if not b.completed then
            ids[#ids + 1] = b.id
        end
    end
    return ids
end

function Selection.inProgressIds(books)
    local ids = {}
    for _, b in ipairs(books or {}) do
        if b.inProgress and not b.completed then
            ids[#ids + 1] = b.id
        end
    end
    return ids
end

-- Semantics: next N unread chapters AFTER the furthest completed chapter (sorted by `sort`).
function Selection.nextNUnread(books, n)
    n = tonumber(n) or 0
    if n <= 0 then return {} end
    local sorted = {}
    for _, b in ipairs(books or {}) do
        sorted[#sorted + 1] = b
    end
    table.sort(sorted, bySort)

    local last_read_sort = nil
    for _, b in ipairs(sorted) do
        if b.completed then
            last_read_sort = tonumber(b.sort) or 0
        end
    end

    local ids = {}
    for _, b in ipairs(sorted) do
        if #ids >= n then break end
        local s = tonumber(b.sort) or 0
        if not b.completed and (last_read_sort == nil or s > last_read_sort) then
            ids[#ids + 1] = b.id
        end
    end
    return ids
end

-- Select chapters whose numeric sort lies in [from_num, to_num] (nil bounds = open-ended).
function Selection.rangeIds(books, from_num, to_num)
    local from_n = tonumber(from_num)
    local to_n = tonumber(to_num)
    if from_n and to_n and from_n > to_n then
        from_n, to_n = to_n, from_n
    end
    local sorted = {}
    for _, b in ipairs(books or {}) do
        sorted[#sorted + 1] = b
    end
    table.sort(sorted, bySort)

    local ids = {}
    for _, b in ipairs(sorted) do
        local s = tonumber(b.sort) or 0
        local ok_from = (from_n == nil) or (s >= from_n)
        local ok_to = (to_n == nil) or (s <= to_n)
        if ok_from and ok_to then
            ids[#ids + 1] = b.id
        end
    end
    return ids
end

-- Parse human range strings like "1-50", "10-", "-25", "16.5-20.5", or "12".
function Selection.parseRange(text)
    if type(text) ~= "string" then return nil, nil, "invalid range" end
    local s = text:gsub("%s+", "")
    if s == "" then return nil, nil, "empty range" end

    local a, b = s:match("^([%d%.]+)%-([%d%.]+)$")
    if a and b then
        return tonumber(a), tonumber(b)
    end
    local only_from = s:match("^([%d%.]+)%-$")
    if only_from then
        return tonumber(only_from), nil
    end
    local only_to = s:match("^%-([%d%.]+)$")
    if only_to then
        return nil, tonumber(only_to)
    end
    local single = tonumber(s)
    if single then
        return single, single
    end
    return nil, nil, "use format like 1-50, 10-, -20, or 5"
end

-- Filter books by status: "all" | "unread" | "in_progress" | "completed" | "downloaded" | "not_downloaded".
function Selection.filterByStatus(books, status, downloaded_set)
    status = status or "all"
    downloaded_set = downloaded_set or {}
    local out = {}
    for _, b in ipairs(books or {}) do
        local keep = false
        if status == "all" then
            keep = true
        elseif status == "unread" then
            keep = not b.completed
        elseif status == "in_progress" then
            keep = b.inProgress and not b.completed
        elseif status == "completed" then
            keep = b.completed == true
        elseif status == "downloaded" then
            keep = downloaded_set[b.id] == true
        elseif status == "not_downloaded" then
            keep = not downloaded_set[b.id]
        end
        if keep then
            out[#out + 1] = b
        end
    end
    return out
end

-- Return subset of `books` matching id_set (table[id]=true or predicate function).
function Selection.chosen(books, selector)
    local out = {}
    local is_fn = type(selector) == "function"
    for _, b in ipairs(books or {}) do
        if (is_fn and selector(b.id)) or (not is_fn and type(selector) == "table" and selector[b.id]) then
            out[#out + 1] = b
        end
    end
    return out
end

function Selection.toSet(ids)
    local set = {}
    for _, id in ipairs(ids or {}) do
        set[id] = true
    end
    return set
end

return Selection
