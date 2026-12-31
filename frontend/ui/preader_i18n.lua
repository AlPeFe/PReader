--[[--
PReader Native Spanish (es) Localization Overlay.

Zero-dependency static Lua dictionary hooked cleanly into `frontend/gettext.lua`
as a fallback whenever upstream KOReader `.mo` catalogs do not define a custom
PReader string and the active locale starts with `es` (`es`, `es_ES`, `es_MX`, ...).
--]]

local PReaderI18n = {}

local ES = {
    -- Core PReader branding, dialogs & OTA
    ["PReader"] = "PReader",
    ["Exit PReader?"] = "¿Salir de PReader?",
    ["Restart PReader"] = "Reiniciar PReader",
    ["PReader is up to date."] = "PReader está actualizado.",
    ["PReader Quickstart Guide"] = "Guía rápida de PReader",
    ["Please report PReader bugs to \nhttps://github.com/AlPeFe/PReader/issues\n\nVersion:\n%1\n\nDetected device:\n%2"] =
        "Informa de errores de PReader en \nhttps://github.com/AlPeFe/PReader/issues\n\nVersión:\n%1\n\nDispositivo detectado:\n%2",
    ["PReader %1\n\nKobo Clara Colour Manga Edition.\nBuilt on KOReader with Kaleido 3 hybrid rendering, double-page spread splitting, and built-in Komga bulk manga client.\n\nLicensed under GNU Affero GPL v3.\n\nhttps://github.com/AlPeFe/PReader"] =
        "PReader %1\n\nEdición Manga para Kobo Clara Colour.\nBasado en KOReader con motor híbrido Kaleido 3, división automática de dobles páginas, Biblioteca Visual y cliente Komga integrado.\n\nLicencia GNU Affero GPL v3.\n\nhttps://github.com/AlPeFe/PReader",

    -- ReaderManga: Kaleido 3, Spread Split, Auto-Crop, LUT Contrast, Webtoon Mode
    ["Manga Mode (Clara Colour)"] = "Modo Manga (Clara Colour)",
    ["Toggle Manga Mode (Clara Colour)"] = "Alternar Modo Manga (Clara Colour)",
    ["One-Tap Manga Mode (RTL + Spread Split)"] = "Modo Manga en 1 toque (RTL + Dobles páginas)",
    ["Manga Mode enabled (RTL + Spread Split)."] = "Modo Manga activado (RTL + Dobles páginas).",
    ["Manga Mode disabled."] = "Modo Manga desactivado.",
    ["Auto-split double-page spreads"] = "Dividir automáticamente dobles páginas",
    ["Toggle auto-split double-page spreads"] = "Alternar división automática de dobles páginas",
    ["Auto-split double-page spreads: ON"] = "División automática de dobles páginas: SÍ",
    ["Auto-split double-page spreads: OFF"] = "División automática de dobles páginas: NO",
    ["Wide spread mode: %1"] = "Modo de dobles páginas: %1",
    ["Split in Portrait"] = "Dividir en vertical",
    ["Auto-rotate to Landscape"] = "Auto-rotar a horizontal",
    ["Split wide spreads in Portrait (Default)"] = "Dividir dobles páginas en vertical (Predeterminado)",
    ["Auto-rotate wide spreads to Landscape"] = "Auto-rotar dobles páginas a horizontal",
    ["Toggle wide spread mode (Portrait split / Landscape auto-rotate)"] = "Cambiar modo de dobles páginas (Dividir vertical / Auto-rotar horizontal)",
    ["View full spread (current page)"] = "Ver doble página completa (página actual)",
    ["Show spread half indicator (1/2 \u{25C0})"] = "Mostrar indicador de mitad (1/2 \u{25C0})",
    ["Smart Margin Auto-Crop (Fast FFI)"] = "Recorte inteligente de márgenes (FFI rápido)",
    ["Toggle Fast FFI Smart Margin Auto-Crop"] = "Alternar recorte inteligente de márgenes (FFI)",
    ["Smart Margin Auto-Crop (Fast FFI): ON"] = "Recorte inteligente de márgenes (FFI): SÍ",
    ["Smart Margin Auto-Crop (Fast FFI): OFF"] = "Recorte inteligente de márgenes (FFI): NO",
    ["Smart Kaleido 3 Color/B&W Mode"] = "Modo inteligente Kaleido 3 Color/B&N",
    ["Manga Contrast LUT: %1"] = "Contraste tinta LUT Manga: %1",
    ["Cycle Manga Black/White LUT contrast"] = "Cambiar contraste LUT blanco/negro Manga",
    ["Off"] = "Desactivado",
    ["Subtle"] = "Sutil",
    ["Crisp"] = "Nítido",
    ["Deep Ink"] = "Tinta profunda",
    ["Balanced"] = "Equilibrado",
    ["Strong"] = "Fuerte",
    ["Default"] = "Predeterminado",
    ["Anti-Rainbow Screentone Filter: %1"] = "Filtro anti-arcoíris de tramas: %1",
    ["Cycle Kaleido 3 anti-rainbow screentone filter"] = "Cambiar filtro anti-arcoíris Kaleido 3",
    ["Color Page Saturation Boost: %1×"] = "Realce de saturación en páginas a color: %1×",
    ["1.00× (Original)"] = "1.00× (Original)",
    ["Smart Ghost-Busting Refresh"] = "Refresco inteligente anti-ghosting",
    ["4× RAM B&W Cache Compaction"] = "Compactación de caché B&N (4× RAM)",

    -- Webtoon / Vertical Strip Mode (v3.0)
    ["Webtoon Mode (Vertical Scroll)"] = "Modo Webtoon (Scroll vertical)",
    ["Toggle Webtoon Mode (Vertical Scroll)"] = "Alternar Modo Webtoon (Scroll vertical)",
    ["Auto-detect Webtoons"] = "Autodetectar Webtoons",
    ["Webtoon Mode enabled (Vertical Scroll)."] = "Modo Webtoon activado (Scroll vertical).",
    ["Webtoon Mode disabled."] = "Modo Webtoon desactivado.",
    ["Webtoon Mode: ON"] = "Modo Webtoon: SÍ",
    ["Webtoon Mode: OFF"] = "Modo Webtoon: NO",
    ["Auto-detect Webtoons: ON"] = "Autodetectar Webtoons: SÍ",
    ["Auto-detect Webtoons: OFF"] = "Autodetectar Webtoons: NO",
    ["Webtoon Mode auto-enabled (Vertical Scroll)."] = "Modo Webtoon activado automáticamente (Scroll vertical).",
    ["Webtoon auto-detected (Vertical Scroll enabled)."] = "Webtoon detectado automáticamente (Scroll vertical activado).",

    -- Visual Cover Library (Biblioteca Visual — library.koplugin)
    ["Visual Library"] = "Biblioteca Visual",
    ["Biblioteca Visual"] = "Biblioteca Visual",
    ["Open Visual Library"] = "Abrir Biblioteca Visual",
    ["Scan Visual Library"] = "Escanear Biblioteca Visual",
    ["Library Folders"] = "Carpetas de biblioteca",
    ["Library folders"] = "Carpetas de biblioteca",
    ["Add folder…"] = "Añadir carpeta…",
    ["Rescan now"] = "Re-escanear ahora",
    ["All"] = "Todo",
    ["Books"] = "Libros",
    ["Manga"] = "Manga",
    ["Reading"] = "Leyendo",
    ["Unread"] = "No leídos",
    ["Completed"] = "Terminados",
    ["Continue reading"] = "Continuar leyendo",
    ["Continue reading (%1)"] = "Continuar leyendo (%1)",
    ["Start reading (%1)"] = "Empezar a leer (%1)",
    ["Read again (%1)"] = "Leer de nuevo (%1)",
    ["%1/%2 read"] = "%1/%2 leídos",
    ["%1 new"] = "%1 nuevos",
    ["In progress"] = "En curso",
    ["New"] = "Nuevo",
    ["Finished"] = "Terminado",
    ["Open on startup"] = "Abrir al iniciar",
    ["Smart manga grouping (fuzzy)"] = "Agrupación inteligente de manga (difusa)",
    ["Read ComicInfo.xml metadata"] = "Leer metadatos ComicInfo.xml",
    ["Cover cache"] = "Caché de portadas",
    ["Clear cover cache"] = "Limpiar caché de portadas",
    ["Grid View"] = "Vista en cuadrícula",
    ["List View"] = "Vista en lista",
    ["Sort by"] = "Ordenar por",
    ["Recent"] = "Reciente",
    ["Title"] = "Título",
    ["Progress"] = "Progreso",
    ["Added"] = "Añadido",

    -- Komga Super-Plugin (v2.0 + v3.0 Streaming & Read Lists)
    ["Komga Manga"] = "Komga Manga",
    ["Komga Manga (Bulk Download)"] = "Komga Manga (Descarga masiva)",
    ["Open Komga Manga"] = "Abrir Komga Manga",
    ["Komga Offline Library"] = "Biblioteca sin conexión de Komga",
    ["Komga Download Queue"] = "Cola de descargas de Komga",
    ["Komga: Sync Subscriptions"] = "Komga: Sincronizar suscripciones",
    ["Komga: Push Read Progress"] = "Komga: Subir progreso de lectura",
    ["Komga: Pull Read Progress"] = "Komga: Descargar progreso de lectura",
    ["★ Sync Subscriptions (Download New Chapters)"] = "★ Sincronizar suscripciones (Descargar nuevos capítulos)",
    ["★ Subscribed Series"] = "★ Series suscritas",
    ["Subscribe Series"] = "Suscribirse a la serie",
    ["Unsubscribe Series"] = "Anular suscripción",
    ["Continue Reading"] = "Continuar leyendo",
    ["Read Lists"] = "Listas de lectura",
    ["📑 Read Lists"] = "📑 Listas de lectura",
    ["Stream Now (No Download)"] = "Leer en streaming (Sin descargar)",
    ["⚡ Stream Now (No Download)"] = "⚡ Leer en streaming (Sin descargar)",
    ["Stream Now"] = "Leer en streaming",
    ["Download Full Chapter Locally"] = "Descargar capítulo completo localmente",
    ["Stream Cache (MB)"] = "Caché de streaming (MB)",
    ["Stream Prefetch Pages"] = "Páginas precargadas en streaming",
    ["Stream Image Format"] = "Formato de imagen en streaming",
    ["Download Entire Series"] = "Descargar serie completa",
    ["Download All Unread"] = "Descargar todos los no leídos",
    ["Download Next N Unread"] = "Descargar próximos N no leídos",
    ["Download Chapter Range"] = "Descargar rango de capítulos",
    ["Download Entire Read List"] = "Descargar lista de lectura completa",
    ["Download Unread in Read List"] = "Descargar no leídos de la lista",
    ["Select Series"] = "Seleccionar series",
    ["Downloaded / Offline Library"] = "Biblioteca descargada / Sin conexión",
    ["Server Profiles"] = "Perfiles de servidor",
    ["Cloudflare Access Client ID"] = "ID de cliente Cloudflare Access",
    ["Cloudflare Access Client Secret"] = "Secreto de cliente Cloudflare Access",
    ["Low-Storage Guardrail (MB)"] = "Límite mínimo de espacio libre (MB)",
    ["Auto-disable Wi-Fi when queue finishes"] = "Apagar Wi-Fi al terminar la cola",
    ["Allow self-signed TLS (LAN only)"] = "Permitir TLS autofirmado (solo LAN)",
    ["Libraries"] = "Bibliotecas",
    ["All Series"] = "Todas las series",
    ["Collections"] = "Colecciones",
    ["Recently Added"] = "Añadidos recientemente",
    ["On Deck"] = "En curso",
    ["Keep Reading"] = "Seguir leyendo",
    ["Settings"] = "Ajustes",
}

--- Check whether a locale string represents Spanish (`es`, `es_ES`, `es-MX`, etc.).
function PReaderI18n.isSpanish(lang)
    if type(lang) ~= "string" then
        return false
    end
    local lower = lang:lower()
    return lower == "es" or lower:sub(1, 3) == "es_" or lower:sub(1, 3) == "es-"
end

--- Return the overlay dictionary table for a given locale, or nil if none.
function PReaderI18n.getLanguageTable(lang)
    if PReaderI18n.isSpanish(lang) then
        return ES
    end
    return nil
end

--- Translate a single string for a given locale (passthrough if unknown or non-Spanish).
function PReaderI18n.translate(msgid, lang)
    if type(msgid) ~= "string" then
        return msgid
    end
    local tbl = PReaderI18n.getLanguageTable(lang)
    if tbl then
        return tbl[msgid] or msgid
    end
    return msgid
end

PReaderI18n.ES = ES

return PReaderI18n
