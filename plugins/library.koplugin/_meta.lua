-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library ("Biblioteca Visual") Plugin Metadata
-- (No `name` field: PluginLoader derives it from the directory and warns when it is set here.)

local _ = require("lib_common/l10n").t

return {
    fullname = _("Visual Library"),
    description = _("Visual cover library with smart manga series grouping, ComicInfo.xml support, reading progress and multiple folders."),
}
