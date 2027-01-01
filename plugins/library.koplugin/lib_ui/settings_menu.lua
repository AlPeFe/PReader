-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — "Library settings" Dialog & Multi-Folder Manager
-- Opened from the browser's menu button, or by holding "Visual Library" in KOReader's main menu.

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DoubleSpinWidget = require("ui/widget/doublespinwidget")
local InfoMessage = require("ui/widget/infomessage")
local PathChooser = require("ui/widget/pathchooser")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")

local L10n = require("lib_common/l10n")
local _ = L10n.t
local T = L10n.template

local SettingsMenu = {}

local FOLDER_KINDS = { "auto", "books", "manga" }

local function kindLabel(kind)
    if kind == "manga" then return _("Manga")
    elseif kind == "books" then return _("Books")
    end
    return _("Automatic")
end

local function kindDescription(kind)
    if kind == "manga" then return _("Manga only")
    elseif kind == "books" then return _("Books only")
    end
    return _("Automatic (CBZ/CBR = manga, EPUB/PDF = books)")
end

local function formatBytes(bytes)
    if bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / (1024 * 1024))
    end
    return string.format("%.0f KB", math.ceil(bytes / 1024))
end

-- ButtonDialog with one action per row. rows: { { text, fn, checked_func }, ... }, fn runs once it is closed.
local function showRows(title, rows)
    local dlg
    local buttons = {}
    for i, row in ipairs(rows) do
        buttons[i] = {{
            text = row.text,
            checked_func = row.checked_func,
            callback = function()
                UIManager:close(dlg)
                if row.fn then row.fn() end
            end,
        }}
    end
    dlg = ButtonDialog:new{
        title = title,
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dlg)
end

local function notify(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 2 })
end

--------------------------------------------------------------------------------
-- Folder manager
--------------------------------------------------------------------------------
-- Ask for the type of a folder just picked, then add it and scan.
function SettingsMenu.promptFolderKind(plugin, dir_path, on_done)
    local rows = {}
    for i, kind in ipairs(FOLDER_KINDS) do
        rows[i] = {
            text = kindDescription(kind),
            fn = function()
                local ok, folder = plugin.settings:addFolder(dir_path, kind)
                if not ok then return end
                plugin.settings:save()
                notify(T("Folder added: %1 (%2)", folder.label, kindLabel(kind)))
                plugin:scanLibraryAsync(on_done)
            end,
        }
    end
    rows[#rows + 1] = { text = _("Cancel") }
    showRows(T("Select folder type for:\n%1", dir_path), rows)
end

-- Open KOReader PathChooser to add a new library source folder.
function SettingsMenu.promptAddFolder(plugin, on_done)
    UIManager:show(PathChooser:new{
        select_directory = true,
        select_file = false,
        show_files = false,
        path = G_reader_settings:readSetting("home_dir") or G_reader_settings:readSetting("lastdir"),
        onConfirm = function(dir_path)
            SettingsMenu.promptFolderKind(plugin, dir_path, on_done)
        end,
    })
end

local function showFolderActions(plugin, folder, on_changed)
    local rows = {}
    for i, kind in ipairs(FOLDER_KINDS) do
        rows[i] = {
            text = kindDescription(kind),
            checked_func = function() return folder.kind == kind end,
            fn = function()
                if folder.kind == kind then return end
                plugin.settings:updateFolderKind(folder.path, kind)
                plugin.settings:save()
                plugin:scanLibraryAsync(on_changed)
            end,
        }
    end
    rows[#rows + 1] = {
        text = _("Remove folder"),
        fn = function()
            plugin.settings:removeFolder(folder.path)
            plugin.settings:save()
            notify(T("Folder removed: %1", folder.label))
            plugin:scanLibraryAsync(on_changed)
        end,
    }
    rows[#rows + 1] = {
        text = _("Cancel"),
        fn = function() SettingsMenu.showFolderManagerDialog(plugin, on_changed) end,
    }
    showRows(folder.path, rows)
end

function SettingsMenu.showFolderManagerDialog(plugin, on_changed)
    local folders = plugin.settings:getVisibleFolders()
    local title = _("Library folders")
    local rows = {}
    for i, folder in ipairs(folders) do
        rows[i] = {
            text = string.format("%s (%s)", folder.path, kindLabel(folder.kind)),
            fn = function() showFolderActions(plugin, folder, on_changed) end,
        }
    end
    if #folders == 0 then
        local effective = plugin.settings:getEffectiveFolders()
        title = title .. "\n" .. (#effective > 0 and _("Using the default home folder")
            or _("No library folders configured."))
    end
    rows[#rows + 1] = {
        text = _("Add folder…"),
        fn = function() SettingsMenu.promptAddFolder(plugin, on_changed) end,
    }
    rows[#rows + 1] = { text = _("Close") }
    showRows(title, rows)
end

--------------------------------------------------------------------------------
-- Library settings
--------------------------------------------------------------------------------
local function spin(plugin, key, title, min, max, step, on_set)
    UIManager:show(SpinWidget:new{
        title_text = title,
        value = plugin.settings:get(key),
        value_min = min,
        value_max = max,
        value_step = step,
        value_hold_step = step * 4,
        default_value = plugin.settings.DEFAULTS[key],
        callback = function(widget)
            plugin.settings:set(key, widget.value)
            plugin.settings:save()
            on_set()
        end,
    })
end

local function showCoverCacheDialog(plugin, on_changed)
    local s, cache = plugin.settings, plugin.cover_cache
    local stats = cache:getStats()
    local function applyLimits()
        cache:setLimits(s:get("cover_cache_max_mb"), s:get("cover_cache_max_files"))
        showCoverCacheDialog(plugin, on_changed)
    end
    showRows(T("Cover cache: %1 (%2)", stats.files, formatBytes(stats.bytes)), {
        {
            text = T("Maximum size: %1 MB", s:get("cover_cache_max_mb")),
            fn = function() spin(plugin, "cover_cache_max_mb", _("Maximum size (MB)"), 8, 512, 8, applyLimits) end,
        },
        {
            text = T("Maximum number of covers: %1", s:get("cover_cache_max_files")),
            fn = function()
                spin(plugin, "cover_cache_max_files", _("Maximum number of covers"), 100, 20000, 100, applyLimits)
            end,
        },
        {
            text = _("Clear cover cache"),
            fn = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Clear the cover cache?"),
                    ok_text = _("Clear"),
                    cancel_text = _("Cancel"),
                    ok_callback = function()
                        cache:clear()
                        notify(_("Cover cache cleared."))
                        on_changed()
                    end,
                })
            end,
        },
        { text = _("Close") },
    })
end

-- on_changed() runs after any change that alters what the browser shows (optional).
function SettingsMenu.showSettingsDialog(plugin, on_changed)
    local s = plugin.settings
    on_changed = on_changed or function() end

    local function reopen()
        SettingsMenu.showSettingsDialog(plugin, on_changed)
    end
    local function toggle(text, key, after)
        return {
            text = text,
            checked_func = function() return s:get(key) == true end,
            fn = function()
                s:set(key, not s:get(key))
                s:save()
                if after then after() end
                reopen()
            end,
        }
    end

    showRows(_("Library settings"), {
        {
            text = T("Library folders: %1", #s:getEffectiveFolders()),
            fn = function() SettingsMenu.showFolderManagerDialog(plugin, on_changed) end,
        },
        {
            text = _("Open on startup"),
            checked_func = function() return s:opensOnStartup() end,
            fn = function()
                s:setOpensOnStartup(not s:opensOnStartup())
                s:save()
                reopen()
            end,
        },
        {
            text = T("View mode: %1", s:get("view_mode") == "grid" and _("Grid") or _("List")),
            fn = function()
                s:set("view_mode", s:get("view_mode") == "grid" and "list" or "grid")
                s:save()
                on_changed()
                reopen()
            end,
        },
        {
            text = T("Grid size: %1 × %2", s:get("grid_columns"), s:get("grid_rows")),
            fn = function()
                UIManager:show(DoubleSpinWidget:new{
                    title_text = _("Grid size"),
                    left_text = _("Columns"),
                    left_value = s:get("grid_columns"),
                    left_min = 2,
                    left_max = 5,
                    left_default = s.DEFAULTS.grid_columns,
                    right_text = _("Rows"),
                    right_value = s:get("grid_rows"),
                    right_min = 2,
                    right_max = 5,
                    right_default = s.DEFAULTS.grid_rows,
                    callback = function(columns, rows)
                        s:set("grid_columns", columns)
                        s:set("grid_rows", rows)
                        s:save()
                        on_changed()
                    end,
                })
            end,
        },
        {
            text = T("Rows in list view: %1", s:get("list_rows")),
            fn = function() spin(plugin, "list_rows", _("Rows in list view"), 4, 12, 1, on_changed) end,
        },
        toggle(_("Smart manga grouping"), "fuzzy_grouping", on_changed),
        toggle(_("Read ComicInfo.xml metadata"), "parse_comicinfo", function()
            plugin:startBackgroundScan()
        end),
        toggle(_("Extract covers automatically"), "auto_extract_covers", on_changed),
        {
            text = T("Cover cache: %1 (%2)", plugin.cover_cache:getStats().files,
                formatBytes(plugin.cover_cache:getStats().bytes)),
            fn = function() showCoverCacheDialog(plugin, on_changed) end,
        },
        { text = _("Close") },
    })
end

return SettingsMenu
