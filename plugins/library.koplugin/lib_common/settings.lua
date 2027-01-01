-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Clean Multi-Folder Configuration Store (<settings>/preader_library.lua)
-- Strictly separated from index and cover cache files.

local PathUtil = require("lib_common/pathutil")

local Settings = {}
Settings.__index = Settings

Settings.VALID_FOLDER_KINDS = {
    auto = true,
    books = true,
    manga = true,
}

Settings.MANGA_EXTENSIONS = {
    cbz = true,
    cbr = true,
    cb7 = true,
    cbt = true,
}

Settings.BOOK_EXTENSIONS = {
    epub = true,
    pdf = true,
    mobi = true,
    azw = true,
    azw3 = true,
    fb2 = true,
    djvu = true,
    txt = true,
    rtf = true,
    doc = true,
    docx = true,
    html = true,
    htm = true,
    chm = true,
    pdb = true,
    prc = true,
}

-- Loose text/office files: never picked up from the home-folder fallback, where they are
-- almost always notes, licences or web pages rather than books.
Settings.LOOSE_TEXT_EXTENSIONS = {
    txt = true,
    rtf = true,
    doc = true,
    docx = true,
    html = true,
    htm = true,
}

-- Preselected while the user has not touched the folder list (only those that exist on disk).
Settings.DEFAULT_FOLDERS = {
    { path = "/mnt/onboard/Libros", kind = "books", label = "Libros" },
    { path = "/mnt/onboard/Manga", kind = "manga", label = "Manga" },
}

Settings.DEFAULTS = {
    -- Multi-folder sources: array of { path = "/mnt/onboard/Manga", kind = "auto"|"books"|"manga", label = "Manga" }
    folders = {},
    folders_customized = false,  -- true once the user edits the list (an emptied list then stays empty)

    -- Startup & UI layout (tuned for Kobo Clara Colour 1072x1448)
    open_on_startup = false,
    view_mode = "grid",          -- "grid" | "list"
    grid_columns = 3,
    grid_rows = 2,
    list_rows = 7,
    default_tab = "all",         -- "all" | "books" | "manga" | "reading" | "unread" | "completed"
    default_sort = "recent",     -- "recent" | "title" | "progress" | "added"

    -- Indexing, Grouping & Cover Cache
    fuzzy_grouping = true,
    parse_comicinfo = true,
    auto_extract_covers = true,
    cover_cache_max_mb = 64,
    cover_cache_max_files = 1000,
    scan_hidden = false,
}

local function deepCopy(val)
    if type(val) ~= "table" then return val end
    local copy = {}
    for k, v in pairs(val) do
        copy[k] = deepCopy(v)
    end
    return copy
end

local function isDirectory(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or not lfs then return false end
    return lfs.attributes(path, "mode") == "directory"
end

local function copyDefaults()
    local out = {}
    for k, v in pairs(Settings.DEFAULTS) do
        out[k] = deepCopy(v)
    end
    return out
end

local function sanitizeFolderEntry(entry)
    if type(entry) ~= "table" or type(entry.path) ~= "string" then return nil end
    local norm = PathUtil.normalizePath(entry.path)
    if not norm or norm == "" then return nil end
    if norm ~= "/" then norm = norm:gsub("/+$", "") end
    local kind = tostring(entry.kind or "auto"):lower()
    if not Settings.VALID_FOLDER_KINDS[kind] then
        kind = "auto"
    end
    local _, base = PathUtil.splitPath(norm)
    local label = type(entry.label) == "string" and entry.label:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if label == "" then
        label = base ~= "" and base or norm
    end
    return {
        path = norm,
        kind = kind,
        label = label,
    }
end

-- Classify a file extension under a given folder kind ("auto" | "books" | "manga").
-- Returns "manga", "books", or nil (unsupported file extension).
function Settings.classifyExtension(ext, folder_kind)
    if type(ext) ~= "string" or ext == "" then return nil end
    ext = ext:lower()
    local is_manga_ext = Settings.MANGA_EXTENSIONS[ext] == true
    local is_book_ext = Settings.BOOK_EXTENSIONS[ext] == true
    if not is_manga_ext and not is_book_ext then
        return nil
    end
    if folder_kind == "manga" then
        return "manga"
    elseif folder_kind == "books" then
        return "books"
    end
    -- "auto" mode: CBZ/CBR/CB7/CBT -> manga; EPUB/PDF/MOBI/AZW3/FB2/DJVU/... -> books
    return is_manga_ext and "manga" or "books"
end

function Settings.open(opts)
    opts = opts or {}
    local self = setmetatable({
        path = opts.path,
        store = opts.store,
        data = copyDefaults(),
    }, Settings)

    if not self.store then
        local ok_ls, LuaSettings = pcall(require, "luasettings")
        if ok_ls and LuaSettings and LuaSettings.open then
            if not self.path then
                local ok_ds, DataStorage = pcall(require, "datastorage")
                if ok_ds and DataStorage and DataStorage.getSettingsDir then
                    self.path = DataStorage:getSettingsDir() .. "/preader_library.lua"
                end
            end
            if self.path then
                self.store = LuaSettings:open(self.path)
            end
        end
    end

    self:reload()
    return self
end

function Settings:reload()
    self.data = copyDefaults()
    if self.store and self.store.readSetting then
        for k, default_val in pairs(Settings.DEFAULTS) do
            local v = self.store:readSetting(k)
            if v ~= nil then
                self.data[k] = deepCopy(v)
            else
                self.data[k] = deepCopy(default_val)
            end
        end
    end
    -- Sanitize folders list
    local clean_folders = {}
    local seen = {}
    if type(self.data.folders) == "table" then
        for _, f in ipairs(self.data.folders) do
            local sf = sanitizeFolderEntry(f)
            if sf and not seen[sf.path] then
                seen[sf.path] = true
                clean_folders[#clean_folders + 1] = sf
            end
        end
    end
    self.data.folders = clean_folders
    return self.data
end

function Settings:get(key, fallback)
    local v = self.data[key]
    if v == nil then
        if fallback ~= nil then return fallback end
        return Settings.DEFAULTS[key]
    end
    return v
end

function Settings:set(key, value)
    if Settings.DEFAULTS[key] == nil then
        return false
    end
    if key == "grid_columns" then
        value = math.max(2, math.min(5, math.floor(tonumber(value) or 3)))
    elseif key == "grid_rows" then
        value = math.max(2, math.min(5, math.floor(tonumber(value) or 2)))
    elseif key == "list_rows" then
        value = math.max(4, math.min(12, math.floor(tonumber(value) or 7)))
    elseif key == "cover_cache_max_mb" then
        value = math.max(4, math.min(512, math.floor(tonumber(value) or 64)))
    elseif key == "cover_cache_max_files" then
        value = math.max(50, math.min(20000, math.floor(tonumber(value) or 1000)))
    elseif key == "folders" then
        local clean = {}
        local seen = {}
        if type(value) == "table" then
            for _, f in ipairs(value) do
                local sf = sanitizeFolderEntry(f)
                if sf and not seen[sf.path] then
                    seen[sf.path] = true
                    clean[#clean + 1] = sf
                end
            end
        end
        value = clean
    end
    self.data[key] = deepCopy(value)
    if self.store and self.store.saveSetting then
        self.store:saveSetting(key, deepCopy(value))
    end
    -- Mirror open_on_startup to G_reader_settings so reader.lua startup hooks can inspect it cleanly
    if key == "open_on_startup" and type(G_reader_settings) == "table" and type(G_reader_settings.saveSetting) == "function" then
        pcall(G_reader_settings.saveSetting, G_reader_settings, "preader_library_open_on_startup", value == true)
    end
    return true
end

function Settings:save()
    if self.store and self.store.flush then
        self.store:flush()
    end
    return true
end

-- The library opens on startup when either this plugin or KOReader's own "Start with" says so.
local function startsWithLibrary()
    return type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function"
        and G_reader_settings:readSetting("start_with") == "library"
end

function Settings:opensOnStartup()
    return self:get("open_on_startup") == true or startsWithLibrary()
end

function Settings:setOpensOnStartup(enabled)
    self:set("open_on_startup", enabled == true)
    if not enabled and startsWithLibrary() then
        G_reader_settings:saveSetting("start_with", "filemanager")
    end
end

function Settings:getFolders()
    return deepCopy(self.data.folders or {})
end

-- Default Libros/Manga folders that exist on this device. Without one for books they say nothing about
-- where the books are (Komga creates Manga on its first download): the home folder is used then.
function Settings:getDefaultFolders()
    local out, has_books = {}, false
    for _, def in ipairs(Settings.DEFAULT_FOLDERS) do
        if isDirectory(def.path) then
            out[#out + 1] = sanitizeFolderEntry(def)
            has_books = has_books or def.kind ~= "manga"
        end
    end
    return has_books and out or {}
end

-- Folders to list in the folder manager: the configured ones, or the preselected defaults.
function Settings:getVisibleFolders()
    local configured = self:getFolders()
    if #configured > 0 or self:get("folders_customized") == true then
        return configured
    end
    return self:getDefaultFolders()
end

-- Folders to scan. Second result is true when nothing is configured and we fell back to home_dir.
function Settings:getEffectiveFolders()
    local visible = self:getVisibleFolders()
    if #visible > 0 or self:get("folders_customized") == true then
        return visible, false
    end
    local fallback_dir
    if type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        fallback_dir = G_reader_settings:readSetting("home_dir")
    end
    if not fallback_dir or fallback_dir == "" then
        local ok_dev, Device = pcall(require, "device")
        if ok_dev and Device and Device.home_dir then
            fallback_dir = Device.home_dir
        end
    end
    if type(fallback_dir) == "string" and fallback_dir ~= "" then
        local sf = sanitizeFolderEntry({ path = fallback_dir, kind = "auto" })
        if sf then
            sf.skip_loose_text = true
            return { sf }, true
        end
    end
    return {}, true
end

-- Store an edited folder list, so the preselected defaults stop applying.
function Settings:_saveFolders(folders)
    self:set("folders", folders)
    self:set("folders_customized", true)
end

function Settings:addFolder(path, kind, label)
    local sf = sanitizeFolderEntry({ path = path, kind = kind or "auto", label = label })
    if not sf then
        return false, "invalid folder path"
    end
    local folders = self:getVisibleFolders()
    local updated = false
    for i, existing in ipairs(folders) do
        if existing.path == sf.path then
            folders[i] = sf
            updated = true
            break
        end
    end
    if not updated then
        folders[#folders + 1] = sf
    end
    self:_saveFolders(folders)
    return true, sf
end

function Settings:updateFolderKind(path, kind)
    if not Settings.VALID_FOLDER_KINDS[kind] then
        return false, "invalid folder kind"
    end
    local norm = PathUtil.normalizePath(path)
    if not norm then return false, "invalid folder path" end
    if norm ~= "/" then norm = norm:gsub("/+$", "") end
    local folders = self:getVisibleFolders()
    for _, existing in ipairs(folders) do
        if existing.path == norm then
            existing.kind = kind
            self:_saveFolders(folders)
            return true, existing
        end
    end
    return false, "folder not found"
end

function Settings:removeFolder(path)
    local norm = PathUtil.normalizePath(path)
    if not norm then return false, "invalid folder path" end
    if norm ~= "/" then norm = norm:gsub("/+$", "") end
    local folders = self:getVisibleFolders()
    local kept = {}
    local removed = false
    for _, existing in ipairs(folders) do
        if existing.path == norm then
            removed = true
        else
            kept[#kept + 1] = existing
        end
    end
    if removed then
        self:_saveFolders(kept)
        return true
    end
    return false, "folder not found"
end

return Settings
