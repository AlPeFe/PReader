-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Settings & Multi-Folder Manager Menu
-- Allows adding/removing arbitrary library folders via PathChooser with Auto/Books/Manga tags,
-- configuring open_on_startup, 3x3 grid dimensions, fuzzy grouping, ComicInfo.xml, and cover cache.

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local PathChooser = require("ui/widget/pathchooser")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")

local L10n = require("lib_common/l10n")
local _ = L10n.t
local T = L10n.template

local SettingsMenu = {}

local function kindLabel(kind)
    if kind == "manga" then return _("Manga")
    elseif kind == "books" then return _("Books")
    end
    return _("Auto")
end

local function formatBytes(bytes)
    bytes = tonumber(bytes) or 0
    if bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.0f KB", bytes / 1024)
    end
    return tostring(bytes) .. " B"
end

-- Prompt user to choose folder tag ("auto" | "books" | "manga") for a selected directory.
function SettingsMenu.promptFolderKind(plugin, dir_path, on_selected)
    local dlg
    local function pick(kind)
        UIManager:close(dlg)
        local ok, entry_or_err = plugin.settings:addFolder(dir_path, kind)
        if ok then
            plugin.settings:save()
            UIManager:show(InfoMessage:new{
                text = T("Folder added: %1 (%2)", entry_or_err.label, kindLabel(kind)),
                timeout = 2,
            })
            if type(on_selected) == "function" then
                on_selected(entry_or_err)
            end
        else
            UIManager:show(InfoMessage:new{
                text = tostring(entry_or_err),
                timeout = 3,
            })
        end
    end

    dlg = ButtonDialog:new{
        title = T("Select folder type for:\n%1", dir_path),
        buttons = {
            {{ text = _("Auto (CBZ/CBR = Manga, EPUB/PDF = Books)"), callback = function() pick("auto") end }},
            {{ text = _("Books only"), callback = function() pick("books") end }},
            {{ text = _("Manga only"), callback = function() pick("manga") end }},
            {{ text = _("Cancel"), callback = function() UIManager:close(dlg) end }},
        },
    }
    UIManager:show(dlg)
end

-- Open KOReader PathChooser to add a new library source folder.
function SettingsMenu.promptAddFolder(plugin, on_done)
    local start_path = (G_reader_settings and G_reader_settings:readSetting("home_dir")) or "/mnt/onboard"
    local chooser = PathChooser:new{
        select_directory = true,
        select_file = false,
        show_files = false,
        path = start_path,
        onConfirm = function(dir_path)
            SettingsMenu.promptFolderKind(plugin, dir_path, function()
                plugin:scanLibraryAsync(on_done)
            end)
        end,
    }
    UIManager:show(chooser)
end

-- Standalone Folder Manager dialog (accessible from LibraryBrowser options button).
function SettingsMenu.showFolderManagerDialog(plugin, on_changed)
    local folders = plugin.settings:getFolders()
    local dlg
    local buttons = {}

    for __, f in ipairs(folders) do
        local folder = f
        buttons[#buttons + 1] = {{
            text = string.format("%s  [%s]\n%s", folder.label, kindLabel(folder.kind), folder.path),
            callback = function()
                UIManager:close(dlg)
                local action_dlg
                action_dlg = ButtonDialog:new{
                    title = folder.path,
                    buttons = {
                        {{
                            text = _("Auto (CBZ/CBR = Manga, EPUB/PDF = Books)"),
                            callback = function()
                                UIManager:close(action_dlg)
                                plugin.settings:updateFolderKind(folder.path, "auto")
                                plugin.settings:save()
                                plugin:scanLibraryAsync(on_changed)
                            end,
                        }},
                        {{
                            text = _("Books only"),
                            callback = function()
                                UIManager:close(action_dlg)
                                plugin.settings:updateFolderKind(folder.path, "books")
                                plugin.settings:save()
                                plugin:scanLibraryAsync(on_changed)
                            end,
                        }},
                        {{
                            text = _("Manga only"),
                            callback = function()
                                UIManager:close(action_dlg)
                                plugin.settings:updateFolderKind(folder.path, "manga")
                                plugin.settings:save()
                                plugin:scanLibraryAsync(on_changed)
                            end,
                        }},
                        {{
                            text = _("Remove folder"),
                            callback = function()
                                UIManager:close(action_dlg)
                                plugin.settings:removeFolder(folder.path)
                                plugin.settings:save()
                                UIManager:show(InfoMessage:new{
                                    text = T("Folder removed: %1", folder.label),
                                    timeout = 2,
                                })
                                plugin:scanLibraryAsync(on_changed)
                            end,
                        }},
                        {{ text = _("Cancel"), callback = function() UIManager:close(action_dlg) end }},
                    },
                }
                UIManager:show(action_dlg)
            end,
        }}
    end

    buttons[#buttons + 1] = {{
        text = "+ " .. _("Add folder…"),
        callback = function()
            UIManager:close(dlg)
            SettingsMenu.promptAddFolder(plugin, on_changed)
        end,
    }}
    buttons[#buttons + 1] = {{
        text = _("Rescan now"),
        callback = function()
            UIManager:close(dlg)
            plugin:scanLibraryAsync(on_changed)
        end,
    }}
    buttons[#buttons + 1] = {{
        text = _("Close"),
        callback = function() UIManager:close(dlg) end,
    }}

    local title = #folders > 0
        and (_("Library folders") .. " (" .. T("%1 folders configured", #folders) .. ")")
        or (_("Library folders") .. " — " .. _("Using default home folder"))

    dlg = ButtonDialog:new{
        title = title,
        buttons = buttons,
    }
    UIManager:show(dlg)
end

-- Build KOReader main menu sub_item_table for menu_items.preader_library.
function SettingsMenu.buildMenuTable(plugin)
    local s = plugin.settings

    local function buildFoldersSubMenu()
        local items = {}
        local folders = s:getFolders()
        for __, f in ipairs(folders) do
            local folder = f
            items[#items + 1] = {
                text = string.format("%s [%s]", folder.label, kindLabel(folder.kind)),
                sub_item_table = {
                    {
                        text = _("Auto"),
                        checked_func = function() return folder.kind == "auto" end,
                        keep_menu_open = true,
                        callback = function(tm)
                            s:updateFolderKind(folder.path, "auto")
                            s:save()
                            folder.kind = "auto"
                            if tm then tm:updateItems() end
                        end,
                    },
                    {
                        text = _("Books"),
                        checked_func = function() return folder.kind == "books" end,
                        keep_menu_open = true,
                        callback = function(tm)
                            s:updateFolderKind(folder.path, "books")
                            s:save()
                            folder.kind = "books"
                            if tm then tm:updateItems() end
                        end,
                    },
                    {
                        text = _("Manga"),
                        checked_func = function() return folder.kind == "manga" end,
                        keep_menu_open = true,
                        callback = function(tm)
                            s:updateFolderKind(folder.path, "manga")
                            s:save()
                            folder.kind = "manga"
                            if tm then tm:updateItems() end
                        end,
                    },
                    {
                        text = _("Remove folder"),
                        callback = function()
                            s:removeFolder(folder.path)
                            s:save()
                            UIManager:show(InfoMessage:new{
                                text = T("Folder removed: %1", folder.label),
                                timeout = 2,
                            })
                        end,
                    },
                },
            }
        end
        items[#items + 1] = {
            text = _("Add folder…"),
            callback = function()
                SettingsMenu.promptAddFolder(plugin)
            end,
        }
        return items
    end

    return {
        {
            text = _("Open Visual Library"),
            callback = function()
                plugin:showBrowser()
            end,
        },
        {
            text = _("Rescan now"),
            callback = function()
                plugin:scanLibraryAsync()
            end,
            separator = true,
        },
        {
            text_func = function()
                local n = #s:getFolders()
                if n == 0 then
                    return _("Library folders") .. " (" .. _("Auto") .. ")"
                end
                return _("Library folders") .. " (" .. tostring(n) .. ")"
            end,
            sub_item_table_func = buildFoldersSubMenu,
        },
        {
            text = _("Open on startup"),
            checked_func = function() return s:get("open_on_startup", false) == true end,
            callback = function()
                s:set("open_on_startup", not s:get("open_on_startup", false))
                s:save()
            end,
        },
        {
            text_func = function()
                local mode = s:get("view_mode", "grid")
                return _("View mode") .. ": " .. (mode == "grid" and _("Grid") or _("List"))
            end,
            callback = function()
                local cur = s:get("view_mode", "grid")
                s:set("view_mode", cur == "grid" and "list" or "grid")
                s:save()
            end,
        },
        {
            text_func = function()
                return _("Grid columns") .. ": " .. tostring(s:get("grid_columns", 3))
            end,
            keep_menu_open = true,
            callback = function(tm)
                UIManager:show(SpinWidget:new{
                    title_text = _("Grid columns"),
                    value = s:get("grid_columns", 3),
                    value_min = 2,
                    value_max = 5,
                    default_value = 3,
                    callback = function(spin)
                        s:set("grid_columns", spin.value)
                        s:save()
                        if tm then tm:updateItems() end
                    end,
                })
            end,
        },
        {
            text_func = function()
                return _("Grid rows") .. ": " .. tostring(s:get("grid_rows", 3))
            end,
            keep_menu_open = true,
            callback = function(tm)
                UIManager:show(SpinWidget:new{
                    title_text = _("Grid rows"),
                    value = s:get("grid_rows", 3),
                    value_min = 2,
                    value_max = 5,
                    default_value = 3,
                    callback = function(spin)
                        s:set("grid_rows", spin.value)
                        s:save()
                        if tm then tm:updateItems() end
                    end,
                })
            end,
            separator = true,
        },
        {
            text = _("Smart manga grouping (fuzzy)"),
            checked_func = function() return s:get("fuzzy_grouping", true) == true end,
            callback = function()
                s:set("fuzzy_grouping", not s:get("fuzzy_grouping", true))
                s:save()
                if plugin.index then plugin.index.catalog_dirty = true end
            end,
        },
        {
            text = _("Read ComicInfo.xml metadata"),
            checked_func = function() return s:get("parse_comicinfo", true) == true end,
            callback = function()
                s:set("parse_comicinfo", not s:get("parse_comicinfo", true))
                s:save()
            end,
        },
        {
            text = _("Extract covers automatically"),
            checked_func = function() return s:get("auto_extract_covers", true) == true end,
            callback = function()
                s:set("auto_extract_covers", not s:get("auto_extract_covers", true))
                s:save()
            end,
            separator = true,
        },
        {
            text_func = function()
                local st = plugin.cover_cache and plugin.cover_cache:getStats() or { files = 0, bytes = 0 }
                return string.format("%s (%d, %s)", _("Cover cache"), st.files, formatBytes(st.bytes))
            end,
            sub_item_table = {
                {
                    text_func = function()
                        return _("Cover cache max size (MB)") .. ": " .. tostring(s:get("cover_cache_max_mb", 64))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        UIManager:show(SpinWidget:new{
                            title_text = _("Cover cache max size (MB)"),
                            value = s:get("cover_cache_max_mb", 64),
                            value_min = 8,
                            value_max = 256,
                            value_step = 8,
                            default_value = 64,
                            callback = function(spin)
                                s:set("cover_cache_max_mb", spin.value)
                                s:save()
                                if plugin.cover_cache then
                                    plugin.cover_cache:setLimits(spin.value, s:get("cover_cache_max_files", 1000))
                                end
                                if tm then tm:updateItems() end
                            end,
                        })
                    end,
                },
                {
                    text_func = function()
                        return _("Cover cache max files") .. ": " .. tostring(s:get("cover_cache_max_files", 1000))
                    end,
                    keep_menu_open = true,
                    callback = function(tm)
                        UIManager:show(SpinWidget:new{
                            title_text = _("Cover cache max files"),
                            value = s:get("cover_cache_max_files", 1000),
                            value_min = 100,
                            value_max = 5000,
                            value_step = 100,
                            default_value = 1000,
                            callback = function(spin)
                                s:set("cover_cache_max_files", spin.value)
                                s:save()
                                if plugin.cover_cache then
                                    plugin.cover_cache:setLimits(s:get("cover_cache_max_mb", 64), spin.value)
                                end
                                if tm then tm:updateItems() end
                            end,
                        })
                    end,
                },
                {
                    text = _("Clear cover cache"),
                    callback = function()
                        UIManager:show(ConfirmBox:new{
                            text = _("Clear cover cache") .. "?",
                            ok_callback = function()
                                if plugin.cover_cache then
                                    plugin.cover_cache:clear()
                                end
                                UIManager:show(InfoMessage:new{
                                    text = _("Cover cache cleared."),
                                    timeout = 2,
                                })
                            end,
                        })
                    end,
                },
            },
        },
    }
end

return SettingsMenu
