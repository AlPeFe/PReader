-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Messages, Loading Popups and Small Dialogs
-- One place for "say something", "load something" and "ask something", so every screen behaves alike.

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local L10n = require("common/l10n")
local _ = L10n.t
local Messages = require("common/messages")

local Feedback = {}

function Feedback.info(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
end

-- The reader gets one plain sentence; the technical text goes to the log.
function Feedback.error(raw, timeout)
    logger.warn("Komga:", tostring(raw))
    UIManager:show(InfoMessage:new{ text = Messages.error(raw), timeout = timeout or 4 })
end

function Feedback.needsServer(plugin)
    if plugin.client then return false end
    Feedback.info(_("Configure the Komga server first."))
    return true
end

-- Show `text` while `fetch()` runs, then hand its result to `on_ok`. The next screen is built while
-- the popup is still up, so e-ink refreshes once instead of flashing the old screen in between.
-- `on_error(err)` may return true when it dealt with the failure itself.
function Feedback.load(plugin, text, fetch, on_ok, on_error)
    plugin:runOnline(function()
        Trapper:wrap(function()
            Trapper:info(text)
            local ok_call, res, err = pcall(fetch)
            if not ok_call then res, err = nil, res end
            local failed = not res
            if not failed then
                local ok_build, build_err = pcall(on_ok, res)
                if not ok_build then failed, err = true, build_err end
            end
            Trapper:clear()
            if failed and not (on_error and on_error(err)) then
                Feedback.error(err)
            end
        end)
    end)
end

-- Button menu. `rows` is a list of rows; each button is { text, callback, enabled } and closes the menu.
function Feedback.menu(title, rows)
    local dialog
    local buttons = {}
    for __, row in ipairs(rows) do
        local out = {}
        for __, b in ipairs(row) do
            out[#out + 1] = {
                text = b.text,
                enabled = b.enabled ~= false,
                callback = function()
                    UIManager:close(dialog)
                    if b.callback then b.callback() end
                end,
            }
        end
        if #out > 0 then buttons[#buttons + 1] = out end
    end
    buttons[#buttons + 1] = {{ text = _("Close"), callback = function() UIManager:close(dialog) end }}
    dialog = ButtonDialog:new{ title = title, title_align = "center", buttons = buttons }
    UIManager:show(dialog)
    return dialog
end

-- Ask for one value. opts: { title, description, input, hint, input_type, ok_text, on_ok(text, dialog) }
-- `on_ok` may return false to keep the dialog open.
function Feedback.prompt(opts)
    local dialog
    dialog = InputDialog:new{
        title = opts.title,
        description = opts.description,
        input = opts.input or "",
        input_hint = opts.hint,
        input_type = opts.input_type,
        text_type = opts.text_type,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = opts.ok_text or _("Save"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText() or ""
                    if opts.on_ok(text) ~= false then UIManager:close(dialog) end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    return dialog
end

return Feedback
