local Blitbuffer = require("ffi/blitbuffer")
local CacheItem = require("cacheitem")
local Configurable = require("configurable")
local DocCache = require("document/doccache")
local DrawContext = require("ffi/drawcontext")
local CanvasContext = require("document/canvascontext")
local Geom = require("ui/geometry")
local KaleidoManga = require("ui/kaleido_manga")
local Math = require("optmath")
local TileCacheItem = require("document/tilecacheitem")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

--[[
This is an abstract interface to a document
]]--
local Document = {
    -- file name
    file = nil,
    -- engine instance
    _document = nil,

    links = nil, -- table

    GAMMA_NO_GAMMA = 1.0,

    -- override bbox from original page's getUsedBBox
    bbox = nil, -- table

    -- flag to show whether the document was opened successfully
    is_open = false,

    -- flag to show that the document needs to be unlocked by a password
    is_locked = false,

    -- flag to show that the document is edited and needs to write back to disk
    is_edited = false,

    -- whether this document can be rendered in color
    is_color_capable = true,
    -- bb type needed by engine for color rendering
    color_bb_type = Blitbuffer.TYPE_BBRGB32,

    -- image content stats, if supported by the engine
    _drawn_images_count = nil,
    _drawn_images_surface_ratio = nil,
}

function Document:extend(subclass_prototype)
    local o = subclass_prototype or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function Document:new(o)
    o = self:extend(o)
    if o._init then o:_init() end
    if o.init then o:init() end
    return o
end

-- base document initialization should be called on each document init
function Document:_init()
    self.links = {}
    self.bbox = {}
    self.configurable = Configurable:new{}
    self.info = {
        -- whether the document is pageable
        has_pages = false,
        number_of_pages = 0,
        -- if not pageable, length of the document in pixels
        doc_height = 0,
    }

    -- Should be updated by a call to Document.updateColorRendering(self) in subclasses
    self.render_color = false

    -- Those may be updated via KOptOptions, or the DitheringUpdate event.
    -- Whether HW dithering is enabled
    self.hw_dithering = false
    -- Whether SW dithering is enabled
    self.sw_dithering = false

    -- Zero-init those to be able to drop the nil guards at runtime
    self._drawn_images_count = 0
    self._drawn_images_surface_ratio = 0
end

-- override this method to open a document
function Document:init()
end

-- this might be overridden by a document implementation
function Document:unlock(password)
    -- return true instead when the password provided unlocked the document
    return false
end

-- this might be overridden by a document implementation
-- (in which case, do make sure it calls this one, too, to avoid refcounting mismatches in DocumentRegistry!)
-- Returns true if the Document instance needs to be destroyed (no more live refs),
-- false if not (i.e., we've just decreased the refcount, so, leave internal engine data alone).
-- nil if all hell broke loose.
function Document:close()
    local DocumentRegistry = require("document/documentregistry")
    if self.is_open then
        local refcount = DocumentRegistry:closeDocument(self.file)
        if refcount == 0 then
            self.is_open = false
            self._document:close()
            self._document = nil

            -- NOTE: DocumentRegistry:openDocument will force a GC sweep the next time we open a Document.
            --       MµPDF will also do a bit of spring cleaning of its internal cache when opening a *different* document.
            return true
        else
            -- This can happen in perfectly sane contexts (i.e., Reader -> History -> View fullsize cover on the *same* book).
            logger.dbg("Document: Decreased refcount to", refcount, "for", self.file)
            return false
        end
    else
        logger.warn("Tried to close an already closed document:", self.file)
        return nil
    end
end

-- check if document is edited and needs to write to disk
function Document:isEdited()
    return self.is_edited
end

-- discard change will set is_edited flag to false and implematation of Document
-- should check the is_edited flag before writing document
function Document:discardChange()
    self.is_edited = false
end

-- this might be overridden by a document implementation
function Document:getNativePageDimensions(pageno)
    local hash = "pgdim|"..self.file.."|"..self.mod_time.."|"..pageno
    local cached = DocCache:check(hash)
    if cached then
        return cached[1]
    end
    local page = self._document:openPage(pageno)
    local page_size_w, page_size_h = page:getSize(self.dc_null)
    local page_size = Geom:new{ w = page_size_w, h = page_size_h }
    DocCache:insert(hash, CacheItem:new{ page_size })
    page:close()
    return page_size
end

function Document:getDocumentProps()
    -- pdfdocument, djvudocument
    return self._document:getMetadata()
    -- credocument, picdocument - overridden by a document implementation
end

function Document:getProps(cached_doc_metadata)
    local function makeNilIfEmpty(str)
        if str == "" then
            return nil
        end
        return str
    end
    local props = cached_doc_metadata or self:getDocumentProps()
    local title = makeNilIfEmpty(props.title or props.Title)
    local authors = makeNilIfEmpty(props.authors or props.author or props.Author)
    local series = makeNilIfEmpty(props.series or props.Series)
    local series_index
    if series and string.find(series, "#") then
        -- If there's a series index in there, split it off to series_index, and only store the name in series.
        -- This property is currently only set by:
        --   * DjVu, for which I couldn't find a real standard for metadata fields
        --     (we currently use Series for this field, c.f., https://exiftool.org/TagNames/DjVu.html).
        --   * CRe, which could offer us a split getSeriesName & getSeriesNumber...
        --     except getSeriesNumber does an atoi, so it'd murder decimal values.
        --     So, instead, parse how it formats the whole thing as a string ;).
        local series_name
        series_name, series_index = series:match("(.*) #(%d+%.?%d-)$")
        if series_index then
            series = series_name
            series_index = tonumber(series_index)
        end
    end
    local language = makeNilIfEmpty(props.language or props.Language)
    local keywords = makeNilIfEmpty(props.keywords or props.Keywords)
    local description = makeNilIfEmpty(props.description or props.Description or props.subject)
    local identifiers = makeNilIfEmpty(props.identifiers)
    return {
        title        = title,
        authors      = authors,
        series       = series,
        series_index = series_index,
        language     = language,
        keywords     = keywords,
        description  = description,
        identifiers  = identifiers,
    }
end

function Document:_readMetadata()
    self.mod_time = lfs.attributes(self.file, "modification")
    self.info.number_of_pages = self._document:getPages()
    return true
end

function Document:getPageCount()
    return self.info.number_of_pages
end

-- Some functions that look quite silly, but they can be
-- overridden for document types that support separate flows
-- (e.g. CreDocument)
function Document:hasNonLinearFlows()
    return false
end

function Document:hasHiddenFlows()
    return false
end

function Document:getNextPage(page)
    local new_page = page + 1
    return (new_page > 0 and new_page <= self.info.number_of_pages) and new_page or 0
end

function Document:getPrevPage(page)
    if page == 0 then return self.info.number_of_pages end
    local new_page = page - 1
    return (new_page > 0 and new_page <= self.info.number_of_pages) and new_page or 0
end

function Document:getTotalPagesLeft(page)
    return self.info.number_of_pages - page
end

function Document:getPageFlow(page)
    return 0
end

function Document:getFirstPageInFlow(flow)
    return 1
end

function Document:getTotalPagesInFlow(flow)
    return self.info.number_of_pages
end

function Document:getPageNumberInFlow(page)
    return page
end

-- Transform a given rect according to the specified zoom & rotation
function Document:transformRect(native_rect, zoom, rotation)
    local rect = native_rect:copy()
    if rotation == 90 or rotation == 270 then
        -- switch orientation
        rect.w, rect.h = rect.h, rect.w
    end
    -- Apply the zoom factor, and round to integer in a sensible manner
    rect:transformByScale(zoom)
    return rect
end

-- Ditto, but we get the input rect from the full page dimensions for a given page number
function Document:getPageDimensions(pageno, zoom, rotation)
    local native_rect = self:getNativePageDimensions(pageno)
    return self:transformRect(native_rect, zoom, rotation)
end

function Document:getSmartCropBBox(pageno)
    local native_size = self:getNativePageDimensions(pageno)
    local full_bbox = {
        x0 = 0,
        y0 = 0,
        x1 = native_size.w,
        y1 = native_size.h,
    }
    if not self._document or native_size.w <= 0 or native_size.h <= 0 then
        return full_bbox
    end
    local hash = "preader_smartcrop|" .. tostring(self.file) .. "|" .. tostring(self.mod_time or 0) .. "|" .. pageno
    local cached = DocCache:check(hash)
    if cached and cached.bbox then
        return cached.bbox
    end

    -- Render a lightweight ~256px max-dim 8bpp grayscale probe (~64KB RAM, <2ms total)
    local max_dim = math.max(native_size.w, native_size.h)
    local probe_zoom = math.min(1.0, 256 / max_dim)
    local pw = math.max(1, math.floor(native_size.w * probe_zoom + 0.5))
    local ph = math.max(1, math.floor(native_size.h * probe_zoom + 0.5))

    local detected_bbox = full_bbox
    local probe_bb = nil
    local page = nil
    local ok, err = pcall(function()
        local dc = DrawContext.new()
        dc:setZoom(probe_zoom)
        probe_bb = Blitbuffer.new(pw, ph, Blitbuffer.TYPE_BB8)
        page = self._document:openPage(pageno)
        page:draw(dc, probe_bb, 0, 0, self.render_mode or 0)
        page:close()
        page = nil

        local pad = math.max(2, math.floor(math.min(pw, ph) * 0.008))
        local box = KaleidoManga.detectContentBBox(probe_bb, {
            step = 2,
            padding = pad,
        })
        probe_bb:free()
        probe_bb = nil

        if box and box.cropped and box.w > 0 and box.h > 0 then
            local inv_x = native_size.w / pw
            local inv_y = native_size.h / ph
            local x0 = math.max(0, math.floor(box.x0 * inv_x))
            local y0 = math.max(0, math.floor(box.y0 * inv_y))
            local x1 = math.min(native_size.w, math.ceil(box.x1 * inv_x))
            local y1 = math.min(native_size.h, math.ceil(box.y1 * inv_y))
            if x1 > x0 and y1 > y0 then
                detected_bbox = { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
            end
        end
    end)
    if page and page.close then
        pcall(page.close, page)
    end
    if probe_bb and probe_bb.free then
        pcall(probe_bb.free, probe_bb)
    end
    if not ok then
        logger.warn("Document:getSmartCropBBox failed:", err)
    end

    DocCache:insert(hash, CacheItem:new{ bbox = detected_bbox, size = 160 })
    return detected_bbox
end

function Document:getPageBBox(pageno)
    local bbox = self.bbox[pageno] -- exact
    if bbox ~= nil then
        return bbox
    end
    if G_reader_settings and G_reader_settings:isTrue("preader_smart_margin_crop")
            and self.info and self.info.has_pages and not self.is_djvu
            and not (self.configurable and self.configurable.text_wrap == 1) then
        return self:getSmartCropBBox(pageno)
    end
    local oddEven = Math.oddEven(pageno)
    bbox = self.bbox[oddEven] -- odd/even
    if bbox ~= nil then -- last used up to this page
        return bbox
    else
        for i = 0,pageno do
            bbox = self.bbox[ pageno - i ]
            if bbox ~= nil then
                return bbox
            end
        end
    end
    if bbox == nil then -- fallback bbox
        bbox = self:getUsedBBox(pageno)
    end
    return bbox
end

--[[
This method returns pagesize if bbox is corrupted
--]]
function Document:getUsedBBoxDimensions(pageno, zoom, rotation)
    local bbox
    if not self.bbox[pageno]
            and G_reader_settings and G_reader_settings:isTrue("preader_smart_margin_crop")
            and self.info and self.info.has_pages and not self.is_djvu
            and not (self.configurable and self.configurable.text_wrap == 1) then
        bbox = self:getSmartCropBBox(pageno)
    else
        bbox = self:getPageBBox(pageno)
    end
    -- clipping page bbox
    if bbox.x0 < 0 then bbox.x0 = 0 end
    if bbox.y0 < 0 then bbox.y0 = 0 end
    if bbox.x1 and bbox.x1 < 0 then bbox.x1 = 0 end
    if bbox.y1 and bbox.y1 < 0 then bbox.y1 = 0 end
    local ubbox_dimen
    if (not bbox.x1 or bbox.x0 >= bbox.x1) or (not bbox.y1 or bbox.y0 >= bbox.y1) then
        -- if document's bbox info is corrupted, we use the page size
        ubbox_dimen = self:getPageDimensions(pageno, zoom, rotation)
    else
        ubbox_dimen = Geom:new{
            x = bbox.x0,
            y = bbox.y0,
            w = bbox.x1 - bbox.x0,
            h = bbox.y1 - bbox.y0,
        }
        --- @note: Should we round this regardless of zoom?
        if zoom ~= 1 then
            ubbox_dimen:transformByScale(zoom)
        end
    end
    return ubbox_dimen
end

function Document:getToc()
    return self._document:getToc()
end

function Document:canHaveAlternativeToc()
    return false
end

function Document:isTocAlternativeToc()
    return false
end

function Document:getPageLinks(pageno)
    return nil
end

function Document:getLinkFromPosition(pageno, pos)
    return nil
end

function Document:getImageFromPosition(pos)
    return nil
end

function Document:getTextFromPositions(pos0, pos1)
    return nil
end

function Document:getTextBoxes(pageno)
    return nil
end

function Document:getOCRWord(pageno, rect)
    return nil
end

function Document:getCoverPageImage()
    return nil
end

function Document:findText()
    return nil
end

function Document:findAllText()
    return nil
end

function Document:updateColorRendering()
    if self.is_color_capable and CanvasContext.is_color_rendering_enabled then
        self.render_color = true
    else
        self.render_color = false
    end
end

function Document:getTileCacheValidity()
    return self.tile_cache_validity_ts
end

function Document:setTileCacheValidity(ts)
    self.tile_cache_validity_ts = ts
end

function Document:resetTileCacheValidity()
    self.tile_cache_validity_ts = os.time()
end

-- Everything that changes the pixels produced by the Kaleido reading pipeline has to be part of the tile hash,
-- otherwise toggling a display setting would keep serving stale tiles (from RAM *and* from the disk cache).
function Document:_getKaleidoHashKey(raw)
    if raw or not self:_isKaleidoMangaEnabled() then
        return "|km:off"
    end
    local compact_bw, derainbow_mode, contrast_preset, sat_boost = self:_getKaleidoSettings()
    return "|km:"..(compact_bw and "8" or "32")
                 .."|"..tostring(derainbow_mode)
                 .."|"..tostring(contrast_preset)
                 .."|"..tostring(sat_boost)
end

-- raw: hash for a tile that bypasses the Kaleido reading pipeline (i.e., covers)
function Document:getFullPageHash(pageno, zoom, rotation, gamma, saturation, raw)
    return "renderpg|"..self.file.."|"..self.mod_time.."|"..pageno.."|"
                    ..zoom.."|"..rotation.."|"..gamma.."|"..(self.configurable.background_cleanup or 0).."|"
                    ..self.render_mode..(self.render_color and "|color" or "|bw")
                    ..(self.reflowable_font_size and "|"..self.reflowable_font_size or "")
                    .."|"..saturation..self:_getKaleidoHashKey(raw)
end

function Document:getPagePartHash(pageno, zoom, rotation, gamma, saturation, rect)
    return "renderpgpart|"..self.file.."|"..self.mod_time.."|"..pageno.."|"
                    ..tostring(rect).."|"..zoom.."|"..tostring(rect.scaled_rect)
                    .."|"..rotation.."|"..gamma.."|"..(self.configurable.background_cleanup or 0).."|"
                    ..self.render_mode..(self.render_color and "|color" or "|bw")
                    ..(self.reflowable_font_size and "|"..self.reflowable_font_size or "")
                    .."|"..saturation..self:_getKaleidoHashKey()
end

function Document:_getKaleidoSettings()
    local settings = G_reader_settings
    local compact_bw = not settings or settings:nilOrTrue("preader_kaleido_compact_bw")
    local derainbow_mode = settings and settings:readSetting("preader_kaleido_derainbow_mode") or "balanced"
    local contrast_preset = settings and settings:readSetting("preader_manga_contrast_preset")
        or KaleidoManga.DEFAULT_CONTRAST_PRESET
    local sat_boost = settings and settings:readSetting("preader_kaleido_saturation_boost")
        or KaleidoManga.DEFAULT_SATURATION_BOOST
    return compact_bw, derainbow_mode, contrast_preset, sat_boost
end

function Document:_isKaleidoMangaEnabled()
    if not self.render_color or self.is_djvu then
        return false
    end
    if not (self.info and self.info.has_pages) then
        return false
    end
    if G_reader_settings and not G_reader_settings:nilOrTrue("preader_kaleido_smart_mode") then
        return false
    end
    return true
end

function Document:_applyKaleidoMangaPipeline(tile)
    if not tile or not tile.bb then
        return
    end
    local is_bgr = CanvasContext.is_bgr == true
    local meta = KaleidoManga.analyzeBlitBuffer(tile.bb, { is_bgr = is_bgr })
    tile.preader_meta = meta

    local compact_bw, derainbow_mode, contrast_preset, sat_boost = self:_getKaleidoSettings()

    if not meta.is_colored then
        local dr_strength = 0
        if meta.has_screentone and derainbow_mode ~= "off" then
            dr_strength = KaleidoManga.DERAINBOW_STRENGTHS[derainbow_mode] or KaleidoManga.DERAINBOW_STRENGTHS.balanced
        end
        local bb_type = tile.bb.getType and tile.bb:getType()
        if compact_bw and bb_type == Blitbuffer.TYPE_BBRGB32 then
            local compact_bb = KaleidoManga.compactRGB32ToBB8(tile.bb, is_bgr, dr_strength)
            if compact_bb then
                tile.bb = compact_bb
            end
        elseif bb_type == Blitbuffer.TYPE_BB8 and dr_strength > 0 then
            KaleidoManga.derainbowBB8InPlace(tile.bb, dr_strength)
        end
        if contrast_preset and contrast_preset ~= "off" then
            local cur_type = tile.bb.getType and tile.bb:getType()
            if cur_type == Blitbuffer.TYPE_BB8 then
                KaleidoManga.enhanceMangaContrastBB8(tile.bb, contrast_preset)
            end
        end
    else
        if sat_boost and math.abs(sat_boost - 1.0) >= 0.005 then
            KaleidoManga.boostColorSaturation(tile.bb, sat_boost, is_bgr)
        end
    end
end

function Document:isPageCached(pageno, zoom, rotation, gamma, saturation)
    if not self.file or not self.render_mode or not zoom then
        return false
    end
    local hash = self:getFullPageHash(pageno, zoom, rotation, gamma, saturation)
    local tile = DocCache:check(hash, TileCacheItem)
    if not tile then
        return false
    end
    if self.tile_cache_validity_ts then
        return tile.created_ts ~= nil and tile.created_ts >= self.tile_cache_validity_ts
    end
    return true
end

function Document:getLastDrawnKaleidoMeta()
    return self._last_drawn_meta
end

-- KoptInterface draws reflowed & optimized pages without going through Document:drawPage,
-- so ReaderView calls this before each draw to avoid inheriting the metadata of an older page.
function Document:clearLastDrawnKaleidoMeta()
    self._last_drawn_meta = nil
end

function Document:renderPage(pageno, rect, zoom, rotation, gamma, saturation, hinting)
    -- If rect contains a nested scaled_rect object, our caller handled scaling itself (e.g., drawPagePart)
    local is_prescaled = rect and rect.scaled_rect ~= nil or false
    -- drawPage always passes a rect, and hintPage always sets hinting: a full page requested with neither
    -- is a cover (KoptInterface:getCoverPageImage), which must not go through the reading pipeline.
    local is_cover = not rect and not hinting

    local hash, hash_excerpt, tile
    if is_prescaled then
        hash = self:getPagePartHash(pageno, zoom, rotation, gamma, saturation, rect)

        tile = DocCache:check(hash, TileCacheItem)
    else
        hash = self:getFullPageHash(pageno, zoom, rotation, gamma, saturation, is_cover)

        tile = DocCache:check(hash, TileCacheItem)

        -- In the is_prescaled branch above, we're *already* only rendering part of the page
        if not tile and rect then
            hash_excerpt = hash.."|"..tostring(rect)
            tile = DocCache:check(hash_excerpt)
        end
    end
    if tile then
        if self.tile_cache_validity_ts then
            if tile.created_ts and tile.created_ts >= self.tile_cache_validity_ts then
                return tile
            end
            logger.dbg("discarding stale cached tile")
        else
            return tile
        end
    end

    -- Proactively relieve RAM pressure before allocating a new page tile (prevents OOM on direct jumps)
    if DocCache.memoryPressureCheck then
        DocCache:memoryPressureCheck()
    end

    if hinting and not self._hint_burst_active then
        CanvasContext:enableCPUCores(2)
    end

    local page_size = self:getPageDimensions(pageno, zoom, rotation)

    -- This will be the actual render size (i.e., the BB's dimensions)
    local size
    if is_prescaled then
        -- Our caller already handled the scaling, honor it.
        -- And we don't particulalry care whether DocCache will be able to cache it in RAM, so no need to double-check.
        size = rect.scaled_rect
    else
        -- We prefer to render the full page, if it fits into cache...
        size = page_size
        if not DocCache:willAccept(size.w * size.h * (self.render_color and 4 or 1) + 512) then
            -- ...and if it doesn't...
            logger.dbg("Attempting to render only part of the page:", rect)
            --- @todo figure out how to better segment the page
            if not rect then
                logger.warn("No render region was specified, we won't render the page at all!")
                -- no rect specified, abort
                if hinting and not self._hint_burst_active then
                    CanvasContext:enableCPUCores(1)
                end
                return
            end
            -- ...only render the requested rect
            hash = hash_excerpt
            size = rect
        end
    end

    -- We need a draw context
    local dc = DrawContext.new()

    dc:setRotate(rotation)
    -- Make the context match the rotation,
    -- by pointing at the rotated origin via coordinates offsets.
    -- NOTE: We rotate our *Screen* bb on rotation (SetRotationMode), not the document,
    --       so we hardly ever exercise this codepath...
    --       AFAICT, the only thing that *ever* (attempted to) rotate the document was ReaderRotation's key bindings (RotationUpdate).
    --- @note: It was broken as all hell (it had likely never worked outside of its original implementation in KPV), and has been removed in #12658
    if rotation == 90 then
        dc:setOffset(page_size.w, 0)
    elseif rotation == 180 then
        dc:setOffset(page_size.w, page_size.h)
    elseif rotation == 270 then
        dc:setOffset(0, page_size.h)
    end
    dc:setZoom(zoom)

    if gamma ~= self.GAMMA_NO_GAMMA then
        dc:setGamma(gamma)
    end
    if saturation ~= 1.0 and dc.setSaturation then
        dc:setSaturation(saturation)
    end

    dc:setBackgroundCleanup((self.configurable.background_cleanup or 0) ~= 0)

    -- In scroll mode, rect (hence size) can be fractional. MuPDF truncates (offset + length) while the BB truncates
    -- length alone, so it would write one row or column past the end of our buffer: only ever pass it integers.
    local render_x, render_y = math.floor(size.x), math.floor(size.y)
    local render_w, render_h = math.max(1, math.floor(size.w)), math.max(1, math.floor(size.h))

    -- Render the page: prefer zero-copy page:draw_new (MuPDF) to avoid 6.2MB redundant alloc + memcpy
    local page = self._document:openPage(pageno)
    local bb
    if page.draw_new then
        local ok_draw, rendered_bb = pcall(page.draw_new, page, dc, render_w, render_h, render_x, render_y)
        if ok_draw and rendered_bb then
            bb = rendered_bb
        else
            logger.warn("Document:renderPage draw_new failed, falling back to draw:", rendered_bb)
        end
    end
    if not bb then
        bb = Blitbuffer.new(render_w, render_h, self.render_color and self.color_bb_type or nil)
        page:draw(dc, bb, render_x, render_y, self.render_mode)
    end
    page:close()

    -- Wrap our BB in a cache item for DocCache
    tile = TileCacheItem:new{
        -- we don't want to dump page fragments or covers to disk (unnecessary, and it would confuse DocCache's heuristics)
        persistent = not is_prescaled and not is_cover,
        doc_path = self.file,
        created_ts = os.time(),
        -- Copied, because size may be the caller's own (mutable) visible_area.
        -- Keeps the unrounded origin, so that the first row we rendered matches the first row the caller asks for.
        excerpt = Geom:new{ x = size.x, y = size.y, w = size.w, h = size.h },
        pageno = pageno,
        bb = bb,
    }

    -- PReader Kaleido 3 pipeline: classify B&W vs Color, compact B&W to 8bpp (4x RAM savings),
    -- suppress screentone rainbow moire, and boost color saturation on color pages.
    if not is_cover and self:_isKaleidoMangaEnabled() then
        local ok_km, err_km = pcall(self._applyKaleidoMangaPipeline, self, tile)
        if not ok_km then
            logger.warn("KaleidoManga pipeline error:", err_km)
        end
    end

    -- Compute accurate byte size AFTER potential 32bpp->8bpp compaction before LRU insertion
    tile.size = KaleidoManga.getBBByteSize(tile.bb) + 512
    DocCache:insert(hash, tile)

    if hinting and not self._hint_burst_active then
        CanvasContext:enableCPUCores(1)
    end
    return tile
end

-- a hint for the cache engine to paint a full page to the cache
--- @todo this should trigger a background operation
function Document:hintPage(pageno, zoom, rotation, gamma, saturation)
    logger.dbg("hinting page", pageno)
    self:renderPage(pageno, nil, zoom, rotation, gamma, saturation, true)
end

--[[
Draw page content to blitbuffer.
1. find tile in cache
2. if not found, call renderPage

@target: target blitbuffer
@rect: visible_area inside document page
--]]
function Document:drawPage(target, x, y, rect, pageno, zoom, rotation, gamma, saturation)
    local tile = self:renderPage(pageno, rect, zoom, rotation, gamma, saturation)
    if tile and not tile.preader_meta and self:_isKaleidoMangaEnabled() then
        local ok_meta, meta = pcall(KaleidoManga.analyzeBlitBuffer, tile.bb, { is_bgr = CanvasContext.is_bgr == true })
        if ok_meta and meta then
            tile.preader_meta = meta
        end
    end
    self._last_drawn_meta = tile and tile.preader_meta or nil
    -- Enable SW dithering if requested (only available in koptoptions)
    if self.sw_dithering then
        target:ditherblitFrom(tile.bb,
            x, y,
            rect.x - tile.excerpt.x,
            rect.y - tile.excerpt.y,
            rect.w, rect.h)
    else
        target:blitFrom(tile.bb,
            x, y,
            rect.x - tile.excerpt.x,
            rect.y - tile.excerpt.y,
            rect.w, rect.h)
    end
end

function Document:drawPageInverted(target, x, y, rect, pageno, zoom, rotation, gamma, saturation)
    local tile = self:renderPage(pageno, rect, zoom, rotation, gamma, saturation)
    if tile and not tile.preader_meta and self:_isKaleidoMangaEnabled() then
        local ok_meta, meta = pcall(KaleidoManga.analyzeBlitBuffer, tile.bb, { is_bgr = CanvasContext.is_bgr == true })
        if ok_meta and meta then
            tile.preader_meta = meta
        end
    end
    self._last_drawn_meta = tile and tile.preader_meta or nil
    if target:getType() == tile.bb:getType() then
        target:invertblitFrom(tile.bb,
            x, y,
            rect.x - tile.excerpt.x,
            rect.y - tile.excerpt.y,
            rect.w, rect.h)
    else
        -- The C blitter's BB_invert_blit_from calls exit(1) on mismatched types,
        -- which is what we get with a B&W page compacted to BB8 on a color (BBRGB32) screen.
        target:blitFrom(tile.bb,
            x, y,
            rect.x - tile.excerpt.x,
            rect.y - tile.excerpt.y,
            rect.w, rect.h)
        target:invertRect(x, y, rect.w, rect.h)
    end
end

function Document:getDrawnImagesStatistics()
    -- For now, only set by CreDocument in CreDocument:drawCurrentView()
    -- Returns 0, 0 (as per Document:init) otherwise.
    return self._drawn_images_count, self._drawn_images_surface_ratio
end

function Document:drawPagePart(pageno, native_rect, rotation)
    -- native_rect is straight from base, so not a Geom
    local rect = Geom:new(native_rect)

    local canvas_size = CanvasContext:getSize()
    -- Compute a zoom in order to scale to best fit, so that ImageViewer doesn't have to rescale further.
    -- Optionally, based on ImageViewer settings, we'll auto-rotate for the best resolution.
    local rotate = false
    if G_reader_settings:isTrue("imageviewer_rotate_auto_for_best_fit") then
        rotate = (canvas_size.w > canvas_size.h) ~= (rect.w > rect.h)
    end
    local zoom = rotate and math.min(canvas_size.w / rect.h, canvas_size.h / rect.w) or math.min(canvas_size.w / rect.w, canvas_size.h / rect.h)
    local scaled_rect = self:transformRect(rect, zoom, rotation)
    -- Stuff it inside rect so renderPage knows we're handling scaling ourselves
    rect.scaled_rect = scaled_rect

    -- Enable SMP via the hinting flag
    local tile = self:renderPage(pageno, rect, zoom, rotation, 1.0, 1.0, true)
    return tile.bb, rotate
end

function Document:getPageText(pageno)
    -- is this worth caching? not done yet.
    local page = self._document:openPage(pageno)
    local text = page:getPageText()
    page:close()
    return text
end

function Document:saveHighlight(pageno, item)
    return nil
end

function Document:deleteHighlight(pageno, item)
    return nil
end

function Document:updateHighlightContents(pageno, item, contents)
    return nil
end

--[[
helper functions
--]]
function Document:logMemoryUsage(pageno)
    local status_file = io.open("/proc/self/status", "r")
    local log_file = io.open("mem_usage_log.txt", "a+")
    local data = -1
    if status_file then
        for line in status_file:lines() do
            local s, n
            s, n = line:gsub("VmData:%s-(%d+) kB", "%1")
            if n ~= 0 then data = tonumber(s) end
            if data ~= -1 then break end
        end
        status_file:close()
    end
    if log_file then
        if log_file:seek("end") == 0 then -- write the header only once
            log_file:write("PAGE\tMEM\n")
        end
        log_file:write(string.format("%s\t%s\n", pageno, data))
        log_file:close()
    end
end

return Document
