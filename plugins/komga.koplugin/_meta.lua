-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local ok, L10n = pcall(require, "common/l10n")
local _ = ok and type(L10n) == "table" and L10n.t or require("gettext")

return {
    fullname = _("Komga Manga"),
    description = _("Browse your Komga server, read manga online or download it, and keep your reading progress in sync."),
}
