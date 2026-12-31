-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Native Spanish/English Localization Helper
-- Delegates to KOReader gettext first (so preader_i18n.lua / .mo always win),
-- with built-in Spanish fallback when active language starts with "es".

local ok_gt, gettext_mod = pcall(require, "gettext")

local L10n = {}

L10n.ES = {
    ["Visual Library"] = "Biblioteca Visual",
    ["Biblioteca Visual"] = "Biblioteca Visual",
    ["Open Visual Library"] = "Abrir Biblioteca Visual",
    ["Scan Visual Library"] = "Escanear Biblioteca Visual",
    ["All"] = "Todo",
    ["Books"] = "Libros",
    ["Manga"] = "Manga",
    ["Reading"] = "Leyendo",
    ["Unread"] = "No leídos",
    ["Completed"] = "Terminados",
    ["Recent"] = "Reciente",
    ["Title"] = "Título",
    ["Progress"] = "Progreso",
    ["Added"] = "Añadido",
    ["Continue reading (%1)"] = "Continuar leyendo (%1)",
    ["Start reading (%1)"] = "Empezar a leer (%1)",
    ["Read again (%1)"] = "Volver a leer (%1)",
    ["%1/%2 read"] = "%1/%2 leídos",
    ["%1 new"] = "%1 nuevos",
    ["1 new"] = "1 nuevo",
    ["In progress"] = "En curso",
    ["New"] = "Nuevo",
    ["Finished"] = "Terminado",
    ["Read"] = "Leído",
    ["%1% read"] = "%1% leído",
    ["Add folder…"] = "Añadir carpeta…",
    ["Rescan now"] = "Re-escanear ahora",
    ["Library folders"] = "Carpetas de biblioteca",
    ["Auto"] = "Auto",
    ["Open on startup"] = "Abrir al iniciar",
    ["View mode"] = "Modo de vista",
    ["Grid"] = "Cuadrícula",
    ["List"] = "Lista",
    ["Grid columns"] = "Columnas de cuadrícula",
    ["Grid rows"] = "Filas de cuadrícula",
    ["Smart manga grouping (fuzzy)"] = "Agrupación inteligente de manga",
    ["Read ComicInfo.xml metadata"] = "Leer metadatos ComicInfo.xml",
    ["Extract covers automatically"] = "Extraer portadas automáticamente",
    ["Cover cache"] = "Caché de portadas",
    ["Cover cache max size (MB)"] = "Tamaño máx. caché de portadas (MB)",
    ["Cover cache max files"] = "Máx. archivos en caché de portadas",
    ["Clear cover cache"] = "Limpiar caché de portadas",
    ["Cover cache cleared."] = "Caché de portadas limpiada.",
    ["Search library"] = "Buscar en la biblioteca",
    ["Search title, series, or folder…"] = "Buscar título, serie o carpeta…",
    ["Clear search"] = "Limpiar búsqueda",
    ["Sort by"] = "Ordenar por",
    ["Options"] = "Opciones",
    ["Cancel"] = "Cancelar",
    ["Search"] = "Buscar",
    ["Save"] = "Guardar",
    ["Remove"] = "Quitar",
    ["Close"] = "Cerrar",
    ["Open"] = "Abrir",
    ["Details"] = "Detalles",
    ["Refresh cover"] = "Actualizar portada",
    ["Show in file manager"] = "Ver en gestor de archivos",
    ["Select folder type for:\n%1"] = "Elige el tipo de carpeta para:\n%1",
    ["Auto (CBZ/CBR = Manga, EPUB/PDF = Books)"] = "Auto (CBZ/CBR = Manga, EPUB/PDF = Libros)",
    ["Books only"] = "Solo Libros",
    ["Manga only"] = "Solo Manga",
    ["Folder added: %1 (%2)"] = "Carpeta añadida: %1 (%2)",
    ["Folder removed: %1"] = "Carpeta quitada: %1",
    ["No library folders configured."] = "No hay carpetas de biblioteca configuradas.",
    ["Add a folder in Biblioteca Visual settings to scan your books and manga."] = "Añade una carpeta en los ajustes de Biblioteca Visual para escanear tus libros y manga.",
    ["No items match the current filter."] = "No hay elementos que coincidan con el filtro actual.",
    ["Scanning library…"] = "Escaneando biblioteca…",
    ["Library updated: %1 files (%2 series, %3 books) in %4 s."] = "Biblioteca actualizada: %1 archivos (%2 series, %3 libros) en %4 s.",
    ["Ascending (1 → N)"] = "Ascendente (1 → N)",
    ["Descending (N → 1)"] = "Descendente (N → 1)",
    ["Vol. %1"] = "Tomo %1",
    ["Ch. %1"] = "Cap. %1",
    ["Vol. %1 · Ch. %2"] = "Tomo %1 · Cap. %2",
    ["Extra"] = "Extra",
    ["Series: %1"] = "Serie: %1",
    ["Chapters / Volumes: %1"] = "Capítulos / Tomos: %1",
    ["Status: %1"] = "Estado: %1",
    ["Folder: %1"] = "Carpeta: %1",
    ["File: %1"] = "Archivo: %1",
    ["Format: %1"] = "Formato: %1",
    ["Change folder type"] = "Cambiar tipo de carpeta",
    ["Remove folder"] = "Quitar carpeta",
    ["%1 folders configured"] = "%1 carpetas configuradas",
    ["Using default home folder"] = "Usando carpeta inicial por defecto",
}

local function isSpanishActive()
    if type(G_reader_settings) == "table" and type(G_reader_settings.readSetting) == "function" then
        local lang = G_reader_settings:readSetting("language")
        if type(lang) == "string" and lang ~= "" then
            return lang:lower():sub(1, 2) == "es"
        end
    end
    return true
end

function L10n.t(msgid)
    if type(msgid) ~= "string" then return tostring(msgid or "") end
    if ok_gt and type(gettext_mod) == "function" then
        local tr = gettext_mod(msgid)
        if type(tr) == "string" and tr ~= msgid then
            return tr
        end
    end
    if isSpanishActive() and L10n.ES[msgid] then
        return L10n.ES[msgid]
    end
    return msgid
end

function L10n.template(fmt, ...)
    local args = { ... }
    return (L10n.t(fmt):gsub("%%(%d+)", function(idx)
        local v = args[tonumber(idx)]
        return v ~= nil and tostring(v) or ""
    end))
end

return L10n
