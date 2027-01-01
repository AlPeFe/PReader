-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Clean Configuration Store (<settings>/komga.lua)
-- Strictly separated from metadata/cover/book caches (stored in storage/cache_store.lua).
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local Settings = {}
Settings.__index = Settings

Settings.DEFAULTS = {
    -- Connection & Security
    server_url = "https://",
    api_key = "",
    allow_insecure_tls = false,       -- Strict TLS verify="peer" by default!
    ca_bundle_path = "",              -- Empty = auto-detect data/ca-bundle.crt -> system CA bundle
    cf_access_client_id = "",         -- Optional Cloudflare Zero Trust Access Client ID
    cf_access_client_secret = "",     -- Optional Cloudflare Zero Trust Access Client Secret
    server_profiles = {},             -- Saved multi-server profiles (e.g. Home LAN + Remote HTTPS)
    active_profile = "",              -- Name of currently selected server profile (or "")
    block_timeout = 15,               -- Per-read stall timeout (seconds)
    total_timeout = -1,               -- Uncapped total download duration (large CBZ support)

    -- Download & Naming
    download_dir = "",                -- Empty = home_dir, or <device home>/Manga when that is unset too
    download_to_library_subfolder = false,
    download_to_series_subfolder = true,
    filename_template = "{number}",
    default_next_n = 10,
    min_free_space_mb = 100,          -- Low-storage pre-flight guardrail in MB (0 = off)
    auto_disable_wifi_after_batch = false,

    -- Reader & Sync
    use_komga_sync = true,
    sync_pull_strategy = "prompt",    -- "prompt" | "silent" | "off"
    auto_prefetch_next = 0,           -- Chapters to download ahead. Opt-in: the screen does not respond meanwhile
    auto_prefetch_version = 2,        -- 2 = the old automatic default of 2 chapters was already turned off
    keep_recent_chapters = 0,         -- 0 = keep all; >0 removes older finished chapter files (keeps .sdr)
    auto_manga_mode = true,           -- Auto RTL + PReader Manga Mode for RIGHT_TO_LEFT manga
    skip_end_of_book_prompt = false,

    -- Image Compatibility & Streaming
    convert_unsupported_images = "jpeg", -- "jpeg" | "png" | "off"
    stream_convert_format = "jpeg",      -- "jpeg" | "png" | "off" (converts AVIF/HEIF/JXL/WebP when streaming)
    stream_cache_max_mb = 32,            -- Bounded LRU stream page cache (MB)
    stream_cache_max_pages = 40,         -- Bounded LRU stream page cache (max files)
    stream_prefetch_pages = 2,           -- Next N pages prefetched during streaming (0-5)

    -- UI & Cover Cache
    view_mode = "grid",               -- "grid" (3x2 large color covers) | "list"
    grid_columns = 3,
    grid_rows = 2,
    grid_layout_version = 2,          -- 2 = old automatic 3x3 default already migrated to 3x2
    list_rows = 6,
    cache_covers = true,
    never_update_covers = false,
    cover_cache_max_mb = 64,
    cover_cache_max_files = 500,
    writers_only_authors = false,
}

local function deepCopy(val)
    if type(val) ~= "table" then return val end
    local copy = {}
    for k, v in pairs(val) do
        copy[k] = deepCopy(v)
    end
    return copy
end

local function copyDefaults()
    local t = {}
    for k, v in pairs(Settings.DEFAULTS) do
        t[k] = deepCopy(v)
    end
    return t
end

local PROFILE_FIELDS = {
    "server_url",
    "api_key",
    "allow_insecure_tls",
    "ca_bundle_path",
    "cf_access_client_id",
    "cf_access_client_secret",
}

local function sanitizeProfile(name, src)
    src = type(src) == "table" and src or {}
    return {
        name = tostring(name):gsub("^%s+", ""):gsub("%s+$", ""),
        server_url = type(src.server_url) == "string" and src.server_url or "https://",
        api_key = type(src.api_key) == "string" and src.api_key or "",
        allow_insecure_tls = src.allow_insecure_tls == true,
        ca_bundle_path = type(src.ca_bundle_path) == "string" and src.ca_bundle_path or "",
        cf_access_client_id = type(src.cf_access_client_id) == "string" and src.cf_access_client_id or "",
        cf_access_client_secret = type(src.cf_access_client_secret) == "string" and src.cf_access_client_secret or "",
    }
end

-- Simple memory/LuaSettings wrapper. In KOReader, uses LuaSettings:open(<settingsDir>/komga.lua).
-- In standalone tests, accepts an injected `store` or custom `path`.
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
                    self.path = DataStorage:getSettingsDir() .. "/komga.lua"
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
        -- Older versions wrote every default to disk, so "3 rows" was never a choice. Move it to 3x2 once.
        if self.store:readSetting("grid_layout_version") == nil and self.store:readSetting("grid_rows") == 3 then
            self.data.grid_rows = Settings.DEFAULTS.grid_rows
        end
        -- Same story: "2 chapters ahead" was the default, and it froze the screen on every chapter opened.
        if self.store:readSetting("auto_prefetch_version") == nil and self.store:readSetting("auto_prefetch_next") == 2 then
            self.data.auto_prefetch_next = Settings.DEFAULTS.auto_prefetch_next
        end
    end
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
    -- Only persist known clean config keys — never allow caches to pollute settings!
    if Settings.DEFAULTS[key] == nil then
        return false
    end
    self.data[key] = value
    if self.store and self.store.saveSetting then
        self.store:saveSetting(key, value)
    end
    return true
end

function Settings:save()
    if not self.store then return true end
    for k in pairs(Settings.DEFAULTS) do
        self.store:saveSetting(k, self.data[k])
    end
    if self.store.flush then
        self.store:flush()
    end
    return true
end

function Settings:isConfigured()
    local url = self:get("server_url", "")
    local key = self:get("api_key", "")
    if type(url) ~= "string" or type(key) ~= "string" then
        return false
    end
    url = url:gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" or url == "https://" or url == "http://" then
        return false
    end
    return key ~= ""
end

function Settings:getProfiles()
    local raw = self:get("server_profiles", {})
    if type(raw) ~= "table" then return {} end
    local out = {}
    for _, p in ipairs(raw) do
        if type(p) == "table" and type(p.name) == "string" and p.name ~= "" then
            out[#out + 1] = sanitizeProfile(p.name, p)
        end
    end
    return out
end

function Settings:getActiveProfileName()
    local name = self:get("active_profile", "")
    return type(name) == "string" and name or ""
end

-- Save or update a named server profile. If `profile_data` is nil, snapshots active connection settings.
function Settings:saveProfile(name, profile_data)
    if type(name) ~= "string" then return false, "profile name required" end
    local clean_name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if clean_name == "" then return false, "profile name required" end

    local source = profile_data
    if type(source) ~= "table" then
        source = {}
        for _, field in ipairs(PROFILE_FIELDS) do
            source[field] = self:get(field)
        end
    end
    local entry = sanitizeProfile(clean_name, source)

    local profiles = self:getProfiles()
    local replaced = false
    for i, p in ipairs(profiles) do
        if p.name == clean_name then
            profiles[i] = entry
            replaced = true
            break
        end
    end
    if not replaced then
        profiles[#profiles + 1] = entry
    end

    self:set("server_profiles", profiles)
    if profile_data == nil or self:getActiveProfileName() == clean_name then
        self:set("active_profile", clean_name)
    end
    return true, entry
end

-- 1-tap switch to a saved server profile by name.
function Settings:switchProfile(name)
    if type(name) ~= "string" or name == "" then
        return false, "profile name required"
    end
    local profiles = self:getProfiles()
    for _, p in ipairs(profiles) do
        if p.name == name then
            for _, field in ipairs(PROFILE_FIELDS) do
                self:set(field, p[field])
            end
            self:set("active_profile", p.name)
            return true, p
        end
    end
    return false, "profile not found"
end

function Settings:deleteProfile(name)
    if type(name) ~= "string" or name == "" then return false end
    local profiles = self:getProfiles()
    local kept = {}
    local removed = false
    for _, p in ipairs(profiles) do
        if p.name == name then
            removed = true
        else
            kept[#kept + 1] = p
        end
    end
    if not removed then return false end
    self:set("server_profiles", kept)
    if self:getActiveProfileName() == name then
        self:set("active_profile", "")
    end
    return true
end

-- Folder for downloads, or nil when there is nowhere to put them. A new install has neither
-- download_dir nor home_dir: KOReader itself then uses the home folder of the device.
function Settings:getEffectiveDownloadDir()
    local custom = self:get("download_dir", "")
    if type(custom) == "string" and custom ~= "" then
        return custom
    end
    if G_reader_settings and G_reader_settings.readSetting then
        local home = G_reader_settings:readSetting("home_dir")
        if type(home) == "string" and home ~= "" then
            return home
        end
    end
    local ok, Device = pcall(require, "device")
    local device_home = ok and type(Device) == "table" and Device.home_dir
    if type(device_home) == "string" and device_home ~= "" then
        return (device_home:gsub("/+$", "")) .. "/Manga"
    end
    return nil
end

return Settings
