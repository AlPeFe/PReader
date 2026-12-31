-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension
-- Inspired by concepts from kokomga.koplugin (MIT) and koreader-komga (AGPL-3.0).

local _ = require("gettext")

return {
    name = "komga",
    fullname = _("Komga Manga"),
    description = _([[Browse, batch-download entire manga series, cache color covers, and two-way sync reading progress with a Komga server — online and offline.]]),
}
