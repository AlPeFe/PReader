-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Settings Menu Builder
-- Masked API key / password inputs, Basic Auth API key generator (never persists password!),
-- strict TLS toggle, download dir & naming templates, sync, prefetch, cleanup, and cache management.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local PathChooser = require("ui/widget/pathchooser")
local SpinWidget = require("ui/widget/spinwidget")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template

local L10n = require("common/l10n")
local _ = L10n.t
local KomgaClient = require("api/komga_client")
local KomgaParse = require("api/komga_parse")
local NameTemplate = require("domain/name_template")

local SettingsMenu = {}

local function formatBytes(bytes)
    bytes = tonumber(bytes) or 0
    if bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.0f KB", bytes / 1024)
    end
    return tostring(bytes) .. " B"
end

local function maskKey(key)
    if type(key) ~= "string" or key == "" then return _("(not set)") end
    if #key <= 6 then return "••••••" end
    return key:sub(1, 3) .. "••••••" .. key:sub(-3)
end

function SettingsMenu.buildMenuTable(plugin)
    local s = plugin.settings

    local function promptServerUrl(touchmenu_instance)
        local dlg
        dlg = InputDialog:new{
            title = _("Komga Server URL"),
            description = _("Defaults to https:// if no scheme is given."),
            input = s:get("server_url", "https://"),
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local raw = dlg:getInputText()
                        UIManager:close(dlg)
                        local norm = KomgaParse.normalizeBase(raw)
                        s:set("server_url", norm ~= "" and norm or "https://")
                        s:save()
                        plugin:rebuildClient()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function promptApiKey(touchmenu_instance)
        local dlg
        dlg = InputDialog:new{
            title = _("Komga API Key"),
            description = _("Enter your Komga API Key (masked input)."),
            input = s:get("api_key", ""),
            text_type = "password",
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local key = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dlg)
                        s:set("api_key", key)
                        s:save()
                        plugin:rebuildClient()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function promptCfAccessClientId(touchmenu_instance)
        local dlg
        dlg = InputDialog:new{
            title = _("Cloudflare Access Client ID"),
            description = _("Optional CF-Access-Client-Id header for Zero Trust tunnels (masked)."),
            input = s:get("cf_access_client_id", ""),
            text_type = "password",
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local val = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dlg)
                        s:set("cf_access_client_id", val)
                        s:save()
                        plugin:rebuildClient()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function promptCfAccessClientSecret(touchmenu_instance)
        local dlg
        dlg = InputDialog:new{
            title = _("Cloudflare Access Client Secret"),
            description = _("Optional CF-Access-Client-Secret header for Zero Trust tunnels (masked, redacted from logs)."),
            input = s:get("cf_access_client_secret", ""),
            text_type = "password",
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local val = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dlg)
                        s:set("cf_access_client_secret", val)
                        s:save()
                        plugin:rebuildClient()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function promptSaveProfile(touchmenu_instance)
        local dlg
        dlg = InputDialog:new{
            title = _("Save Server Profile"),
            description = _("Save current URL, API key, TLS, and Cloudflare Access headers (e.g. 'Home LAN' or 'Remote HTTPS')."),
            input = s:getActiveProfileName() ~= "" and s:getActiveProfileName() or "Home LAN",
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save Profile"),
                    is_enter_default = true,
                    callback = function()
                        local name = (dlg:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dlg)
                        if name == "" then
                            UIManager:show(InfoMessage:new{ text = _("Profile name cannot be empty."), timeout = 2 })
                            return
                        end
                        local ok, err = s:saveProfile(name)
                        if ok then
                            s:save()
                            UIManager:show(InfoMessage:new{
                                text = T(_("Saved server profile '%1'."), name),
                                timeout = 2,
                            })
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        else
                            UIManager:show(InfoMessage:new{ text = tostring(err), timeout = 3 })
                        end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function buildProfilesSubMenu()
        local items = {}
        local profiles = s:getProfiles()
        local active = s:getActiveProfileName()

        for __, prof in ipairs(profiles) do
            local p = prof
            items[#items + 1] = {
                text = T(_("%1 (%2)"), p.name, p.server_url),
                checked_func = function() return s:getActiveProfileName() == p.name end,
                keep_menu_open = true,
                callback = function(tm)
                    local ok = s:switchProfile(p.name)
                    if ok then
                        s:save()
                        plugin:rebuildClient()
                        UIManager:show(InfoMessage:new{
                            text = T(_("Switched Komga server to '%1'."), p.name),
                            timeout = 2,
                        })
                        if tm then tm:updateItems() end
                    end
                end,
            }
        end

        if #profiles == 0 then
            items[#items + 1] = {
                text = _("(No saved profiles yet)"),
                enabled = false,
            }
        else
            items[#items].separator = true
        end

        items[#items + 1] = {
            text = _("Save Current Server as Profile…"),
            keep_menu_open = true,
            callback = promptSaveProfile,
        }

        if #profiles > 0 then
            local del_items = {}
            for __, prof in ipairs(profiles) do
                local p = prof
                del_items[#del_items + 1] = {
                    text = T(_("Delete '%1'"), p.name),
                    keep_menu_open = true,
                    callback = function(tm)
                        UIManager:show(ConfirmBox:new{
                            text = T(_("Delete saved server profile '%1'?"), p.name),
                            ok_text = _("Delete"),
                            ok_callback = function()
                                s:deleteProfile(p.name)
                                s:save()
                                if tm then tm:updateItems() end
                            end,
                        })
                    end,
                }
            end
            items[#items + 1] = {
                text = _("Delete Saved Profile"),
                sub_item_table = del_items,
            }
        end

        local _unused_active = active
        return items
    end

    local function promptBasicAuthKeyGen(touchmenu_instance)
        local url = s:get("server_url", "")
        if url == "" or url == "https://" or url == "http://" then
            UIManager:show(InfoMessage:new{ text = _("Set the Komga Server URL first."), timeout = 3 })
            return
        end
        local dlg
        dlg = MultiInputDialog:new{
            title = _("Generate API Key via Login"),
            fields = {
                {
                    text = "",
                    hint = _("Email / Username"),
                },
                {
                    text = "",
                    hint = _("Password (never saved)"),
                    text_type = "password",
                },
            },
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Generate Key"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dlg:getFields()
                        local user = (fields[1] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        local pass = fields[2] or ""
                        UIManager:close(dlg)
                        if user == "" or pass == "" then
                            UIManager:show(InfoMessage:new{ text = _("Username and password are required."), timeout = 3 })
                            return
                        end
                        plugin:runOnline(function()
                            Trapper:wrap(function()
                                Trapper:info(_("Authenticating and generating API key…"))
                                local tmp_client = KomgaClient.new{
                                    base_url = url,
                                    allow_insecure_tls = s:get("allow_insecure_tls", false),
                                    ca_bundle_path = s:get("ca_bundle_path", ""),
                                    cf_access_client_id = s:get("cf_access_client_id", ""),
                                    cf_access_client_secret = s:get("cf_access_client_secret", ""),
                                }
                                local key, err = tmp_client:generateApiKey(user, pass, "PReader Komga Extension")
                                -- Explicitly drop local password reference
                                pass = nil
                                Trapper:clear()
                                if not key then
                                    UIManager:show(InfoMessage:new{
                                        text = T(_("Failed to generate API key: %1"), tostring(err)),
                                        timeout = 4,
                                    })
                                    return
                                end
                                s:set("api_key", key)
                                s:save()
                                plugin:rebuildClient()
                                if touchmenu_instance then touchmenu_instance:updateItems() end
                                UIManager:show(InfoMessage:new{
                                    text = _("API key generated and saved! Your password was not stored."),
                                    timeout = 3,
                                })
                            end)
                        end)
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function testConnection()
        if not plugin.client then
            UIManager:show(InfoMessage:new{ text = _("Configure Server URL and API Key first."), timeout = 3 })
            return
        end
        plugin:runOnline(function()
            Trapper:wrap(function()
                Trapper:info(_("Testing Komga connection…"))
                local ok, res = plugin.client:ping()
                Trapper:clear()
                if ok then
                    local email = type(res) == "table" and (res.email or res.id) or "OK"
                    UIManager:show(InfoMessage:new{
                        text = T(_("Connected to Komga as %1!"), tostring(email)),
                        timeout = 3,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = T(_("Connection failed: %1"), tostring(res)),
                        timeout = 4,
                    })
                end
            end)
        end)
    end

    local function chooseDownloadDir(touchmenu_instance)
        local start_path = s:getEffectiveDownloadDir() or "/"
        local chooser = PathChooser:new{
            select_file = false,
            path = start_path,
            onConfirm = function(dir_path)
                s:set("download_dir", dir_path)
                s:save()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
        }
        UIManager:show(chooser)
    end

    local function promptFilenameTemplate(touchmenu_instance)
        local dlg
        local flat = (not s:get("download_to_series_subfolder", true)) and (not s:get("download_to_library_subfolder", false))
        dlg = InputDialog:new{
            title = _("Filename Template"),
            description = _("Placeholders: {series}, {title}, {number} (must include {number})."),
            input = s:get("filename_template", "{number}"),
            buttons = {{
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local tpl = dlg:getInputText() or ""
                        local valid, kind, detail = NameTemplate.validate(tpl, { flat = flat })
                        if not valid then
                            local msg = kind == "unknown" and T(_("Unknown placeholder: {%1}"), tostring(detail))
                                or kind == "missing_number" and _("Template must contain {number}.")
                                or kind == "missing_series" and _("Flat downloads must contain {series}.")
                                or _("Invalid template.")
                            UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
                            return
                        end
                        UIManager:close(dlg)
                        s:set("filename_template", tpl)
                        s:save()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        dlg:onShowKeyboard()
    end

    local function spinSetting(title, key, min_v, max_v, step, touchmenu_instance)
        local spin = SpinWidget:new{
            title_text = title,
            value = s:get(key, min_v),
            value_min = min_v,
            value_max = max_v,
            value_step = step or 1,
            ok_text = _("Save"),
            callback = function(w)
                s:set(key, w.value)
                s:save()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
        }
        UIManager:show(spin)
    end

    return {
        {
            text = _("Browse Komga Manga"),
            callback = function()
                plugin:showBrowser()
            end,
        },
        {
            text_func = function()
                local n = #plugin.cache:getSubscribedSeriesIds()
                return T(_("★ Sync Subscriptions (%1 series)"), n)
            end,
            callback = function()
                plugin:syncSubscriptions()
            end,
        },
        {
            text = _("Downloaded / Offline Library"),
            callback = function()
                plugin:showOfflineLibrary()
            end,
        },
        {
            text_func = function()
                local st = plugin.queue:getStats()
                return T(_("Download Queue (%1 active)"), st.active)
            end,
            callback = function()
                plugin:showQueueDialog()
            end,
            separator = true,
        },
        {
            text = _("Server & Security"),
            sub_item_table = {
                {
                    text_func = function()
                        local active = s:getActiveProfileName()
                        return T(_("Server Profiles (%1)"), active ~= "" and active or _("Custom"))
                    end,
                    sub_item_table_func = buildProfilesSubMenu,
                    separator = true,
                },
                {
                    text_func = function()
                        return T(_("Server URL: %1"), s:get("server_url", "https://"))
                    end,
                    keep_menu_open = true,
                    callback = promptServerUrl,
                },
                {
                    text_func = function()
                        return T(_("API Key: %1"), maskKey(s:get("api_key", "")))
                    end,
                    keep_menu_open = true,
                    callback = promptApiKey,
                },
                {
                    text = _("Login & Auto-Generate API Key…"),
                    keep_menu_open = true,
                    callback = promptBasicAuthKeyGen,
                },
                {
                    text = _("Test Connection"),
                    keep_menu_open = true,
                    callback = testConnection,
                    separator = true,
                },
                {
                    text_func = function()
                        return T(_("CF-Access-Client-Id: %1"), maskKey(s:get("cf_access_client_id", "")))
                    end,
                    keep_menu_open = true,
                    callback = promptCfAccessClientId,
                },
                {
                    text_func = function()
                        return T(_("CF-Access-Client-Secret: %1"), maskKey(s:get("cf_access_client_secret", "")))
                    end,
                    keep_menu_open = true,
                    callback = promptCfAccessClientSecret,
                    separator = true,
                },
                {
                    text = _("Allow self-signed / insecure TLS (LAN only)"),
                    checked_func = function() return s:get("allow_insecure_tls", false) end,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        local cur = s:get("allow_insecure_tls", false)
                        if not cur then
                            UIManager:show(ConfirmBox:new{
                                text = _("Disabling TLS certificate verification makes HTTPS vulnerable to MITM attacks. Enable only for trusted self-signed LAN servers?"),
                                ok_text = _("Enable Insecure TLS"),
                                ok_callback = function()
                                    s:set("allow_insecure_tls", true)
                                    s:save()
                                    plugin:rebuildClient()
                                    if touchmenu_instance then touchmenu_instance:updateItems() end
                                end,
                            })
                        else
                            s:set("allow_insecure_tls", false)
                            s:save()
                            plugin:rebuildClient()
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end
                    end,
                },
            },
        },
        {
            text = _("Downloads & Naming"),
            sub_item_table = {
                {
                    text_func = function()
                        return T(_("Download Folder: %1"), s:getEffectiveDownloadDir() or _("(home dir)"))
                    end,
                    keep_menu_open = true,
                    callback = chooseDownloadDir,
                },
                {
                    text = _("Group by Series Subfolder"),
                    checked_func = function() return s:get("download_to_series_subfolder", true) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("download_to_series_subfolder", not s:get("download_to_series_subfolder", true))
                        s:save()
                    end,
                },
                {
                    text = _("Group by Library Subfolder"),
                    checked_func = function() return s:get("download_to_library_subfolder", false) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("download_to_library_subfolder", not s:get("download_to_library_subfolder", false))
                        s:save()
                    end,
                },
                {
                    text_func = function()
                        return T(_("Filename Template: %1"), s:get("filename_template", "{number}"))
                    end,
                    keep_menu_open = true,
                    callback = promptFilenameTemplate,
                },
                {
                    text_func = function()
                        return T(_("Default Next-N Chapters: %1"), s:get("default_next_n", 10))
                    end,
                    keep_menu_open = true,
                    callback = function(tm) spinSetting(_("Default Next-N Chapters"), "default_next_n", 1, 100, 1, tm) end,
                },
                {
                    text_func = function()
                        local mb = s:get("min_free_space_mb", 100)
                        return mb > 0 and T(_("Low-Storage Guardrail: %1 MB min free"), mb)
                            or _("Low-Storage Guardrail: Off")
                    end,
                    keep_menu_open = true,
                    callback = function(tm) spinSetting(_("Minimum Free Space (MB, 0 = off)"), "min_free_space_mb", 0, 4096, 50, tm) end,
                },
                {
                    text = _("Auto-Disable Wi-Fi After Batch Download"),
                    checked_func = function() return s:get("auto_disable_wifi_after_batch", false) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("auto_disable_wifi_after_batch", not s:get("auto_disable_wifi_after_batch", false))
                        s:save()
                    end,
                },
                {
                    text_func = function()
                        return T(_("Convert AVIF/HEIF/JXL Pages: %1"), s:get("convert_unsupported_images", "jpeg"))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        local order = { jpeg = "png", png = "off", off = "jpeg" }
                        local cur = s:get("convert_unsupported_images", "jpeg")
                        s:set("convert_unsupported_images", order[cur] or "jpeg")
                        s:save()
                        if tm then tm:updateItems() end
                    end,
                },
            },
        },
        {
            text = _("Reading & Sync"),
            sub_item_table = {
                {
                    text = _("Two-Way Komga Progress Sync"),
                    checked_func = function() return s:get("use_komga_sync", true) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("use_komga_sync", not s:get("use_komga_sync", true))
                        s:save()
                    end,
                },
                {
                    text_func = function()
                        return T(_("Pull Progress Mode: %1"), s:get("sync_pull_strategy", "prompt"))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        local next_mode = { prompt = "silent", silent = "off", off = "prompt" }
                        s:set("sync_pull_strategy", next_mode[s:get("sync_pull_strategy", "prompt")] or "prompt")
                        s:save()
                        if tm then tm:updateItems() end
                    end,
                },
                {
                    text_func = function()
                        return T(_("Flush Offline Progress Queue (%1 pending)"), plugin.cache:dirtyProgressCount())
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        plugin:runOnline(function()
                            local res = plugin.sync_engine:flushDirtyQueue()
                            UIManager:show(InfoMessage:new{
                                text = T(_("Synced %1 chapter(s), %2 failed, %3 remaining."), res.flushed, res.failed, res.remaining),
                                timeout = 3,
                            })
                            if tm then tm:updateItems() end
                        end)
                    end,
                },
                {
                    text = _("Auto-Manga Mode (RTL for RIGHT_TO_LEFT)"),
                    checked_func = function() return s:get("auto_manga_mode", true) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("auto_manga_mode", not s:get("auto_manga_mode", true))
                        s:save()
                    end,
                },
                {
                    text_func = function()
                        return T(_("Auto-Prefetch Next Chapters: %1"), s:get("auto_prefetch_next", 2))
                    end,
                    keep_menu_open = true,
                    callback = function(tm) spinSetting(_("Auto-Prefetch Next N Chapters"), "auto_prefetch_next", 0, 10, 1, tm) end,
                },
                {
                    text_func = function()
                        local k = s:get("keep_recent_chapters", 0)
                        return k > 0 and T(_("Keep Recent Chapters: %1 (cleans older finished)"), k)
                            or _("Keep Recent Chapters: Off (keep all)")
                    end,
                    keep_menu_open = true,
                    callback = function(tm) spinSetting(_("Keep Recent Chapters (0 = off)"), "keep_recent_chapters", 0, 50, 1, tm) end,
                },
                {
                    text = _("Auto-Open Next Chapter Without Prompt"),
                    checked_func = function() return s:get("skip_end_of_book_prompt", false) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("skip_end_of_book_prompt", not s:get("skip_end_of_book_prompt", false))
                        s:save()
                    end,
                },
            },
        },
        {
            text = _("Display & Cache"),
            sub_item_table = {
                {
                    text_func = function()
                        return T(_("View Mode: %1"), s:get("view_mode", "grid") == "grid" and _("Grid (3x3 Covers)") or _("List"))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        local next_v = s:get("view_mode", "grid") == "grid" and "list" or "grid"
                        s:set("view_mode", next_v)
                        s:save()
                        if tm then tm:updateItems() end
                    end,
                },
                {
                    text = _("Cache Color Covers"),
                    checked_func = function() return s:get("cache_covers", true) end,
                    keep_menu_open = true,
                    callback = function()
                        s:set("cache_covers", not s:get("cache_covers", true))
                        s:save()
                    end,
                },
                {
                    text_func = function()
                        local st = plugin.cover_cache:getStats()
                        return T(_("Cover Cache: %1 files (%2)"), st.count, formatBytes(st.total_bytes))
                    end,
                    enabled = false,
                },
                {
                    text = _("Clear Cover Cache (Delete Files)"),
                    keep_menu_open = true,
                    callback = function(tm)
                        local deleted = plugin.cover_cache:clear()
                        UIManager:show(InfoMessage:new{
                            text = T(_("Deleted %1 cached cover file(s)."), deleted),
                            timeout = 2,
                        })
                        if tm then tm:updateItems() end
                    end,
                    separator = true,
                },
                {
                    text_func = function()
                        return T(_("Stream Prefetch Pages: %1"), s:get("stream_prefetch_pages", 2))
                    end,
                    keep_menu_open = true,
                    callback = function(tm) spinSetting(_("Stream Prefetch Pages (0-5)"), "stream_prefetch_pages", 0, 5, 1, tm) end,
                },
                {
                    text_func = function()
                        return T(_("Stream Image Conversion: %1"), s:get("stream_convert_format", "jpeg"))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        local order = { jpeg = "png", png = "off", off = "jpeg" }
                        local cur = s:get("stream_convert_format", "jpeg")
                        s:set("stream_convert_format", order[cur] or "jpeg")
                        s:save()
                        if tm then tm:updateItems() end
                    end,
                },
                {
                    text_func = function()
                        local st = plugin.page_streamer and plugin.page_streamer:getStats() or { count = 0, total_bytes = 0 }
                        return T(_("Stream Cache: %1 pages (%2)"), st.count, formatBytes(st.total_bytes))
                    end,
                    enabled = false,
                },
                {
                    text = _("Clear Stream Cache (Delete Pages)"),
                    keep_menu_open = true,
                    callback = function(tm)
                        local deleted = plugin.page_streamer and plugin.page_streamer:clear() or 0
                        UIManager:show(InfoMessage:new{
                            text = T(_("Deleted %1 streamed page(s)."), deleted),
                            timeout = 2,
                        })
                        if tm then tm:updateItems() end
                    end,
                },
                {
                    text = _("Clear Metadata Cache (Keep Downloaded Books)"),
                    keep_menu_open = true,
                    callback = function()
                        plugin.cache:clearMetadata()
                        UIManager:show(InfoMessage:new{ text = _("Metadata cache cleared."), timeout = 2 })
                    end,
                },
            },
        },
    }
end

return SettingsMenu
