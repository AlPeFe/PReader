-- SPDX-License-Identifier: AGPL-3.0-or-later
-- PReader Komga Manga Extension — Native Spanish / English Localization Helper
-- Reads `G_reader_settings:readSetting("language")` (e.g. "es", "es_ES", "es_MX")
-- and falls back gracefully to KOReader gettext / English for all other languages.

local L10n = {}

local ok_gt, core_gettext = pcall(require, "gettext")
if not ok_gt or type(core_gettext) ~= "function" then
    core_gettext = function(s) return s end
end

local lang_override = nil

L10n.ES = {
    -- Core Hub & Navigation
    ["Komga Manga"] = "Manga Komga",
    ["Komga Manga Hub"] = "Centro Manga Komga",
    ["Komga Manga Hub (%1)"] = "Centro Manga Komga (%1)",
    ["Komga: Open Manga Hub"] = "Komga: Abrir Centro Manga",
    ["Komga: Downloaded / Offline Library"] = "Komga: Biblioteca Descargada / Sin conexión",
    ["Komga: Download Queue"] = "Komga: Cola de descargas",
    ["Komga: Sync Subscribed Series"] = "Komga: Sincronizar series suscritas",
    ["Komga: Push Reading Progress"] = "Komga: Enviar progreso de lectura",
    ["Komga: Pull Reading Progress"] = "Komga: Recibir progreso de lectura",
    ["Browse Komga Manga"] = "Explorar Manga Komga",
    ["Downloaded / Offline Library"] = "Biblioteca descargada / Sin conexión",
    ["Keep Reading"] = "Seguir leyendo",
    ["On Deck"] = "Siguiente en cola",
    ["Libraries"] = "Bibliotecas",
    ["All Series"] = "Todas las series",
    ["Collections"] = "Colecciones",
    ["Read Lists"] = "Listas de lectura",
    ["Read Lists (hold to download all)"] = "Listas de lectura (mantén para descargar todo)",
    ["One-Shots"] = "Tomos únicos (One-Shots)",
    ["Recently Added Series"] = "Series añadidas recientemente",
    ["Recently Added Chapters"] = "Capítulos añadidos recientemente",
    ["Global Search"] = "Búsqueda global",
    ["Search Komga Series"] = "Buscar series en Komga",
    ["Search: %1"] = "Búsqueda: %1",
    ["Download Queue"] = "Cola de descargas",
    ["Download Queue (%1 active)"] = "Cola de descargas (%1 activas)",
    ["Download Queue (%1 active • %2 done • %3 failed)"] = "Cola de descargas (%1 activas • %2 listas • %3 fallidas)",
    ["Sync Offline Progress Now"] = "Sincronizar progreso sin conexión",
    ["Configure Komga Server (Setup Required)"] = "Configurar servidor Komga (requiere ajuste)",
    ["Open Main Menu → Search/Tools → Komga Manga → Server & Security to set your Server URL and API Key."] = "Abre Menú principal → Buscar/Herramientas → Manga Komga → Servidor y seguridad para configurar tu URL y clave API.",

    -- Subscriptions
    ["Sync Subscriptions (Download New Chapters)"] = "Sincronizar suscripciones (descargar nuevos capítulos)",
    ["★ Sync Subscriptions (%1 series)"] = "★ Sincronizar suscripciones (%1 series)",
    ["Subscribed Series"] = "Series suscritas",
    ["★ Subscribed Series"] = "★ Series suscritas",
    ["★ Unsubscribe from Series"] = "★ Cancelar suscripción de la serie",
    ["☆ Subscribe to Series (Auto-Sync)"] = "☆ Suscribirse a la serie (autosincronizar)",
    ["Unsubscribed from %1."] = "Suscripción cancelada de %1.",
    ["Subscribed to %1! Use 'Sync Subscriptions' to pull new chapters."] = "¡Suscrito a %1! Usa 'Sincronizar suscripciones' para bajar capítulos nuevos.",
    ["No subscribed series yet.\nLong-press any manga series and choose 'Subscribe to Series'."] = "Aún no tienes series suscritas.\nMantén pulsada cualquier serie y elige 'Suscribirse a la serie'.",
    ["Checking %1 subscribed series for new chapters…"] = "Comprobando %1 series suscritas en busca de capítulos nuevos…",
    ["Syncing subscriptions (%1/%2): %3…"] = "Sincronizando suscripciones (%1/%2): %3…",
    ["Subscription sync failed: %1"] = "Error al sincronizar suscripciones: %1",
    ["Subscriptions up to date (%1 series checked)."] = "Suscripciones al día (%1 series comprobadas).",
    ["Cleaned %1 older finished chapter(s)."] = "Limpiados %1 capítulos antiguos ya leídos.",
    ["Found %1 new chapter(s) across %2 subscribed series. Downloading…"] = "Encontrados %1 capítulos nuevos en %2 series suscritas. Descargando…",
    ["None yet"] = "Ninguna aún",

    -- Continue Reading Hero
    ["Continue Reading"] = "Seguir leyendo",
    ["Up Next"] = "Siguiente",
    ["Download & Next"] = "Descargar y continuar",
    ["Download & Resume"] = "Descargar y reanudar",
    ["Start Reading"] = "Empezar a leer",
    ["Offline Ready"] = "Listo sin conexión",
    ["Online"] = "En línea",

    -- On-Demand Page Streaming
    ["⚡ Stream Now (No Download)"] = "⚡ Leer en streaming (sin descargar)",
    ["Stream Now (No Download)"] = "Leer en streaming (sin descargar)",
    ["Streaming page %1/%2…"] = "Cargando página %1/%2…",
    ["Failed to load page list: %1"] = "Error al cargar la lista de páginas: %1",
    ["Failed to stream page %1: %2"] = "Error al cargar página %1: %2",
    ["Stream Reader"] = "Lector en streaming",
    ["Page %1 / %2"] = "Página %1 / %2",
    ["Jump to Page…"] = "Ir a la página…",
    ["Jump to Page"] = "Ir a la página",
    ["Reading Direction: Right-to-Left (Manga)"] = "Dirección de lectura: Derecha a izquierda (Manga)",
    ["Reading Direction: Left-to-Right"] = "Dirección de lectura: Izquierda a derecha",
    ["Switch to Left-to-Right"] = "Cambiar a izquierda a derecha",
    ["Switch to Right-to-Left (Manga)"] = "Cambiar a derecha a izquierda (Manga)",
    ["Download Full Chapter Locally"] = "Descargar capítulo completo al dispositivo",
    ["Next Chapter (Stream)"] = "Siguiente capítulo (streaming)",
    ["No next chapter available."] = "No hay siguiente capítulo disponible.",
    ["Close Stream Reader"] = "Cerrar lector en streaming",
    ["This book has no streamable image pages."] = "Este libro no tiene páginas de imagen disponibles para streaming.",
    ["Stream Cache: %1 pages (%2)"] = "Caché de streaming: %1 páginas (%2)",
    ["Clear Stream Cache (Delete Pages)"] = "Vaciar caché de streaming (borrar páginas)",
    ["Deleted %1 streamed page(s)."] = "Eliminadas %1 páginas en caché de streaming.",
    ["Stream Prefetch Pages: %1"] = "Precarga de páginas en streaming: %1",
    ["Stream Prefetch Pages (0-5)"] = "Páginas a precargar en streaming (0-5)",
    ["Stream Image Conversion: %1"] = "Conversión de imagen en streaming: %1",

    -- Read Lists
    ["Loading read lists…"] = "Cargando listas de lectura…",
    ["No read lists found."] = "No se encontraron listas de lectura.",
    ["Loading read list %1…"] = "Cargando lista de lectura %1…",
    ["%1 books"] = "%1 libros",
    ["⬇ Download Entire Read List (All)"] = "⬇ Descargar toda la lista (Todos)",
    ["⬇ Download Read List Unread"] = "⬇ Descargar no leídos de la lista",
    ["Open Read List"] = "Abrir lista de lectura",
    ["Queued %1 chapter(s) from Read List '%2' (%3 skipped). Starting download…"] = "Encolados %1 capítulos de la lista '%2' (%3 omitidos). Iniciando descarga…",
    ["Read List '%1': all %2 matching chapter(s) already downloaded or queued."] = "Lista '%1': los %2 capítulos ya están descargados o en cola.",
    ["Failed to enqueue read list: %1"] = "Error al encolar lista de lectura: %1",

    -- Series & Chapters Actions
    ["Series"] = "Series",
    ["Chapters"] = "Capítulos",
    ["Untitled"] = "Sin título",
    ["Unknown"] = "Desconocido",
    ["%1 series"] = "%1 series",
    ["%1 ch"] = "%1 cap.",
    ["%1 ↓"] = "%1 ↓",
    ["%1 unread"] = "%1 sin leer",
    ["%1 reading"] = "%1 leyendo",
    ["%1 new"] = "%1 nuevos",
    ["%1 active"] = "%1 activas",
    ["%1 pending"] = "%1 pendientes",
    ["%1p"] = "%1 pág.",
    ["Page %1"] = "Pág. %1",
    ["Completed"] = "Completado",
    ["Done"] = "Listo",
    ["Read"] = "Leído",
    ["Unread"] = "Sin leer",
    ["New"] = "Nuevo",
    ["Downloaded"] = "Descargado",
    ["Idle"] = "Inactiva",
    ["Queued"] = "En cola",
    ["Paused"] = "Pausada",
    ["Exists"] = "Existe",
    ["Failed"] = "Error",
    ["Cancelled"] = "Cancelada",
    ["⬇ Download Entire Series (all %1 chapters)"] = "⬇ Descargar serie completa (los %1 capítulos)",
    ["⬇ Download All Unread (%1 chapters)"] = "⬇ Descargar todos los no leídos (%1 capítulos)",
    ["⬇ Download Next N Unread…"] = "⬇ Descargar siguientes N no leídos…",
    ["⬇ Download Chapter Range…"] = "⬇ Descargar rango de capítulos…",
    ["Open Chapters…"] = "Abrir capítulos…",
    ["Mark Series as Read"] = "Marcar serie como leída",
    ["Mark Series as Unread"] = "Marcar serie como no leída",
    ["Series marked as read."] = "Serie marcada como leída.",
    ["Series marked as unread."] = "Serie marcada como no leída.",
    ["Series Details & Synopsis"] = "Detalles y sinopsis de la serie",
    ["Series Details"] = "Detalles de la serie",
    ["Chapters: %1 (Downloaded: %2, Unread: %3)"] = "Capítulos: %1 (Descargados: %2, Sin leer: %3)",
    ["Status: %1"] = "Estado: %1",
    ["Reading Direction: %1"] = "Dirección de lectura: %1",
    ["Genres: %1"] = "Géneros: %1",
    ["Close"] = "Cerrar",
    ["Cancel"] = "Cancelar",
    ["Save"] = "Guardar",
    ["Delete"] = "Eliminar",
    ["Download"] = "Descargar",
    ["Search"] = "Buscar",
    ["Jump"] = "Saltar",
    ["Open Chapter"] = "Abrir capítulo",
    ["Download & Open"] = "Descargar y abrir",
    ["Add to Download Queue"] = "Añadir a la cola de descargas",
    ["Mark as Read"] = "Marcar como leído",
    ["Mark as Unread"] = "Marcar como no leído",
    ["Delete Local File (keep reading notes)"] = "Eliminar archivo local (conserva notas)",
    ["Delete downloaded file for %1?"] = "¿Eliminar archivo descargado de %1?",
    ["All Chapters"] = "Todos los capítulos",
    ["Unread Only"] = "Solo no leídos",
    ["In Progress"] = "En curso",
    ["Downloaded Only"] = "Solo descargados",
    ["Filter Chapters"] = "Filtrar capítulos",
    ["Filter (%1)"] = "Filtro (%1)",
    ["Sort: Chapter # Asc ↑"] = "Orden: Capítulo asc. ↑",
    ["Sort: Chapter # Desc ↓"] = "Orden: Capítulo desc. ↓",
    ["Sort: List Order"] = "Orden: Orden de la lista",
    ["⬇ Download Selected (%1)"] = "⬇ Descargar seleccionados (%1)",
    ["Select All Visible"] = "Seleccionar todos los visibles",
    ["Clear Selection & Exit Select Mode"] = "Limpiar selección y salir",
    ["⬇ Download All Unread (%1)"] = "⬇ Descargar todos los no leídos (%1)",
    ["⬇ Download Entire Series (All %1)"] = "⬇ Descargar serie completa (Todos %1)",
    ["☑ Multi-Select Chapters"] = "☑ Selección múltiple de capítulos",
    ["☑ Select Series (Multi-Series Batch Download)"] = "☑ Seleccionar series (descarga por lotes)",
    ["⬇ Download Selected Series — All (%1)"] = "⬇ Descargar series seleccionadas — Todo (%1)",
    ["⬇ Download Selected Series — Unread (%1)"] = "⬇ Descargar series seleccionadas — No leídos (%1)",
    ["Select All Visible Series"] = "Seleccionar todas las series visibles",
    ["⬇ Download All Unread Here (%1 series)"] = "⬇ Descargar no leídos aquí (%1 series)",
    ["Switch to List View"] = "Cambiar a vista de lista",
    ["Switch to Grid (3x3) View"] = "Cambiar a cuadrícula (3x3)",
    ["↻ Refresh"] = "↻ Actualizar",
    ["No downloaded manga yet."] = "Aún no hay manga descargado.",
    ["No series found."] = "No se encontraron series.",
    ["No chapters match the current filter."] = "Ningún capítulo coincide con el filtro.",
    ["No libraries found."] = "No se encontraron bibliotecas.",
    ["No collections found."] = "No se encontraron colecciones.",
    ["Komga Libraries (hold to batch download)"] = "Bibliotecas Komga (mantén para descargar lote)",
    ["Collections (hold to download all)"] = "Colecciones (mantén para descargar todo)",
    ["⬇ Download All Unread in Library"] = "⬇ Descargar no leídos de la biblioteca",
    ["⬇ Download Entire Library (All)"] = "⬇ Descargar biblioteca completa (Todo)",
    ["Browse Series"] = "Explorar series",
    ["⬇ Download Entire Collection (All)"] = "⬇ Descargar colección completa (Todo)",
    ["⬇ Download Collection Unread"] = "⬇ Descargar no leídos de la colección",
    ["Open Collection"] = "Abrir colección",

    -- Queue & Progress
    ["Download queue is empty."] = "La cola de descargas está vacía.",
    ["Queue Actions"] = "Acciones de cola",
    ["▶ Resume Queue"] = "▶ Reanudar cola",
    ["▶ Start Downloads"] = "▶ Iniciar descargas",
    ["⏸ Pause Queue"] = "⏸ Pausar cola",
    ["↻ Retry Failed (%1)"] = "↻ Reintentar fallidas (%1)",
    ["Clear Completed"] = "Limpiar completadas",
    ["Cancel All"] = "Cancelar todo",
    ["Cancel this chapter"] = "Cancelar este capítulo",
    ["Retry this chapter"] = "Reintentar este capítulo",
    ["Download queue cancelled."] = "Cola de descargas cancelada.",
    ["Tap to cancel"] = "Toca para cancelar",
    ["[%1] Ch %2/%3 — Starting…\nTap to cancel"] = "[%1] Cap %2/%3 — Iniciando…\nToca para cancelar",
    ["Komga Batch Complete\nDownloaded: %1 • Skipped: %2 • Failed: %3"] = "Lote Komga completado\nDescargados: %1 • Omitidos: %2 • Fallidos: %3",
    ["Komga batch download finished. Wi-Fi turned off."] = "Descarga por lotes de Komga finalizada. Wi-Fi desactivado.",
    ["Download blocked by storage guardrail:\n%1"] = "Descarga bloqueada por límite de almacenamiento:\n%1",
    ["Batch download blocked by storage guardrail:\n%1"] = "Descarga por lotes bloqueada por almacenamiento:\n%1",
    ["Sync blocked by storage guardrail:\n%1"] = "Sincronización bloqueada por almacenamiento:\n%1",

    -- Sync & Reader Hooks
    ["This document is not linked to Komga."] = "Este documento no está vinculado a Komga.",
    ["Komga progress saved (page %1/%2)."] = "Progreso guardado en Komga (pág. %1/%2).",
    ["Offline: progress queued to sync on reconnect."] = "Sin conexión: progreso en cola para sincronizar al reconectar.",
    ["Progress sync queued (%1)."] = "Progreso en cola de sincronización (%1).",
    ["Komga pull failed: %1"] = "Error al recibir progreso de Komga: %1",
    ["Jumped to Komga page %1."] = "Saltado a la página %1 de Komga.",
    ["Komga server is ahead at page %1. Jump there?"] = "El servidor Komga va más adelantado en la página %1. ¿Saltar allí?",
    ["Komga server is at page %1. Jump there?"] = "El servidor Komga está en la página %1. ¿Saltar allí?",
    ["Already in sync with Komga."] = "Ya está sincronizado con Komga.",
    ["Open next chapter: %1?"] = "¿Abrir siguiente capítulo: %1?",
    ["Download & open next chapter: %1?"] = "¿Descargar y abrir siguiente capítulo: %1?",
    ["Open Next"] = "Abrir siguiente",
    ["Next chapter is not downloaded and device is offline."] = "El siguiente capítulo no está descargado y el dispositivo está sin conexión.",
    ["Chapter is not downloaded and device is offline."] = "El capítulo no está descargado y el dispositivo está sin conexión.",
    ["Synced %1 chapter(s), %2 remaining."] = "Sincronizados %1 capítulos, %2 pendientes.",
    ["Synced %1 chapter(s), %2 failed, %3 remaining."] = "Sincronizados %1 capítulos, %2 fallidos, %3 pendientes.",

    -- Settings Menu
    ["Server & Security"] = "Servidor y seguridad",
    ["Downloads & Naming"] = "Descargas y nombres",
    ["Reading & Sync"] = "Lectura y sincronización",
    ["Display & Cache"] = "Pantalla y caché",
    ["Server Profiles (%1)"] = "Perfiles de servidor (%1)",
    ["Custom"] = "Personalizado",
    ["(not set)"] = "(sin configurar)",
    ["(No saved profiles yet)"] = "(Aún no hay perfiles guardados)",
    ["Save Current Server as Profile…"] = "Guardar servidor actual como perfil…",
    ["Save Server Profile"] = "Guardar perfil de servidor",
    ["Save Profile"] = "Guardar perfil",
    ["Delete Saved Profile"] = "Eliminar perfil guardado",
    ["Delete '%1'"] = "Eliminar '%1'",
    ["Saved server profile '%1'."] = "Perfil de servidor '%1' guardado.",
    ["Switched Komga server to '%1'."] = "Servidor Komga cambiado a '%1'.",
    ["Server URL: %1"] = "URL del servidor: %1",
    ["API Key: %1"] = "Clave API: %1",
    ["Login & Auto-Generate API Key…"] = "Iniciar sesión y generar clave API…",
    ["Test Connection"] = "Probar conexión",
    ["Connected to Komga as %1!"] = "¡Conectado a Komga como %1!",
    ["Connection failed: %1"] = "Error de conexión: %1",
    ["CF-Access-Client-Id: %1"] = "CF-Access-Client-Id: %1",
    ["CF-Access-Client-Secret: %1"] = "CF-Access-Client-Secret: %1",
    ["Allow self-signed / insecure TLS (LAN only)"] = "Permitir TLS autofirmado / inseguro (solo LAN)",
    ["Download Folder: %1"] = "Carpeta de descargas: %1",
    ["Group by Series Subfolder"] = "Agrupar en subcarpeta por serie",
    ["Group by Library Subfolder"] = "Agrupar en subcarpeta por biblioteca",
    ["Filename Template: %1"] = "Plantilla de nombre: %1",
    ["Default Next-N Chapters: %1"] = "Capítulos siguientes por defecto: %1",
    ["Low-Storage Guardrail: %1 MB min free"] = "Límite de espacio libre: mín. %1 MB",
    ["Low-Storage Guardrail: Off"] = "Límite de espacio libre: Desactivado",
    ["Auto-Disable Wi-Fi After Batch Download"] = "Apagar Wi-Fi automáticamente tras descarga por lotes",
    ["Convert AVIF/HEIF/JXL Pages: %1"] = "Convertir páginas AVIF/HEIF/JXL: %1",
    ["Two-Way Komga Progress Sync"] = "Sincronización bidireccional con Komga",
    ["Pull Progress Mode: %1"] = "Modo recibir progreso: %1",
    ["Flush Offline Progress Queue (%1 pending)"] = "Enviar cola de progreso pendiente (%1)",
    ["Auto-Manga Mode (RTL for RIGHT_TO_LEFT)"] = "Modo Manga automático (RTL para RIGHT_TO_LEFT)",
    ["Auto-Prefetch Next Chapters: %1"] = "Precargar siguientes capítulos: %1",
    ["Keep Recent Chapters: %1 (cleans older finished)"] = "Conservar capítulos recientes: %1 (limpia antiguos)",
    ["Keep Recent Chapters: Off (keep all)"] = "Conservar capítulos recientes: No (conservar todos)",
    ["Auto-Open Next Chapter Without Prompt"] = "Abrir siguiente capítulo automáticamente sin preguntar",
    ["View Mode: %1"] = "Modo de vista: %1",
    ["Grid (3x3 Covers)"] = "Cuadrícula (3x3 portadas)",
    ["List"] = "Lista",
    ["Cache Color Covers"] = "Caché de portadas a color",
    ["Cover Cache: %1 files (%2)"] = "Caché de portadas: %1 archivos (%2)",
    ["Clear Cover Cache (Delete Files)"] = "Vaciar caché de portadas (borrar archivos)",
    ["Deleted %1 cached cover file(s)."] = "Eliminados %1 archivos de portadas en caché.",
    ["Clear Metadata Cache (Keep Downloaded Books)"] = "Vaciar caché de metadatos (conserva descargados)",
    ["Metadata cache cleared."] = "Caché de metadatos vaciada.",
    ["Configure Komga server first."] = "Configura primero el servidor Komga.",
    ["Komga server not configured."] = "Servidor Komga no configurado.",
    ["Refused insecure HTTPS-to-HTTP redirect"] = "Redirección insegura HTTPS a HTTP bloqueada",
    ["Server redirected to Cloudflare Access login — configure CF-Access Client ID & Secret in Komga Settings"] = "El servidor redirigió al acceso de Cloudflare Access — configura CF-Access Client ID y Secret en Ajustes de Komga",
    ["Check Kobo Wi-Fi connection and server URL"] = "Comprueba la conexión Wi-Fi del Kobo y la URL del servidor",
    ["Error: %1"] = "Error: %1",
}

function L10n.setLanguage(lang)
    lang_override = lang
end

function L10n.getLanguage()
    if type(lang_override) == "string" and lang_override ~= "" then
        return lang_override
    end
    if G_reader_settings and G_reader_settings.readSetting then
        local ok, lang = pcall(G_reader_settings.readSetting, G_reader_settings, "language")
        if ok and type(lang) == "string" and lang ~= "" then
            return lang
        end
    end
    return "en"
end

function L10n.isSpanish()
    local lang = L10n.getLanguage():lower()
    return lang == "es" or lang:sub(1, 3) == "es_" or lang:sub(1, 3) == "es-"
end

function L10n.t(msgid)
    if type(msgid) ~= "string" then
        return tostring(msgid or "")
    end
    if L10n.isSpanish() then
        local translated = L10n.ES[msgid]
        if translated then
            return translated
        end
    end
    return core_gettext(msgid)
end

return L10n
