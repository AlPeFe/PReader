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
    block_timeout = 15,               -- Per-read stall timeout (seconds)
    total_timeout = -1,               -- Uncapped total download duration (large CBZ support)

    -- Download & Naming
    download_dir = "",                -- Empty = fallback to KOReader home_dir
    download_to_library_subfolder = false,
    download_to_series_subfolder = true,
    filename_template = "{number}",
    default_next_n = 10,
    auto_disable_wifi_after_batch = false,

    -- Reader & Sync
    use_komga_sync = true,
    sync_pull_strategy = "prompt",    -- "prompt" | "silent" | "off"
    auto_prefetch_next = 2,           -- Prefetch next N chapters automatically
    keep_recent_chapters = 0,         -- 0 = keep all; >0 removes older finished chapter files (keeps .sdr)
    auto_manga_mode = true,           -- Auto RTL + PReader Manga Mode for RIGHT_TO_LEFT manga
    skip_end_of_book_prompt = false,

    -- Image Compatibility
    convert_unsupported_images = "jpeg", -- "jpeg" | "png" | "off"

    -- UI & Cover Cache
    view_mode = "grid",               -- "grid" (3x3 color covers) | "list"
    grid_columns = 3,
    grid_rows = 3,
    list_rows = 6,
    cache_covers = true,
    never_update_covers = false,
    cover_cache_max_mb = 64,
    cover_cache_max_files = 500,
    writers_only_authors = false,
}

local function copyDefaults()
    local t = {}
    for k, v in pairs(Settings.DEFAULTS) do
        t[k] = v
    end
    return t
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
                self.data[k] = v
            else
                self.data[k] = default_val
            end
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
    return nil
end

return Settings
