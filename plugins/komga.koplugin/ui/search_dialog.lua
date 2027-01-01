-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Search Box: filter what is on screen, or ask the server

local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")

local L10n = require("common/l10n")
local _ = L10n.t
local TextFilter = require("common/textfilter")

local SearchDialog = {}

-- opts: { title, description, text, on_filter(text), on_remote(text) or nil, prefer_remote, on_clear() }
function SearchDialog.show(opts)
    local dialog
    local function submit(handler)
        return function()
            local text = TextFilter.trim(dialog:getInputText())
            UIManager:close(dialog)
            if text == "" then
                if opts.on_clear then opts.on_clear() end
            else
                handler(text)
            end
        end
    end

    dialog = InputDialog:new{
        title = opts.title or _("Search"),
        description = opts.description,
        input = opts.text or "",
        input_hint = _("Title or part of it"),
        buttons = {{
            {
                text = _("Clear"),
                id = "clear",
                callback = function()
                    UIManager:close(dialog)
                    if opts.on_clear then opts.on_clear() end
                end,
            },
            {
                text = _("Search Komga"),
                id = "remote",
                enabled = opts.on_remote ~= nil,
                is_enter_default = opts.prefer_remote == true and opts.on_remote ~= nil,
                callback = submit(opts.on_remote or function() end),
            },
            {
                text = _("Filter"),
                id = "filter",
                is_enter_default = not (opts.prefer_remote and opts.on_remote),
                callback = submit(opts.on_filter),
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    return dialog
end

return SearchDialog
