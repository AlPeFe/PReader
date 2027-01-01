-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Settings
-- `show` presents the settings full screen from the hub; `buildMenuTable` keeps KOReader's touch menu
-- format. Keys and passwords use masked inputs; the login password is never stored.
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local PathChooser = require("ui/widget/pathchooser")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")

local L10n = require("common/l10n")
local _ = L10n.t
local Feedback = require("ui/feedback")
local KomgaClient = require("api/komga_client")
local KomgaParse = require("api/komga_parse")
local Messages = require("common/messages")
local NameTemplate = require("domain/name_template")
local TextFilter = require("common/textfilter")

local SettingsMenu = {}

local trim = TextFilter.trim

local function maskKey(key)
    if type(key) ~= "string" or key == "" then return _("not set") end
    if #key <= 6 then return "••••••" end
    return key:sub(1, 3) .. "••••••" .. key:sub(-3)
end

local function displayUrl(url)
    if type(url) ~= "string" or url == "" or url == "https://" or url == "http://" then return "" end
    return url
end

-- Values stored in the settings file -> words for the reader, in the order a tap cycles through.
local IMAGE_FORMATS = {
    { "jpeg", function() return "JPEG" end },
    { "png", function() return "PNG" end },
    { "off", function() return _("Off") end },
}
local PULL_MODES = {
    { "prompt", function() return _("Ask first") end },
    { "silent", function() return _("Automatic") end },
    { "off", function() return _("Never") end },
}

local function choiceLabel(choices, current)
    for __, c in ipairs(choices) do
        if c[1] == current then return c[2]() end
    end
    return choices[1][2]()
end

local function nextChoice(choices, current)
    for i, c in ipairs(choices) do
        if c[1] == current then return choices[i % #choices + 1][1] end
    end
    return choices[1][1]
end

-- Check the connection and tell the result. on_ok runs only when it worked.
local function testConnection(plugin, on_ok)
    if Feedback.needsServer(plugin) then return end
    Feedback.load(plugin, _("Checking the connection…"), function()
        local ok, res = plugin.client:ping()
        if not ok then return nil, res end
        return type(res) == "table" and res or {}
    end, function(user)
        local name = user.email or user.id
        Feedback.info(name and L10n.f("Connected as %1.", name) or _("Connected."))
        if on_ok then UIManager:nextTick(on_ok) end
    end)
end

local function clientFor(settings, url)
    return KomgaClient.new{
        base_url = url,
        allow_insecure_tls = settings:get("allow_insecure_tls", false),
        ca_bundle_path = settings:get("ca_bundle_path", ""),
        cf_access_client_id = settings:get("cf_access_client_id", ""),
        cf_access_client_secret = settings:get("cf_access_client_secret", ""),
    }
end

-- Create an API key with user and password. The password only lives in this call.
local function showLogin(plugin, on_done)
    local s = plugin.settings
    local url = displayUrl(s:get("server_url", ""))
    if url == "" then
        Feedback.info(_("Enter the server address first."))
        return
    end
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Log in to Komga"),
        fields = {
            { text = "", hint = _("Email") },
            { text = "", hint = _("Password (it is not saved)"), text_type = "password" },
        },
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Log in"),
                is_enter_default = true,
                callback = function()
                    local fields = dialog:getFields()
                    local user, password = trim(fields[1]), fields[2] or ""
                    if user == "" or password == "" then
                        Feedback.info(_("Enter the email and the password."))
                        return
                    end
                    UIManager:close(dialog)
                    Feedback.load(plugin, _("Logging in…"), function()
                        return clientFor(s, url):generateApiKey(user, password, "PReader")
                    end, function(key)
                        s:set("api_key", key)
                        s:save()
                        plugin:rebuildClient()
                        Feedback.info(_("Done. The password was not saved."))
                        if on_done then UIManager:nextTick(on_done) end
                    end)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Address + key in one dialog: all that is needed to start.
function SettingsMenu.showServerSetup(plugin, on_done)
    local s = plugin.settings
    local dialog
    -- Returns false when the address is missing. The key may be empty (login creates it).
    local function store()
        local fields = dialog:getFields()
        local url = KomgaParse.normalizeBase(trim(fields[1]))
        if displayUrl(url) == "" then
            Feedback.info(_("Enter the server address first."))
            return false
        end
        s:set("server_url", url)
        s:set("api_key", trim(fields[2]))
        s:save()
        plugin:rebuildClient()
        UIManager:close(dialog)
        return true
    end

    dialog = MultiInputDialog:new{
        title = _("Komga server"),
        fields = {
            {
                description = _("Address (http:// for a home server without certificate)"),
                text = displayUrl(s:get("server_url", "")),
                hint = "http://192.168.1.10:25600",
            },
            {
                description = _("API key (Komga: My account, API keys)"),
                text = s:get("api_key", ""),
                hint = _("API key"),
                text_type = "password",
            },
        },
        buttons = {
            {
                { text = _("Use email and password…"), callback = function()
                    if store() then showLogin(plugin, on_done) end
                end },
            },
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = _("Save and check"),
                    is_enter_default = true,
                    callback = function()
                        if not store() then return end
                        if plugin.client then
                            testConnection(plugin, on_done)
                        else
                            Feedback.info(_("The API key is missing."))
                        end
                        if on_done then on_done() end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function SettingsMenu.buildMenuTable(plugin)
    local s = plugin.settings

    local function changed(tm)
        s:save()
        if tm and tm.updateItems then tm:updateItems() end
    end

    local function toggle(text, key, default)
        return {
            text = text,
            checked_func = function() return s:get(key, default) == true end,
            keep_menu_open = true,
            callback = function(tm)
                s:set(key, not s:get(key, default))
                changed(tm)
            end,
        }
    end

    local function cycle(label, key, default, choices)
        return {
            text_func = function() return label(choiceLabel(choices, s:get(key, default))) end,
            keep_menu_open = true,
            callback = function(tm)
                s:set(key, nextChoice(choices, s:get(key, default)))
                changed(tm)
            end,
        }
    end

    -- opts: { title, info, key, default, min, max, step, label(value) }
    local function number(opts)
        return {
            separator = opts.separator,
            text_func = function() return opts.label(s:get(opts.key, opts.default)) end,
            keep_menu_open = true,
            callback = function(tm)
                UIManager:show(SpinWidget:new{
                    title_text = opts.title,
                    info_text = opts.info,
                    value = s:get(opts.key, opts.default),
                    value_min = opts.min,
                    value_max = opts.max,
                    value_step = opts.step or 1,
                    ok_text = _("Save"),
                    callback = function(spin)
                        s:set(opts.key, spin.value)
                        changed(tm)
                    end,
                })
            end,
        }
    end

    -- Masked text setting that belongs to the connection.
    local function secret(label, title, description, key)
        return {
            text_func = function() return label(maskKey(s:get(key, ""))) end,
            keep_menu_open = true,
            callback = function(tm)
                Feedback.prompt{
                    title = title,
                    description = description,
                    input = s:get(key, ""),
                    text_type = "password",
                    on_ok = function(text)
                        s:set(key, trim(text))
                        plugin:rebuildClient()
                        changed(tm)
                    end,
                }
            end,
        }
    end

    local function saveProfile(tm)
        Feedback.prompt{
            title = _("Save this server as…"),
            description = _("Handy to switch between home and away."),
            input = s:getActiveProfileName(),
            hint = _("Home"),
            on_ok = function(text)
                local name = trim(text)
                if name == "" then return false end
                local ok, err = s:saveProfile(name)
                if not ok then
                    Feedback.error(err)
                    return false
                end
                changed(tm)
            end,
        }
    end

    local function profileItems()
        local items = {}
        for __, profile in ipairs(s:getProfiles()) do
            items[#items + 1] = {
                text = profile.name .. " · " .. profile.server_url,
                checked_func = function() return s:getActiveProfileName() == profile.name end,
                keep_menu_open = true,
                callback = function(tm)
                    if s:switchProfile(profile.name) then
                        plugin:rebuildClient()
                        changed(tm)
                    end
                end,
                hold_callback = function(tm)
                    UIManager:show(ConfirmBox:new{
                        text = L10n.f("Delete the saved server “%1”?", profile.name),
                        ok_text = _("Delete"),
                        cancel_text = _("Cancel"),
                        ok_callback = function()
                            s:deleteProfile(profile.name)
                            changed(tm)
                        end,
                    })
                end,
            }
        end
        items[#items + 1] = {
            text = _("Save the current server…"),
            keep_menu_open = true,
            callback = saveProfile,
        }
        if #items > 1 then
            items[#items + 1] = { text = _("Long-press a server to delete it"), enabled = false }
        end
        return items
    end

    local function chooseFolder(tm)
        UIManager:show(PathChooser:new{
            select_file = false,
            path = s:getEffectiveDownloadDir() or "/",
            onConfirm = function(dir_path)
                s:set("download_dir", dir_path)
                changed(tm)
            end,
        })
    end

    local function editFilename(tm)
        local flat = not s:get("download_to_series_subfolder", true) and not s:get("download_to_library_subfolder", false)
        Feedback.prompt{
            title = _("File name"),
            description = _("You can use {series}, {title} and {number}. {number} is required."),
            input = s:get("filename_template", "{number}"),
            on_ok = function(text)
                local valid, kind, detail = NameTemplate.validate(text, { flat = flat })
                if not valid then
                    Feedback.info(kind == "unknown" and L10n.f("“{%1}” is not a valid field.", tostring(detail))
                        or kind == "missing_number" and _("The name must include {number}.")
                        or kind == "missing_series" and _("Without folders per series, the name must include {series}.")
                        or _("That name is not valid."))
                    return false
                end
                s:set("filename_template", text)
                changed(tm)
            end,
        }
    end

    local function toggleInsecureTls(tm)
        local function set(on)
            s:set("allow_insecure_tls", on)
            plugin:rebuildClient()
            changed(tm)
        end
        if s:get("allow_insecure_tls", false) then
            set(false)
            return
        end
        UIManager:show(ConfirmBox:new{
            text = _("Without checking the certificate, someone on the network could pose as your server and get your key.\nUse it only with your own server at home."),
            ok_text = _("Allow"),
            cancel_text = _("Cancel"),
            ok_callback = function() set(true) end,
        })
    end

    return {
        {
            text = _("Server"),
            sub_item_table = {
                {
                    text_func = function()
                        local url = displayUrl(s:get("server_url", ""))
                        return L10n.f("Address and key: %1", url ~= "" and url or _("not set"))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        SettingsMenu.showServerSetup(plugin, function() changed(tm) end)
                    end,
                },
                {
                    text = _("Log in with email and password…"),
                    keep_menu_open = true,
                    callback = function(tm) showLogin(plugin, function() changed(tm) end) end,
                },
                {
                    text = _("Check the connection"),
                    keep_menu_open = true,
                    callback = function() testConnection(plugin) end,
                },
                {
                    text_func = function()
                        local active = s:getActiveProfileName()
                        return active ~= "" and L10n.f("Saved servers: %1", active) or _("Saved servers")
                    end,
                    sub_item_table_func = profileItems,
                    separator = true,
                },
                secret(function(v) return L10n.f("Cloudflare Access, Client ID: %1", v) end, "CF-Access-Client-Id",
                    _("Only if your server is behind Cloudflare Access."), "cf_access_client_id"),
                secret(function(v) return L10n.f("Cloudflare Access, Client Secret: %1", v) end, "CF-Access-Client-Secret",
                    _("Only if your server is behind Cloudflare Access."), "cf_access_client_secret"),
                {
                    text = _("Allow a self-signed certificate"),
                    checked_func = function() return s:get("allow_insecure_tls", false) end,
                    check_callback_updates_menu = true,
                    keep_menu_open = true,
                    callback = toggleInsecureTls,
                },
            },
        },
        {
            text = _("Downloads"),
            sub_item_table = {
                {
                    text_func = function()
                        return L10n.f("Folder: %1", s:getEffectiveDownloadDir() or _("not set"))
                    end,
                    keep_menu_open = true,
                    callback = chooseFolder,
                },
                toggle(_("One folder per series"), "download_to_series_subfolder", true),
                toggle(_("One folder per library"), "download_to_library_subfolder", false),
                {
                    text_func = function()
                        return L10n.f("File name: %1", s:get("filename_template", "{number}"))
                    end,
                    keep_menu_open = true,
                    callback = editFilename,
                },
                number{
                    title = _("Chapters suggested by “Next unread ones”"),
                    key = "default_next_n", default = 10, min = 1, max = 100,
                    label = function(v) return L10n.f("“Next unread ones”: %1 chapters", v) end,
                },
                number{
                    title = _("Free space to keep (MB)"),
                    info = _("Downloads stop before going below it. 0 turns it off."),
                    key = "min_free_space_mb", default = 100, min = 0, max = 4096, step = 50,
                    label = function(v)
                        return v > 0 and L10n.f("Always keep free: %1 MB", v) or _("Always keep free: off")
                    end,
                },
                toggle(_("Turn Wi-Fi off after downloading"), "auto_disable_wifi_after_batch", false),
                cycle(function(v) return L10n.f("Convert pages this device can't show: %1", v) end, "convert_unsupported_images", "jpeg", IMAGE_FORMATS),
            },
        },
        {
            text = _("Reading"),
            sub_item_table = {
                toggle(_("Sync progress with Komga"), "use_komga_sync", true),
                cycle(function(v) return L10n.f("Jump to the page saved in Komga: %1", v) end, "sync_pull_strategy", "prompt", PULL_MODES),
                {
                    text_func = function()
                        return L10n.f("Upload pending progress (%1)", plugin.cache:dirtyProgressCount())
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        plugin:uploadPendingProgress(function() changed(tm) end)
                    end,
                    separator = true,
                },
                toggle(_("Right to left for manga"), "auto_manga_mode", true),
                toggle(_("Open the next chapter without asking"), "skip_end_of_book_prompt", false),
                number{
                    title = _("Chapters to download ahead"),
                    info = _("When you open a chapter, the unread ones after it are downloaded. The screen may not respond meanwhile."),
                    key = "auto_prefetch_next", default = 0, min = 0, max = 10,
                    label = function(v)
                        return v > 0 and L10n.f("Download ahead: %1 chapters", v) or _("Download ahead: off")
                    end,
                },
                number{
                    title = _("Chapters to keep per series"),
                    info = _("Older chapters you have finished are deleted from the device. 0 keeps everything."),
                    key = "keep_recent_chapters", default = 0, min = 0, max = 50,
                    label = function(v)
                        return v > 0 and L10n.f("Keep the last %1 chapters of each series", v)
                            or _("Delete finished chapters: off")
                    end,
                },
                number{
                    title = _("Pages to load ahead when reading online"),
                    key = "stream_prefetch_pages", default = 2, min = 0, max = 5,
                    label = function(v) return L10n.f("Online reading, load ahead: %1 pages", v) end,
                },
                cycle(function(v) return L10n.f("Online reading, convert pages: %1", v) end, "stream_convert_format", "jpeg", IMAGE_FORMATS),
            },
        },
        {
            text = _("Screen and storage"),
            sub_item_table = {
                {
                    text_func = function()
                        return L10n.f("View: %1", s:get("view_mode", "grid") == "grid" and _("Covers") or _("List"))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        s:set("view_mode", s:get("view_mode", "grid") == "grid" and "list" or "grid")
                        changed(tm)
                    end,
                },
                number{
                    title = _("Covers per row"),
                    key = "grid_columns", default = 3, min = 2, max = 5,
                    label = function(v) return L10n.f("Covers per row: %1", v) end,
                },
                number{
                    title = _("Rows of covers per page"),
                    key = "grid_rows", default = 2, min = 1, max = 4,
                    label = function(v) return L10n.f("Rows of covers per page: %1", v) end,
                    separator = true,
                },
                toggle(_("Download covers"), "cache_covers", true),
                {
                    text_func = function()
                        local st = plugin.cover_cache:getStats()
                        return L10n.f("Delete saved covers (%1)", Messages.size(st.total_bytes))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        plugin.cover_cache:clear()
                        changed(tm)
                    end,
                },
                {
                    text_func = function()
                        return L10n.f("Delete pages read online (%1)",
                            Messages.size(plugin.page_streamer:getStats().total_bytes))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        plugin.page_streamer:clear()
                        changed(tm)
                    end,
                },
                {
                    text = _("Delete saved lists (downloads are kept)"),
                    keep_menu_open = true,
                    callback = function()
                        plugin.cache:clearMetadata()
                        Feedback.info(_("Saved lists deleted."))
                    end,
                },
            },
        },
    }
end

local function itemText(item)
    if item.text_func then return item.text_func() end
    return item.text
end

-- Full screen settings. The same tables KOReader's touch menu uses, one level at a time.
function SettingsMenu.show(plugin, on_close)
    local menu
    local levels = { {
        title = _("Komga settings"),
        items = function() return SettingsMenu.buildMenuTable(plugin) end,
        page = 1,
    } }
    local render

    -- What item callbacks receive instead of a TouchMenu.
    local handle = {
        updateItems = function() render() end,
        closeMenu = function() if menu then UIManager:close(menu) end end,
    }

    local function convert(items)
        local out = {}
        for i, item in ipairs(items) do
            local has_children = item.sub_item_table or item.sub_item_table_func
            local mandatory
            if item.checked_func then
                mandatory = item.checked_func() and _("On") or _("Off")
            elseif has_children then
                mandatory = "›"
            end
            out[i] = { text = itemText(item), mandatory = mandatory, dim = item.enabled == false, source = item }
        end
        return out
    end

    render = function()
        if not menu then return end
        local level = levels[#levels]
        menu.page = level.page
        menu:switchItemTable(level.title, convert(level.items()), -1)
    end

    local function enter(item)
        levels[#levels].page = menu.page
        levels[#levels + 1] = {
            title = itemText(item),
            items = item.sub_item_table_func or function() return item.sub_item_table end,
            page = 1,
        }
        menu.paths = levels
        render()
    end

    local function leave()
        if #levels == 1 then
            UIManager:close(menu)
            return
        end
        table.remove(levels)
        render()
    end

    menu = Menu:new{
        title = levels[1].title,
        item_table = convert(levels[1].items()),
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        is_enable_shortcut = false,
        items_per_page = 12,
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        onReturn = leave,
        onClose = function() leave() return true end,
        onMenuSelect = function(self_menu, entry)
            local item = entry.source
            if item.enabled == false then return true end
            if item.sub_item_table or item.sub_item_table_func then
                enter(item)
                return true
            end
            levels[#levels].page = self_menu.page
            if item.callback then item.callback(handle) end
            return true
        end,
        onMenuHold = function(self_menu, entry)
            local item = entry.source
            levels[#levels].page = self_menu.page
            if item.hold_callback then item.hold_callback(handle) end
            return true
        end,
    }
    local close_widget = menu.onCloseWidget
    menu.onCloseWidget = function(self_menu)
        if close_widget then close_widget(self_menu) end
        menu = nil
        if on_close then UIManager:nextTick(on_close) end
    end
    -- The footer arrow also leaves the first level, back to the hub.
    menu.paths = levels
    menu:switchItemTable(nil, nil, -1)
    UIManager:show(menu)
    return menu
end

return SettingsMenu
