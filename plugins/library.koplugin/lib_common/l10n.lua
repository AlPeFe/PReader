-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Visual Cover Library — Native Spanish/English Localization Helper
-- Spanish UI: this table wins, so the plugin wording stays consistent whatever KOReader's
-- generic catalogue says for one-word strings such as "Title" or "Read".
-- Any other language: KOReader's gettext, then the English msgid.

local ok_gt, gettext_mod = pcall(require, "gettext")

local L10n = {}

L10n.ES = {
    -- Entry points
    ["Visual Library"] = "Biblioteca Visual",
    ["Visual cover library with smart manga series grouping, ComicInfo.xml support, reading progress and multiple folders."] = "Biblioteca visual de portadas con agrupación inteligente de series de manga, metadatos ComicInfo.xml, progreso de lectura y varias carpetas.",
    ["Open Visual Library"] = "Abrir Biblioteca Visual",
    ["Scan Visual Library"] = "Actualizar Biblioteca Visual",

    -- Tabs & sorting
    ["All"] = "Todo",
    ["Books"] = "Libros",
    ["Manga"] = "Manga",
    ["Komga"] = "Komga",
    ["Reading"] = "Leyendo",
    ["Unread"] = "No leídos",
    ["Completed"] = "Terminados",
    ["Sort by"] = "Ordenar por",
    ["Recent"] = "Reciente",
    ["Title"] = "Título",
    ["Progress"] = "Progreso",
    ["Added"] = "Añadido",
    ["1 item"] = "1 elemento",
    ["%1 items"] = "%1 elementos",

    -- Reading status
    ["Untitled"] = "Sin título",
    ["Continue reading (%1)"] = "Continuar leyendo (%1)",
    ["Start reading (%1)"] = "Empezar a leer (%1)",
    ["Read again (%1)"] = "Volver a leer (%1)",
    ["%1/%2 read"] = "%1/%2 leídos",
    ["%1% read"] = "%1% leído",
    ["In progress"] = "En curso",
    ["Not started"] = "Sin empezar",
    ["Finished"] = "Terminado",
    ["Read"] = "Leído",

    -- Volume / chapter labels
    ["Vol. %1"] = "Vol. %1",
    ["Ch. %1"] = "Cap. %1",
    ["Vol. %1 · Ch. %2"] = "Vol. %1 · Cap. %2",
    ["Extra"] = "Extra",
    ["%1 · Extra"] = "%1 · Extra",
    ["1 chapter"] = "1 capítulo",
    ["%1 chapters"] = "%1 capítulos",
    ["1 volume"] = "1 volumen",
    ["%1 volumes"] = "%1 volúmenes",
    ["Ascending (1 → N)"] = "Ascendente (1 → N)",
    ["Descending (N → 1)"] = "Descendente (N → 1)",

    -- Search & empty states
    ["Search library"] = "Buscar en la biblioteca",
    ["Title, series, author or folder"] = "Título, serie, autor o carpeta",
    ["Search"] = "Buscar",
    ["Clear search"] = "Limpiar búsqueda",
    ["Show all"] = "Ver todo",
    ["Filter: «%1» · 1 result"] = "Filtro: «%1» · 1 resultado",
    ["Filter: «%1» · %2 results"] = "Filtro: «%1» · %2 resultados",
    ["Nothing matches your search."] = "No hay resultados para tu búsqueda.",
    ["There is nothing in this section yet."] = "Todavía no hay nada en esta sección.",
    ["No books or manga were found in your folders."] = "No se han encontrado libros ni manga en tus carpetas.",
    ["No library folders configured."] = "No hay carpetas de biblioteca configuradas.",
    ["Add a folder with your books or manga to get started."] = "Añade una carpeta con tus libros o manga para empezar.",

    -- Item actions
    ["Open"] = "Abrir",
    ["Details"] = "Detalles",
    ["Refresh cover"] = "Actualizar portada",
    ["Show in file manager"] = "Ver en gestor de archivos",
    ["Cancel"] = "Cancelar",
    ["Close"] = "Cerrar",
    ["Series: %1"] = "Serie: %1",
    ["Author: %1"] = "Autor: %1",
    ["Status: %1"] = "Estado: %1",
    ["Folder: %1"] = "Carpeta: %1",
    ["File: %1"] = "Archivo: %1",
    ["Format: %1"] = "Formato: %1",
    ["This file no longer exists:\n%1"] = "Este archivo ya no existe:\n%1",
    ["This file format is not supported:\n%1"] = "Este formato de archivo no es compatible:\n%1",

    -- Scanning
    ["Rescan now"] = "Actualizar biblioteca",
    ["Scanning library…"] = "Buscando libros y manga…",
    ["Scanning library… (%1 files)"] = "Buscando libros y manga… (%1 archivos)",
    ["Library updated: %1 files (%2 series, %3 books) in %4 s."] = "Biblioteca actualizada: %1 archivos (%2 series, %3 libros) en %4 s.",

    -- Settings
    ["Library options"] = "Opciones de Biblioteca",
    ["Library settings"] = "Ajustes de Biblioteca",
    ["Library folders"] = "Carpetas de biblioteca",
    ["Library folders: %1"] = "Carpetas de biblioteca: %1",
    ["Using the default home folder"] = "Usando la carpeta de inicio",
    ["Add folder…"] = "Añadir carpeta…",
    ["Remove folder"] = "Quitar carpeta",
    ["Folder added: %1 (%2)"] = "Carpeta añadida: %1 (%2)",
    ["Folder removed: %1"] = "Carpeta quitada: %1",
    ["Select folder type for:\n%1"] = "Elige el tipo de carpeta para:\n%1",
    ["Automatic"] = "Automático",
    ["Automatic (CBZ/CBR = manga, EPUB/PDF = books)"] = "Automático (CBZ/CBR = manga, EPUB/PDF = libros)",
    ["Books only"] = "Solo libros",
    ["Manga only"] = "Solo manga",
    ["Open on startup"] = "Abrir al iniciar",
    ["View mode: %1"] = "Modo de vista: %1",
    ["Grid"] = "Cuadrícula",
    ["List"] = "Lista",
    ["Grid size"] = "Tamaño de cuadrícula",
    ["Grid size: %1 × %2"] = "Tamaño de cuadrícula: %1 × %2",
    ["Columns"] = "Columnas",
    ["Rows"] = "Filas",
    ["Rows in list view"] = "Filas en vista de lista",
    ["Rows in list view: %1"] = "Filas en vista de lista: %1",
    ["Smart manga grouping"] = "Agrupación inteligente de manga",
    ["Read ComicInfo.xml metadata"] = "Leer metadatos ComicInfo.xml",
    ["Extract covers automatically"] = "Extraer portadas automáticamente",
    ["Cover cache: %1 (%2)"] = "Caché de portadas: %1 (%2)",
    ["Maximum size (MB)"] = "Tamaño máximo (MB)",
    ["Maximum size: %1 MB"] = "Tamaño máximo: %1 MB",
    ["Maximum number of covers"] = "Número máximo de portadas",
    ["Maximum number of covers: %1"] = "Número máximo de portadas: %1",
    ["Clear cover cache"] = "Vaciar caché de portadas",
    ["Clear the cover cache?"] = "¿Vaciar la caché de portadas?",
    ["Clear"] = "Vaciar",
    ["Cover cache cleared."] = "Caché de portadas vaciada.",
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
    if isSpanishActive() and L10n.ES[msgid] then
        return L10n.ES[msgid]
    end
    -- gettext is a callable table inside KOReader, and a plain function in the unit tests
    if ok_gt and gettext_mod then
        local ok, tr = pcall(gettext_mod, msgid)
        if ok and type(tr) == "string" and tr ~= "" then
            return tr
        end
    end
    return msgid
end

function L10n.template(fmt, ...)
    local args = { ... }
    return (L10n.t(fmt):gsub("%%(%d)", function(idx)
        local v = args[tonumber(idx)]
        return v ~= nil and tostring(v) or ""
    end))
end

return L10n
