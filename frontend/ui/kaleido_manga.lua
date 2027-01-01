--[[--
Pure LuaJIT FFI accelerated Kaleido 3 manga image analyzer, memory compactor,
edge-preserving anti-rainbow screentone filter, ghost-busting refresh controller,
and double-page spread navigation helpers for PReader (Kobo Clara Colour).
--]]

local bit = require("bit")
local ffi = require("ffi")

local band = bit.band
local rshift = bit.rshift
local arshift = bit.arshift
local abs = math.abs
local floor = math.floor
local max = math.max
local min = math.min

-- Default BlitBuffer format constants matching KOReader's ffi/blitbuffer.lua.
-- Resolved dynamically if ffi/blitbuffer is loaded.
local DEFAULT_TYPES = {
    TYPE_BB4 = 0,
    TYPE_BB8 = 1,
    TYPE_BB8A = 2,
    TYPE_BBRGB16 = 3,
    TYPE_BBRGB24 = 4,
    TYPE_BBRGB32 = 5,
}

local function getBlitbuffer()
    local loaded = package.loaded["ffi/blitbuffer"]
    if loaded then
        return loaded
    end
    local ok, mod = pcall(require, "ffi/blitbuffer")
    if ok and type(mod) == "table" then
        return mod
    end
    return DEFAULT_TYPES
end

local KaleidoManga = {
    DEFAULT_STEP = 2,
    DEFAULT_COLOR_TOLERANCE = 22,
    DEFAULT_COLOR_RATIO_THRESHOLD = 0.0008, -- 0.08%, ignores tiny JPEG chroma noise
    DEFAULT_DARK_LUMA_THRESHOLD = 48,
    DEFAULT_SCREENTONE_DIFF_THRESHOLD = 28,
    DEFAULT_SCREENTONE_RATIO_THRESHOLD = 0.015,
    DEFAULT_SATURATION_BOOST = 1.28,
    -- What passes for aged paper: a bright, warm (R >= G >= B) and not too vivid background
    PAPER_LUMA_MIN = 140,
    PAPER_CHROMA_MIN = 8,
    PAPER_CHROMA_MAX = 80,
    DEFAULT_SPREAD_THRESHOLD = 1.15,
    DEFAULT_WEBTOON_RATIO = 2.1,
    DEFAULT_WEBTOON_MIN_PAGE_RATIO = 0.6,
    DEFAULT_DARK_EXIT_PREV = 0.42,
    DEFAULT_DARK_EXIT_CURR = 0.28,

    -- Fast FFI smart margin auto-crop defaults
    DEFAULT_CROP_STEP = 4,
    DEFAULT_CROP_TOLERANCE = 20,
    DEFAULT_CROP_NOISE_RATIO = 0.005,
    DEFAULT_CROP_PADDING = 6,
    DEFAULT_CROP_MIN_CONTENT_RATIO = 0.45,
    DEFAULT_CROP_MIN_MARGIN_RATIO = 0.015,
    DEFAULT_CROP_MAX_SIDE_RATIO = 0.35,
    DEFAULT_CROP_WHITE_MIN = 210,
    DEFAULT_CROP_BLACK_MAX = 45,

    -- Adaptive manga black-level & white-point LUT contrast presets
    DEFAULT_CONTRAST_PRESET = "crisp",
    CONTRAST_PRESETS = {
        off      = { black_pt = 0,  white_pt = 255, gamma = 1.00 },
        subtle   = { black_pt = 12, white_pt = 244, gamma = 1.04 },
        crisp    = { black_pt = 24, white_pt = 234, gamma = 1.12 },
        deep_ink = { black_pt = 42, white_pt = 222, gamma = 1.24 },
    },

    DERAINBOW_STRENGTHS = {
        off = 0.0,
        balanced = 0.65,
        strong = 0.92,
    },
}

-- Safe optional member lookup that never throws on LuaJIT FFI cdata structs
-- (indexing a non-existent member on cdata raises an error in LuaJIT).
local function getOptionalField(obj, field)
    if type(obj) == "table" then
        return obj[field]
    end
    local ok, val = pcall(function() return obj[field] end)
    if ok then
        return val
    end
    return nil
end

local function getBBType(bb, BB, default_type)
    local get_type = getOptionalField(bb, "getType")
    if type(get_type) == "function" then
        local t = get_type(bb)
        if t ~= nil then
            return t
        end
    end
    if type(bb) == "table" and bb.fmt ~= nil then
        return bb.fmt
    end
    return default_type
end

--- Return accurate byte size for a BlitBuffer (works with real KOReader FFI cdata BB and test mocks).
function KaleidoManga.getBBByteSize(bb)
    if not bb then
        return 0
    end
    if type(bb) == "table" and type(bb.getSize) == "function" then
        local sz = bb:getSize()
        if type(sz) == "number" then
            return sz
        end
    end
    local stride = tonumber(bb.stride)
    local h = tonumber(bb.h) or 0
    if stride and h > 0 then
        return stride * h
    end
    local w = tonumber(bb.w) or 0
    local BB = getBlitbuffer()
    local bb_type = getBBType(bb, BB, BB.TYPE_BB8)
    local bpp = 1
    if bb_type == BB.TYPE_BBRGB32 then
        bpp = 4
    elseif bb_type == BB.TYPE_BBRGB24 then
        bpp = 3
    elseif bb_type == BB.TYPE_BBRGB16 or bb_type == BB.TYPE_BB8A then
        bpp = 2
    end
    return w * h * bpp
end

local function emptyAnalysis(w, h)
    return {
        is_colored = false,
        color_ratio = 0.0,
        avg_luma = 255.0,
        dark_ratio = 0.0,
        screentone_ratio = 0.0,
        has_screentone = false,
        sampled_pixels = 0,
        width = w or 0,
        height = h or 0,
    }
end

local function checkScreentoneBlock(p00, p01, p10, p11, diff_thresh)
    -- 2x2 diagonal checkerboard energy: zero on pure vertical/horizontal edges
    -- and smooth gradients, large on alternating 1x1 checkerboards & 2x2 halftone dots.
    local checker = abs((p00 + p11) - (p01 + p10))
    if checker < diff_thresh * 2 then
        return false
    end
    local h_diff = abs(p00 - p01) + abs(p10 - p11)
    local v_diff = abs(p00 - p10) + abs(p01 - p11)
    return h_diff >= diff_thresh and v_diff >= diff_thresh
end

--- Estimate the background tint of aged/yellowed paper from the dominant bright tone of a page.
-- Uses the most common bright tone rather than the absolute brightest pixels, so that a pure white scanner border
-- around a yellowed page doesn't hide the paper tint.
-- Returns nil for neutral paper, and for anything that doesn't look like paper (dark, cold or vivid backgrounds).
-- @treturn number|nil paper_r
-- @treturn number paper_g
-- @treturn number paper_b
local function estimatePaperTint(data, base, w, h, stride, bpp, r_off, g_off, b_off)
    local step = max(1, floor(min(w, h) / 64))
    local count, sum_r, sum_g, sum_b = {}, {}, {}, {}
    for i = 0, 255 do
        count[i], sum_r[i], sum_g[i], sum_b[i] = 0, 0, 0, 0
    end
    for y = 0, h - 1, step do
        local row = base + y * stride
        for x = 0, w - 1, step do
            local idx = row + x * bpp
            local r = data[idx + r_off] or 0
            local g = data[idx + g_off] or 0
            local b = data[idx + b_off] or 0
            local luma = rshift(77 * r + 150 * g + 29 * b + 128, 8)
            count[luma] = count[luma] + 1
            sum_r[luma] = sum_r[luma] + r
            sum_g[luma] = sum_g[luma] + g
            sum_b[luma] = sum_b[luma] + b
        end
    end

    -- Find the most populated 9-level luma window among bright tones
    local best_n, best_luma = 0, nil
    for luma = KaleidoManga.PAPER_LUMA_MIN, 255 do
        local n = 0
        for i = luma - 4, min(255, luma + 4) do
            n = n + count[i]
        end
        if n > best_n then
            best_n, best_luma = n, luma
        end
    end
    if not best_luma then
        return nil
    end
    local r, g, b = 0, 0, 0
    for i = best_luma - 4, min(255, best_luma + 4) do
        r, g, b = r + sum_r[i], g + sum_g[i], b + sum_b[i]
    end
    r, g, b = r / best_n, g / best_n, b / best_n

    local chroma = r - b
    if r < g - 3 or g < b - 3
            or chroma < KaleidoManga.PAPER_CHROMA_MIN or chroma > KaleidoManga.PAPER_CHROMA_MAX then
        return nil
    end
    return r, g, b
end

--- Decide whether a pixel with noticeable raw chroma is merely ink or stain on tinted paper, rather than actual color.
local function isPaperTinted(r, g, b, paper_r, paper_g, paper_b, tol)
    -- Relative to the paper: neutral ink gets multiplied by the paper tint, so divide it back out.
    local paper_luma = 0.299 * paper_r + 0.587 * paper_g + 0.114 * paper_b
    local nr = r * paper_luma / paper_r
    local ng = g * paper_luma / paper_g
    local nb = b * paper_luma / paper_b
    if abs(nr - ng) <= tol and abs(nr - nb) <= tol and abs(ng - nb) <= tol then
        return true
    end
    -- Browned ink and darker page edges are further from neutral, but keep the warm hue of the paper.
    if r < g or g < b then
        return false
    end
    local chroma, paper_chroma = r - b, paper_r - paper_b
    if chroma <= paper_chroma + tol / 2 then
        return true
    end
    return chroma <= 2 * paper_chroma + tol / 2
        and abs((g - b) / chroma - (paper_g - paper_b) / paper_chroma) < 0.2
end

--- Fast stride-sampled FFI pixel analyzer for Kaleido 3 pages.
-- Detects color pages (ignoring JPEG chroma noise and yellowed paper), dark splash pages,
-- and fine manga halftones/screentones that trigger Kaleido 3 rainbow moire.
-- @tparam BlitBuffer bb
-- @tparam table|nil opts
-- @treturn table analysis metadata
function KaleidoManga.analyzeBlitBuffer(bb, opts)
    if not bb then
        return emptyAnalysis(0, 0)
    end

    local w = tonumber(bb.w) or 0
    local h = tonumber(bb.h) or 0
    if w <= 0 or h <= 0 then
        return emptyAnalysis(w, h)
    end

    opts = opts or {}
    local step = opts.step or KaleidoManga.DEFAULT_STEP
    if step < 1 then step = 1 end
    local color_tol = opts.color_tolerance or KaleidoManga.DEFAULT_COLOR_TOLERANCE
    local color_ratio_thresh = opts.color_ratio_threshold or KaleidoManga.DEFAULT_COLOR_RATIO_THRESHOLD
    local dark_luma_thresh = opts.dark_luma_threshold or KaleidoManga.DEFAULT_DARK_LUMA_THRESHOLD
    local st_diff_thresh = opts.screentone_diff_threshold or KaleidoManga.DEFAULT_SCREENTONE_DIFF_THRESHOLD
    local st_ratio_thresh = opts.screentone_ratio_threshold or KaleidoManga.DEFAULT_SCREENTONE_RATIO_THRESHOLD
    local is_bgr = opts.is_bgr == true

    local BB = getBlitbuffer()
    local bb_type = getBBType(bb, BB, BB.TYPE_BB8)
    local is_rgb32 = (bb_type == BB.TYPE_BBRGB32)
    local is_rgb24 = (bb_type == BB.TYPE_BBRGB24)
    local is_bb8 = (bb_type == BB.TYPE_BB8)

    local bpp
    if is_rgb32 then
        bpp = 4
    elseif is_rgb24 then
        bpp = 3
    elseif is_bb8 then
        bpp = 1
    else
        -- Unsupported pixel format (e.g., BB4 / RGB16): return safe defaults
        return emptyAnalysis(w, h)
    end

    local stride = tonumber(bb.stride) or (w * bpp)
    if stride < w * bpp then
        return emptyAnalysis(w, h)
    end

    local sampled = 0
    local color_pixels = 0
    local dark_pixels = 0
    local screentone_blocks = 0
    local luma_sum = 0
    local paper_r, paper_g, paper_b

    local y_limit = (h >= 2) and (h - 2) or 0
    local x_limit = (w >= 2) and (w - 2) or 0
    local can_check_st = (w >= 2 and h >= 2)

    if type(bb.data) == "cdata" then
        local ptr = ffi.cast("const uint8_t*", bb.data)

        if is_bb8 then
            for y = 0, y_limit, step do
                local row0 = y * stride
                local row1 = row0 + stride
                for x = 0, x_limit, step do
                    local p00 = ptr[row0 + x]
                    sampled = sampled + 1
                    luma_sum = luma_sum + p00
                    if p00 < dark_luma_thresh then
                        dark_pixels = dark_pixels + 1
                    end
                    if can_check_st then
                        local p01 = ptr[row0 + x + 1]
                        local p10 = ptr[row1 + x]
                        local p11 = ptr[row1 + x + 1]
                        if checkScreentoneBlock(p00, p01, p10, p11, st_diff_thresh) then
                            screentone_blocks = screentone_blocks + 1
                        end
                    end
                end
            end
        else
            -- RGB32 (bpp=4) or RGB24 (bpp=3)
            local r_off = is_bgr and 2 or 0
            local g_off = 1
            local b_off = is_bgr and 0 or 2
            paper_r, paper_g, paper_b = estimatePaperTint(ptr, 0, w, h, stride, bpp, r_off, g_off, b_off)

            for y = 0, y_limit, step do
                local row0 = y * stride
                local row1 = row0 + stride
                for x = 0, x_limit, step do
                    local idx00 = row0 + x * bpp
                    local r00 = ptr[idx00 + r_off]
                    local g00 = ptr[idx00 + g_off]
                    local b00 = ptr[idx00 + b_off]

                    sampled = sampled + 1

                    local d1 = r00 - g00
                    if d1 < 0 then d1 = -d1 end
                    local d2 = r00 - b00
                    if d2 < 0 then d2 = -d2 end
                    local d3 = g00 - b00
                    if d3 < 0 then d3 = -d3 end
                    if (d1 > color_tol or d2 > color_tol or d3 > color_tol)
                            and not (paper_r and isPaperTinted(r00, g00, b00, paper_r, paper_g, paper_b, color_tol)) then
                        color_pixels = color_pixels + 1
                    end

                    local p00 = rshift(77 * r00 + 150 * g00 + 29 * b00 + 128, 8)
                    luma_sum = luma_sum + p00
                    if p00 < dark_luma_thresh then
                        dark_pixels = dark_pixels + 1
                    end

                    if can_check_st then
                        local idx01 = idx00 + bpp
                        local idx10 = row1 + x * bpp
                        local idx11 = idx10 + bpp

                        local p01 = rshift(77 * ptr[idx01 + r_off] + 150 * ptr[idx01 + g_off] + 29 * ptr[idx01 + b_off] + 128, 8)
                        local p10 = rshift(77 * ptr[idx10 + r_off] + 150 * ptr[idx10 + g_off] + 29 * ptr[idx10 + b_off] + 128, 8)
                        local p11 = rshift(77 * ptr[idx11 + r_off] + 150 * ptr[idx11 + g_off] + 29 * ptr[idx11 + b_off] + 128, 8)

                        if checkScreentoneBlock(p00, p01, p10, p11, st_diff_thresh) then
                            screentone_blocks = screentone_blocks + 1
                        end
                    end
                end
            end
        end
    elseif type(bb.data) == "table" then
        -- Pure-Lua table fallback (supports 0-indexed or 1-indexed flat byte tables)
        local data = bb.data
        local base = (data[0] ~= nil) and 0 or 1

        if is_bb8 then
            for y = 0, y_limit, step do
                local row0 = y * stride + base
                local row1 = row0 + stride
                for x = 0, x_limit, step do
                    local p00 = data[row0 + x] or 0
                    sampled = sampled + 1
                    luma_sum = luma_sum + p00
                    if p00 < dark_luma_thresh then
                        dark_pixels = dark_pixels + 1
                    end
                    if can_check_st then
                        local p01 = data[row0 + x + 1] or 0
                        local p10 = data[row1 + x] or 0
                        local p11 = data[row1 + x + 1] or 0
                        if checkScreentoneBlock(p00, p01, p10, p11, st_diff_thresh) then
                            screentone_blocks = screentone_blocks + 1
                        end
                    end
                end
            end
        else
            local r_off = is_bgr and 2 or 0
            local g_off = 1
            local b_off = is_bgr and 0 or 2
            paper_r, paper_g, paper_b = estimatePaperTint(data, base, w, h, stride, bpp, r_off, g_off, b_off)

            for y = 0, y_limit, step do
                local row0 = y * stride + base
                local row1 = row0 + stride
                for x = 0, x_limit, step do
                    local idx00 = row0 + x * bpp
                    local r00 = data[idx00 + r_off] or 0
                    local g00 = data[idx00 + g_off] or 0
                    local b00 = data[idx00 + b_off] or 0

                    sampled = sampled + 1

                    if (abs(r00 - g00) > color_tol or abs(r00 - b00) > color_tol or abs(g00 - b00) > color_tol)
                            and not (paper_r and isPaperTinted(r00, g00, b00, paper_r, paper_g, paper_b, color_tol)) then
                        color_pixels = color_pixels + 1
                    end

                    local p00 = rshift(77 * r00 + 150 * g00 + 29 * b00 + 128, 8)
                    luma_sum = luma_sum + p00
                    if p00 < dark_luma_thresh then
                        dark_pixels = dark_pixels + 1
                    end

                    if can_check_st then
                        local idx01 = idx00 + bpp
                        local idx10 = row1 + x * bpp
                        local idx11 = idx10 + bpp

                        local p01 = rshift(77 * (data[idx01 + r_off] or 0) + 150 * (data[idx01 + g_off] or 0) + 29 * (data[idx01 + b_off] or 0) + 128, 8)
                        local p10 = rshift(77 * (data[idx10 + r_off] or 0) + 150 * (data[idx10 + g_off] or 0) + 29 * (data[idx10 + b_off] or 0) + 128, 8)
                        local p11 = rshift(77 * (data[idx11 + r_off] or 0) + 150 * (data[idx11 + g_off] or 0) + 29 * (data[idx11 + b_off] or 0) + 128, 8)

                        if checkScreentoneBlock(p00, p01, p10, p11, st_diff_thresh) then
                            screentone_blocks = screentone_blocks + 1
                        end
                    end
                end
            end
        end
    else
        return emptyAnalysis(w, h)
    end

    if sampled == 0 then
        return emptyAnalysis(w, h)
    end

    local color_ratio = color_pixels / sampled
    local avg_luma = luma_sum / sampled
    local dark_ratio = dark_pixels / sampled
    local screentone_ratio = screentone_blocks / sampled

    return {
        is_colored = color_ratio > color_ratio_thresh,
        color_ratio = color_ratio,
        avg_luma = avg_luma,
        dark_ratio = dark_ratio,
        screentone_ratio = screentone_ratio,
        has_screentone = screentone_ratio >= st_ratio_thresh,
        sampled_pixels = sampled,
        width = w,
        height = h,
    }
end

--- Edge-preserving diagonal anti-moire filter on an 8-bit TYPE_BB8 BlitBuffer in place.
-- Uses only two scanline ring buffers (~2 KB RAM at 1072px width, zero FFT allocation).
-- Applies the diagonal notch kernel [1,2,1; 2,4,2; 1,2,1]/16 ONLY on pixels exhibiting
-- 2D halftone/checkerboard oscillation with low monotonic edge gradient, keeping crisp
-- vertical/horizontal black line art, speech bubble borders, and kanji strokes untouched.
-- @tparam BlitBuffer bb TYPE_BB8 buffer
-- @tparam number strength blend factor in [0.0, 1.0]
-- @treturn BlitBuffer bb
function KaleidoManga.derainbowBB8InPlace(bb, strength)
    if not bb then
        return bb
    end
    strength = tonumber(strength) or 0.65
    if strength <= 0 then
        return bb
    end
    if strength > 1.0 then
        strength = 1.0
    end

    local w = tonumber(bb.w) or 0
    local h = tonumber(bb.h) or 0
    if w < 3 or h < 3 then
        return bb
    end

    local stride = tonumber(bb.stride) or w
    if stride < w then
        return bb
    end

    local s256 = floor(strength * 256 + 0.5)

    if type(bb.data) == "cdata" then
        local ptr = ffi.cast("uint8_t*", bb.data)
        -- Two-line ring buffer: ~2 KB total at 1072px width
        local prev_row = ffi.new("uint8_t[?]", w)
        local curr_row = ffi.new("uint8_t[?]", w)

        ffi.copy(prev_row, ptr, w)
        ffi.copy(curr_row, ptr + stride, w)

        for y = 1, h - 2 do
            local dst = ptr + y * stride
            local next_row = ptr + (y + 1) * stride

            for x = 1, w - 2 do
                local tl = prev_row[x - 1]
                local tc = prev_row[x]
                local tr = prev_row[x + 1]

                local ml = curr_row[x - 1]
                local cc = curr_row[x]
                local mr = curr_row[x + 1]

                local bl = next_row[x - 1]
                local bc = next_row[x]
                local br = next_row[x + 1]

                -- Sobel monotonic edge gradient (high on step edges & strokes, ~0 on halftones)
                local gx = (tr + 2 * mr + br) - (tl + 2 * ml + bl)
                if gx < 0 then gx = -gx end
                local gy = (bl + 2 * bc + br) - (tl + 2 * tc + tr)
                if gy < 0 then gy = -gy end
                local grad = rshift(gx > gy and gx or gy, 2)

                if grad < 56 then
                    -- Verify genuine 2D texture (rules out 1px vertical & horizontal black ink lines)
                    local h_var = abs(tl - tc) + abs(tc - tr)
                                + abs(ml - cc) + abs(cc - mr)
                                + abs(bl - bc) + abs(bc - br)
                    if h_var >= 80 then
                        local v_var = abs(tl - ml) + abs(ml - bl)
                                    + abs(tc - cc) + abs(cc - bc)
                                    + abs(tr - mr) + abs(mr - br)
                        if v_var >= 80 then
                            local diag_osc = (tl + tr + bl + br) - (tc + bc + ml + mr)
                            if diag_osc < 0 then diag_osc = -diag_osc end

                            local osc_x = 2 * cc - (ml + mr)
                            if osc_x < 0 then osc_x = -osc_x end
                            local osc_y = 2 * cc - (tc + bc)
                            if osc_y < 0 then osc_y = -osc_y end

                            if diag_osc >= 48 or (osc_x >= 48 and osc_y >= 48) then
                                local filtered = rshift(
                                    tl + 2 * tc + tr
                                    + 2 * ml + 4 * cc + 2 * mr
                                    + bl + 2 * bc + br + 8,
                                    4
                                )
                                local delta = filtered - cc
                                local blended = cc + arshift(delta * s256 + (delta >= 0 and 128 or -128), 8)
                                if blended < 0 then
                                    blended = 0
                                elseif blended > 255 then
                                    blended = 255
                                end
                                dst[x] = blended
                            end
                        end
                    end
                end
            end

            -- Advance ring buffer without allocating
            local tmp = prev_row
            prev_row = curr_row
            curr_row = tmp
            if y < h - 2 then
                ffi.copy(curr_row, next_row, w)
            end
        end
    elseif type(bb.data) == "table" then
        local data = bb.data
        local base = (data[0] ~= nil) and 0 or 1
        local prev_row = {}
        local curr_row = {}

        for x = 0, w - 1 do
            prev_row[x] = data[base + x] or 0
            curr_row[x] = data[base + stride + x] or 0
        end

        for y = 1, h - 2 do
            local dst_off = base + y * stride
            local next_off = base + (y + 1) * stride

            for x = 1, w - 2 do
                local tl = prev_row[x - 1]
                local tc = prev_row[x]
                local tr = prev_row[x + 1]

                local ml = curr_row[x - 1]
                local cc = curr_row[x]
                local mr = curr_row[x + 1]

                local bl = data[next_off + x - 1] or 0
                local bc = data[next_off + x] or 0
                local br = data[next_off + x + 1] or 0

                local gx = abs((tr + 2 * mr + br) - (tl + 2 * ml + bl))
                local gy = abs((bl + 2 * bc + br) - (tl + 2 * tc + tr))
                local grad = rshift(max(gx, gy), 2)

                if grad < 56 then
                    local h_var = abs(tl - tc) + abs(tc - tr)
                                + abs(ml - cc) + abs(cc - mr)
                                + abs(bl - bc) + abs(bc - br)
                    local v_var = abs(tl - ml) + abs(ml - bl)
                                + abs(tc - cc) + abs(cc - bc)
                                + abs(tr - mr) + abs(mr - br)
                    if h_var >= 80 and v_var >= 80 then
                        local diag_osc = abs((tl + tr + bl + br) - (tc + bc + ml + mr))
                        local osc_x = abs(2 * cc - (ml + mr))
                        local osc_y = abs(2 * cc - (tc + bc))
                        if diag_osc >= 48 or (osc_x >= 48 and osc_y >= 48) then
                            local filtered = rshift(
                                tl + 2 * tc + tr
                                + 2 * ml + 4 * cc + 2 * mr
                                + bl + 2 * bc + br + 8,
                                4
                            )
                            local blended = floor(cc + (filtered - cc) * strength + 0.5)
                            data[dst_off + x] = max(0, min(255, blended))
                        end
                    end
                end
            end

            local tmp = prev_row
            prev_row = curr_row
            curr_row = tmp
            if y < h - 2 then
                for x = 0, w - 1 do
                    curr_row[x] = data[next_off + x] or 0
                end
            end
        end
    end

    return bb
end

--- Compact a pure B&W 32bpp TYPE_BBRGB32 (or 24bpp) BlitBuffer into 8bpp TYPE_BB8 (4x RAM savings).
-- Optionally runs the adaptive edge-preserving anti-rainbow filter in the same pipeline,
-- and frees the old 32bpp buffer safely.
-- @tparam BlitBuffer bb
-- @tparam boolean is_bgr true on Kobo BGR32 framebuffers
-- @tparam number|nil derainbow_strength optional strength in (0, 1]
-- @tparam table|nil bb_factory optional BlitBuffer constructor table (defaults to ffi/blitbuffer)
-- @treturn BlitBuffer new_bb
-- @treturn number byte_size exact byte size (w * h)
function KaleidoManga.compactRGB32ToBB8(bb, is_bgr, derainbow_strength, bb_factory)
    if not bb then
        return nil, 0
    end

    local BB = bb_factory or getBlitbuffer()
    local w = tonumber(bb.w) or 0
    local h = tonumber(bb.h) or 0
    if w <= 0 or h <= 0 then
        return bb, KaleidoManga.getBBByteSize(bb)
    end

    local bb_type = getBBType(bb, BB)
    if bb_type == BB.TYPE_BB8 then
        if derainbow_strength and derainbow_strength > 0 then
            KaleidoManga.derainbowBB8InPlace(bb, derainbow_strength)
        end
        return bb, KaleidoManga.getBBByteSize(bb)
    end

    local bpp
    if bb_type == BB.TYPE_BBRGB32 then
        bpp = 4
    elseif bb_type == BB.TYPE_BBRGB24 then
        bpp = 3
    else
        return bb, KaleidoManga.getBBByteSize(bb)
    end

    local bb_new = (type(bb) == "table") and bb.new or nil
    local new_bb_fn = BB.new or (bb_new and function(nw, nh, fmt) return bb_new(nw, nh, fmt) end)
    if not new_bb_fn then
        return bb, KaleidoManga.getBBByteSize(bb)
    end

    local new_bb = new_bb_fn(w, h, BB.TYPE_BB8)
    if not new_bb then
        return bb, KaleidoManga.getBBByteSize(bb)
    end

    local src_stride = tonumber(bb.stride) or (w * bpp)
    local dst_stride = tonumber(new_bb.stride) or w
    local r_off = is_bgr and 2 or 0
    local g_off = 1
    local b_off = is_bgr and 0 or 2

    if type(bb.data) == "cdata" and type(new_bb.data) == "cdata" then
        local src = ffi.cast("const uint8_t*", bb.data)
        local dst = ffi.cast("uint8_t*", new_bb.data)

        for y = 0, h - 1 do
            local srow = y * src_stride
            local drow = y * dst_stride
            for x = 0, w - 1 do
                local idx = srow + x * bpp
                local r = src[idx + r_off]
                local g = src[idx + g_off]
                local b = src[idx + b_off]
                dst[drow + x] = rshift(77 * r + 150 * g + 29 * b + 128, 8)
            end
        end
    elseif type(bb.data) == "table" and type(new_bb.data) == "table" then
        local src = bb.data
        local dst = new_bb.data
        local sbase = (src[0] ~= nil) and 0 or 1
        local dbase = (dst[0] ~= nil) and 0 or 1

        for y = 0, h - 1 do
            local srow = sbase + y * src_stride
            local drow = dbase + y * dst_stride
            for x = 0, w - 1 do
                local idx = srow + x * bpp
                local r = src[idx + r_off] or 0
                local g = src[idx + g_off] or 0
                local b = src[idx + b_off] or 0
                dst[drow + x] = rshift(77 * r + 150 * g + 29 * b + 128, 8)
            end
        end
    else
        -- Cannot copy pixel buffers; release new_bb and keep original safely
        local free_new = getOptionalField(new_bb, "free")
        if type(free_new) == "function" then free_new(new_bb) end
        return bb, KaleidoManga.getBBByteSize(bb)
    end

    if derainbow_strength and derainbow_strength > 0 then
        KaleidoManga.derainbowBB8InPlace(new_bb, derainbow_strength)
    end

    local free_old = getOptionalField(bb, "free")
    if type(free_old) == "function" then
        free_old(bb)
    end

    return new_bb, dst_stride * h
end

--- Apply saturation boost on color pages.
-- Uses bb:adjustSaturation(factor) when available, otherwise falls back to an
-- in-place LuaJIT FFI saturation pass on RGB32/RGB24 buffers.
-- @tparam BlitBuffer bb
-- @tparam number factor saturation multiplier (default 1.28)
-- @tparam boolean|nil is_bgr true for BGR byte order
-- @treturn BlitBuffer bb
-- @treturn boolean applied
function KaleidoManga.boostColorSaturation(bb, factor, is_bgr)
    if not bb then
        return bb, false
    end
    factor = tonumber(factor) or KaleidoManga.DEFAULT_SATURATION_BOOST
    if abs(factor - 1.0) < 0.005 then
        return bb, false
    end

    local adjust_sat = getOptionalField(bb, "adjustSaturation")
    if type(adjust_sat) == "function" then
        adjust_sat(bb, factor)
        return bb, true
    end

    local BB = getBlitbuffer()
    local bb_type = getBBType(bb, BB)
    local bpp
    if bb_type == BB.TYPE_BBRGB32 then
        bpp = 4
    elseif bb_type == BB.TYPE_BBRGB24 then
        bpp = 3
    else
        return bb, false
    end

    local w = tonumber(bb.w) or 0
    local h = tonumber(bb.h) or 0
    local stride = tonumber(bb.stride) or (w * bpp)
    if w <= 0 or h <= 0 or stride < w * bpp then
        return bb, false
    end

    local r_off = is_bgr and 2 or 0
    local g_off = 1
    local b_off = is_bgr and 0 or 2
    local f256 = floor(factor * 256 + 0.5)

    if type(bb.data) == "cdata" then
        local ptr = ffi.cast("uint8_t*", bb.data)
        for y = 0, h - 1 do
            local row = y * stride
            for x = 0, w - 1 do
                local idx = row + x * bpp
                local r = ptr[idx + r_off]
                local g = ptr[idx + g_off]
                local b = ptr[idx + b_off]
                if r ~= g or g ~= b then
                    local luma = rshift(77 * r + 150 * g + 29 * b + 128, 8)
                    local nr = luma + arshift((r - luma) * f256, 8)
                    local ng = luma + arshift((g - luma) * f256, 8)
                    local nb = luma + arshift((b - luma) * f256, 8)
                    if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                    if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                    if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                    ptr[idx + r_off] = nr
                    ptr[idx + g_off] = ng
                    ptr[idx + b_off] = nb
                end
            end
        end
        return bb, true
    elseif type(bb.data) == "table" then
        local data = bb.data
        local base = (data[0] ~= nil) and 0 or 1
        for y = 0, h - 1 do
            local row = base + y * stride
            for x = 0, w - 1 do
                local idx = row + x * bpp
                local r = data[idx + r_off] or 0
                local g = data[idx + g_off] or 0
                local b = data[idx + b_off] or 0
                if r ~= g or g ~= b then
                    local luma = rshift(77 * r + 150 * g + 29 * b + 128, 8)
                    local nr = floor(luma + (r - luma) * factor + 0.5)
                    local ng = floor(luma + (g - luma) * factor + 0.5)
                    local nb = floor(luma + (b - luma) * factor + 0.5)
                    data[idx + r_off] = max(0, min(255, nr))
                    data[idx + g_off] = max(0, min(255, ng))
                    data[idx + b_off] = max(0, min(255, nb))
                end
            end
        end
        return bb, true
    end

    return bb, false
end

--- Pure deterministic ghost-busting decision function for Kaleido 3 hybrid refreshes.
-- @tparam table|nil prev_meta analysis metadata of the previous page
-- @tparam table|nil curr_meta analysis metadata of the current page
-- @tparam table|nil opts optional thresholds
-- @treturn boolean should_flash
-- @treturn string|nil reason ("color_enter", "color_exit", "dark_exit", or nil)
function KaleidoManga.shouldForceFullRefresh(prev_meta, curr_meta, opts)
    if not curr_meta then
        return false, nil
    end

    opts = opts or {}
    local dark_prev_thresh = opts.dark_exit_prev_threshold or KaleidoManga.DEFAULT_DARK_EXIT_PREV
    local dark_curr_thresh = opts.dark_exit_curr_threshold or KaleidoManga.DEFAULT_DARK_EXIT_CURR

    if curr_meta.is_colored then
        if not prev_meta or not prev_meta.is_colored then
            return true, "color_enter"
        end
        -- Consecutive color pages: leave it to the regular full_refresh_count
        return false, nil
    end

    if prev_meta and prev_meta.is_colored then
        return true, "color_exit"
    end

    if prev_meta
            and (prev_meta.dark_ratio or 0) >= dark_prev_thresh
            and (curr_meta.dark_ratio or 0) <= dark_curr_thresh then
        return true, "dark_exit"
    end

    return false, nil
end

--- Pure wide-page spread detector independent of current screen orientation.
-- @tparam number page_w
-- @tparam number page_h
-- @tparam number|nil threshold aspect ratio threshold (default 1.15)
-- @treturn boolean
function KaleidoManga.isWideSpreadPage(page_w, page_h, threshold)
    if not page_w or not page_h then
        return false
    end
    if page_w <= 0 or page_h <= 0 then
        return false
    end
    return page_w > page_h * (threshold or KaleidoManga.DEFAULT_SPREAD_THRESHOLD)
end

--- Pure tall vertical webtoon strip detector (height / width >= ratio_threshold).
-- @tparam number page_w
-- @tparam number page_h
-- @tparam number|nil ratio_threshold aspect ratio threshold (default 2.1)
-- @treturn boolean
function KaleidoManga.isWebtoonPage(page_w, page_h, ratio_threshold)
    if not page_w or not page_h then
        return false
    end
    if page_w <= 0 or page_h <= 0 then
        return false
    end
    return page_h >= page_w * (ratio_threshold or KaleidoManga.DEFAULT_WEBTOON_RATIO)
end

--- Detect whether a document is predominantly tall vertical webtoon strips.
-- Accepts an array of { w = number, h = number } page dimension tables.
-- @tparam table|nil page_dims_list
-- @tparam table|nil opts { ratio_threshold, min_page_ratio, min_valid_pages }
-- @treturn boolean should_enable
-- @treturn table stats { valid_pages, webtoon_pages, ratio }
function KaleidoManga.shouldAutoEnableWebtoon(page_dims_list, opts)
    opts = opts or {}
    local ratio_thresh = opts.ratio_threshold or KaleidoManga.DEFAULT_WEBTOON_RATIO
    local min_page_ratio = opts.min_page_ratio or KaleidoManga.DEFAULT_WEBTOON_MIN_PAGE_RATIO
    local min_valid_pages = opts.min_valid_pages or 1

    if type(page_dims_list) ~= "table" then
        return false, { valid_pages = 0, webtoon_pages = 0, ratio = 0.0 }
    end

    local valid_pages = 0
    local webtoon_pages = 0
    for i = 1, #page_dims_list do
        local dim = page_dims_list[i]
        if type(dim) == "table" and dim.w and dim.h and dim.w > 0 and dim.h > 0 then
            valid_pages = valid_pages + 1
            if KaleidoManga.isWebtoonPage(dim.w, dim.h, ratio_thresh) then
                webtoon_pages = webtoon_pages + 1
            end
        end
    end

    if valid_pages < min_valid_pages then
        return false, { valid_pages = valid_pages, webtoon_pages = webtoon_pages, ratio = 0.0 }
    end

    local ratio = webtoon_pages / valid_pages
    return ratio >= min_page_ratio, {
        valid_pages = valid_pages,
        webtoon_pages = webtoon_pages,
        ratio = ratio,
    }
end

--- Pure double-page spread detector (portrait screen + landscape wide page).
-- @tparam number page_w
-- @tparam number page_h
-- @tparam number screen_w
-- @tparam number screen_h
-- @tparam number|nil threshold aspect ratio threshold (default 1.15)
-- @treturn boolean
function KaleidoManga.isDoubleSpread(page_w, page_h, screen_w, screen_h, threshold)
    if not screen_w or not screen_h or screen_w <= 0 or screen_h <= 0 then
        return false
    end
    return (screen_h > screen_w) and KaleidoManga.isWideSpreadPage(page_w, page_h, threshold)
end

--- Compute the zoom of a split double-page spread.
-- Fits the full height, unless that would make the page wider than two screens:
-- the two halves would then no longer meet, and the center of the spread would never be shown.
-- @tparam number page_w
-- @tparam number page_h
-- @tparam number view_w
-- @tparam number view_h
-- @treturn number zoom
function KaleidoManga.getSpreadSplitZoom(page_w, page_h, view_w, view_h)
    return min(view_h / page_h, 2 * view_w / page_w)
end

--- Format concise spread half indicator badge for RTL or LTR reading order.
-- RTL: half 1 -> "1/2 ◀", half 2 -> "2/2 ▶"
-- LTR: half 1 -> "1/2 ▶", half 2 -> "2/2 ◀"
-- @tparam number half 1 or 2
-- @tparam boolean is_rtl
-- @treturn string
function KaleidoManga.formatSpreadIndicator(half, is_rtl)
    half = (half == 2) and 2 or 1
    if is_rtl then
        return half == 1 and "1/2 ◀" or "2/2 ▶"
    else
        return half == 1 and "1/2 ▶" or "2/2 ◀"
    end
end

--- Compute horizontal viewport origin for the active half of a split double-page spread.
-- In RTL: half 1 = right half, half 2 = left half.
-- In LTR: half 1 = left half, half 2 = right half.
-- @tparam number page_x
-- @tparam number page_w
-- @tparam number view_w
-- @tparam number half 1 or 2
-- @tparam boolean is_rtl
-- @treturn number x
function KaleidoManga.getSpreadHalfOffsetX(page_x, page_w, view_w, half, is_rtl)
    local max_x = page_x + max(0, page_w - view_w)
    local show_right
    if is_rtl then
        show_right = (half ~= 2)
    else
        show_right = (half == 2)
    end
    return show_right and max_x or page_x
end

--- Pure RTL/LTR-agnostic virtual spread navigation step function.
-- Handles advancing/stepping across mixed single pages and 2-half double spreads.
-- @tparam number curr_page current 1-based page number
-- @tparam number curr_half current virtual half (1 or 2)
-- @tparam number diff +1 (forward) or -1 (backward)
-- @tparam number num_pages total pages in document
-- @tparam function is_spread_fn function(pageno) -> boolean
-- @treturn table { page, half, turned_page, end_of_book, start_of_book }
function KaleidoManga.stepSpreadNavigation(curr_page, curr_half, diff, num_pages, is_spread_fn)
    curr_half = (curr_half == 2) and 2 or 1
    local curr_is_spread = is_spread_fn and is_spread_fn(curr_page) or false

    if diff > 0 then
        if diff == 1 and curr_is_spread and curr_half == 1 then
            return {
                page = curr_page,
                half = 2,
                turned_page = false,
                end_of_book = false,
                start_of_book = false,
            }
        end
        local next_page = curr_page + diff
        if next_page > num_pages then
            return {
                page = curr_page,
                half = curr_half,
                turned_page = false,
                end_of_book = true,
                start_of_book = false,
            }
        end
        return {
            page = next_page,
            half = 1,
            turned_page = true,
            end_of_book = false,
            start_of_book = false,
        }
    elseif diff < 0 then
        if diff == -1 and curr_is_spread and curr_half == 2 then
            return {
                page = curr_page,
                half = 1,
                turned_page = false,
                end_of_book = false,
                start_of_book = false,
            }
        end
        local prev_page = curr_page + diff
        if prev_page < 1 then
            return {
                page = curr_page,
                half = curr_half,
                turned_page = false,
                end_of_book = false,
                start_of_book = true,
            }
        end
        local prev_is_spread = is_spread_fn and is_spread_fn(prev_page) or false
        return {
            page = prev_page,
            half = (diff == -1 and prev_is_spread) and 2 or 1,
            turned_page = true,
            end_of_book = false,
            start_of_book = false,
        }
    end

    return {
        page = curr_page,
        half = curr_half,
        turned_page = false,
        end_of_book = false,
        start_of_book = false,
    }
end

--------------------------------------------------------------------------------
-- Fast FFI Smart Margin Auto-Crop (detectContentBBox)
--------------------------------------------------------------------------------

local function buildFullBBox(w, h, reason)
    w = max(0, tonumber(w) or 0)
    h = max(0, tonumber(h) or 0)
    return {
        x0 = 0,
        y0 = 0,
        x1 = w,
        y1 = h,
        w = w,
        h = h,
        orig_w = w,
        orig_h = h,
        cropped = false,
        margin_type = "none",
        reason = reason,
    }
end

--- Classify whether a single row/column sample sequence is a uniform white or black margin.
-- Returns reference luma and margin kind ("white"|"black"), or nil if not uniform margin.
local function classifyMarginEdge(white_cnt, white_sum, black_cnt, black_sum, total, allow_dark)
    if total <= 0 then
        return nil, nil
    end
    local min_uniform = total - floor(total * 0.02)
    if white_cnt >= min_uniform and white_cnt > 0 then
        return floor(white_sum / white_cnt + 0.5), "white"
    end
    if allow_dark and black_cnt >= min_uniform and black_cnt > 0 then
        return floor(black_sum / black_cnt + 0.5), "black"
    end
    return nil, nil
end

--- Ultra-fast LuaJIT FFI border scanner for manga scans (<2ms at 1072x1448).
-- Detects uniform white or black margins while enforcing safety padding and
-- minimum content ratio guards so minimalist/splash/full-bleed pages are never over-cropped.
-- @tparam BlitBuffer bb TYPE_BB8, TYPE_BBRGB24, or TYPE_BBRGB32 buffer
-- @tparam table|nil opts optional tuning table
-- @treturn table { x0, y0, x1, y1, w, h, orig_w, orig_h, cropped, margin_type, reason }
function KaleidoManga.detectContentBBox(bb, opts)
    if not bb then
        return buildFullBBox(0, 0, "invalid_bb")
    end

    local w = tonumber(bb.w) or 0
    local h = tonumber(bb.h) or 0
    if w < 16 or h < 16 then
        return buildFullBBox(w, h, "invalid_bb")
    end

    opts = opts or {}
    local step = opts.step or KaleidoManga.DEFAULT_CROP_STEP
    if step < 1 then step = 1 end
    local tol = opts.tolerance or KaleidoManga.DEFAULT_CROP_TOLERANCE
    local noise_ratio = opts.noise_ratio or KaleidoManga.DEFAULT_CROP_NOISE_RATIO
    local padding = opts.padding
    if padding == nil then
        padding = max(KaleidoManga.DEFAULT_CROP_PADDING, floor(min(w, h) * 0.005))
    end
    local min_content_ratio = opts.min_content_ratio or KaleidoManga.DEFAULT_CROP_MIN_CONTENT_RATIO
    local min_margin_ratio = opts.min_margin_ratio or KaleidoManga.DEFAULT_CROP_MIN_MARGIN_RATIO
    local max_side_ratio = opts.max_side_ratio or KaleidoManga.DEFAULT_CROP_MAX_SIDE_RATIO
    local white_min = opts.white_margin_min or KaleidoManga.DEFAULT_CROP_WHITE_MIN
    local black_max = opts.black_margin_max or KaleidoManga.DEFAULT_CROP_BLACK_MAX
    local allow_dark = opts.allow_dark_margin ~= false
    local is_bgr = opts.is_bgr == true

    local BB = getBlitbuffer()
    local bb_type = getBBType(bb, BB, BB.TYPE_BB8)
    local is_bb8 = (bb_type == BB.TYPE_BB8)
    local bpp
    if is_bb8 then
        bpp = 1
    elseif bb_type == BB.TYPE_BBRGB32 then
        bpp = 4
    elseif bb_type == BB.TYPE_BBRGB24 then
        bpp = 3
    else
        return buildFullBBox(w, h, "unsupported_format")
    end

    local stride = tonumber(bb.stride) or (w * bpp)
    if stride < w * bpp then
        return buildFullBBox(w, h, "invalid_bb")
    end

    local r_off = is_bgr and 2 or 0
    local g_off = 1
    local b_off = is_bgr and 0 or 2

    local row_samples = floor((w - 1) / step) + 1
    local row_max_noise = (noise_ratio > 0) and max(1, floor(row_samples * noise_ratio)) or 0

    local top = 0
    local bottom = h - 1
    local left = 0
    local right = w - 1
    local top_kind, bottom_kind, left_kind, right_kind

    if type(bb.data) == "cdata" then
        local ptr = ffi.cast("const uint8_t*", bb.data)

        if is_bb8 then
            -- Probe top edge (y = 0)
            local wc, ws, bc, bs = 0, 0, 0, 0
            for x = 0, w - 1, step do
                local v = ptr[x]
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local top_ref
            top_ref, top_kind = classifyMarginEdge(wc, ws, bc, bs, row_samples, allow_dark)
            if top_ref then
                local y = 0
                while y < h do
                    local row = y * stride
                    local bad = 0
                    for x = 0, w - 1, step do
                        local d = ptr[row + x] - top_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > row_max_noise then break end
                        end
                    end
                    if bad > row_max_noise then break end
                    y = y + 1
                end
                top = y
            end
            if top >= h then
                return buildFullBBox(w, h, "min_content_guard")
            end

            -- Probe bottom edge (y = h - 1)
            wc, ws, bc, bs = 0, 0, 0, 0
            local last_row = (h - 1) * stride
            for x = 0, w - 1, step do
                local v = ptr[last_row + x]
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local bot_ref
            bot_ref, bottom_kind = classifyMarginEdge(wc, ws, bc, bs, row_samples, allow_dark)
            if bot_ref then
                local y = h - 1
                while y >= top do
                    local row = y * stride
                    local bad = 0
                    for x = 0, w - 1, step do
                        local d = ptr[row + x] - bot_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > row_max_noise then break end
                        end
                    end
                    if bad > row_max_noise then break end
                    y = y - 1
                end
                bottom = y
            end
            if bottom < top then
                return buildFullBBox(w, h, "min_content_guard")
            end

            local col_samples = floor((bottom - top) / step) + 1
            local col_max_noise = (noise_ratio > 0) and max(1, floor(col_samples * noise_ratio)) or 0

            -- Probe left edge (x = 0, within [top..bottom])
            wc, ws, bc, bs = 0, 0, 0, 0
            for y = top, bottom, step do
                local v = ptr[y * stride]
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local left_ref
            left_ref, left_kind = classifyMarginEdge(wc, ws, bc, bs, col_samples, allow_dark)
            if left_ref then
                local x = 0
                while x < w do
                    local bad = 0
                    for y = top, bottom, step do
                        local d = ptr[y * stride + x] - left_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > col_max_noise then break end
                        end
                    end
                    if bad > col_max_noise then break end
                    x = x + 1
                end
                left = x
            end
            if left >= w then
                return buildFullBBox(w, h, "min_content_guard")
            end

            -- Probe right edge (x = w - 1, within [top..bottom])
            wc, ws, bc, bs = 0, 0, 0, 0
            for y = top, bottom, step do
                local v = ptr[y * stride + (w - 1)]
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local right_ref
            right_ref, right_kind = classifyMarginEdge(wc, ws, bc, bs, col_samples, allow_dark)
            if right_ref then
                local x = w - 1
                while x >= left do
                    local bad = 0
                    for y = top, bottom, step do
                        local d = ptr[y * stride + x] - right_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > col_max_noise then break end
                        end
                    end
                    if bad > col_max_noise then break end
                    x = x - 1
                end
                right = x
            end
        else
            -- RGB32 (bpp=4) or RGB24 (bpp=3)
            -- Probe top edge (y = 0)
            local wc, ws, bc, bs = 0, 0, 0, 0
            for x = 0, w - 1, step do
                local idx = x * bpp
                local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local top_ref
            top_ref, top_kind = classifyMarginEdge(wc, ws, bc, bs, row_samples, allow_dark)
            if top_ref then
                local y = 0
                while y < h do
                    local row = y * stride
                    local bad = 0
                    for x = 0, w - 1, step do
                        local idx = row + x * bpp
                        local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                        local d = v - top_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > row_max_noise then break end
                        end
                    end
                    if bad > row_max_noise then break end
                    y = y + 1
                end
                top = y
            end
            if top >= h then
                return buildFullBBox(w, h, "min_content_guard")
            end

            -- Probe bottom edge (y = h - 1)
            wc, ws, bc, bs = 0, 0, 0, 0
            local last_row = (h - 1) * stride
            for x = 0, w - 1, step do
                local idx = last_row + x * bpp
                local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local bot_ref
            bot_ref, bottom_kind = classifyMarginEdge(wc, ws, bc, bs, row_samples, allow_dark)
            if bot_ref then
                local y = h - 1
                while y >= top do
                    local row = y * stride
                    local bad = 0
                    for x = 0, w - 1, step do
                        local idx = row + x * bpp
                        local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                        local d = v - bot_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > row_max_noise then break end
                        end
                    end
                    if bad > row_max_noise then break end
                    y = y - 1
                end
                bottom = y
            end
            if bottom < top then
                return buildFullBBox(w, h, "min_content_guard")
            end

            local col_samples = floor((bottom - top) / step) + 1
            local col_max_noise = (noise_ratio > 0) and max(1, floor(col_samples * noise_ratio)) or 0

            -- Probe left edge (x = 0)
            wc, ws, bc, bs = 0, 0, 0, 0
            for y = top, bottom, step do
                local idx = y * stride
                local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local left_ref
            left_ref, left_kind = classifyMarginEdge(wc, ws, bc, bs, col_samples, allow_dark)
            if left_ref then
                local x = 0
                while x < w do
                    local xoff = x * bpp
                    local bad = 0
                    for y = top, bottom, step do
                        local idx = y * stride + xoff
                        local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                        local d = v - left_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > col_max_noise then break end
                        end
                    end
                    if bad > col_max_noise then break end
                    x = x + 1
                end
                left = x
            end
            if left >= w then
                return buildFullBBox(w, h, "min_content_guard")
            end

            -- Probe right edge (x = w - 1)
            wc, ws, bc, bs = 0, 0, 0, 0
            local rxoff = (w - 1) * bpp
            for y = top, bottom, step do
                local idx = y * stride + rxoff
                local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                if v >= white_min then wc = wc + 1; ws = ws + v
                elseif v <= black_max then bc = bc + 1; bs = bs + v end
            end
            local right_ref
            right_ref, right_kind = classifyMarginEdge(wc, ws, bc, bs, col_samples, allow_dark)
            if right_ref then
                local x = w - 1
                while x >= left do
                    local xoff = x * bpp
                    local bad = 0
                    for y = top, bottom, step do
                        local idx = y * stride + xoff
                        local v = rshift(77 * ptr[idx + r_off] + 150 * ptr[idx + g_off] + 29 * ptr[idx + b_off] + 128, 8)
                        local d = v - right_ref
                        if d < 0 then d = -d end
                        if d > tol then
                            bad = bad + 1
                            if bad > col_max_noise then break end
                        end
                    end
                    if bad > col_max_noise then break end
                    x = x - 1
                end
                right = x
            end
        end
    elseif type(bb.data) == "table" then
        local data = bb.data
        local base = (data[0] ~= nil) and 0 or 1
        local function sampleLuma(x, y)
            if is_bb8 then
                return data[base + y * stride + x] or 0
            else
                local idx = base + y * stride + x * bpp
                local r = data[idx + r_off] or 0
                local g = data[idx + g_off] or 0
                local b = data[idx + b_off] or 0
                return rshift(77 * r + 150 * g + 29 * b + 128, 8)
            end
        end

        -- Top
        local wc, ws, bc, bs = 0, 0, 0, 0
        for x = 0, w - 1, step do
            local v = sampleLuma(x, 0)
            if v >= white_min then wc = wc + 1; ws = ws + v
            elseif v <= black_max then bc = bc + 1; bs = bs + v end
        end
        local top_ref
        top_ref, top_kind = classifyMarginEdge(wc, ws, bc, bs, row_samples, allow_dark)
        if top_ref then
            local y = 0
            while y < h do
                local bad = 0
                for x = 0, w - 1, step do
                    if abs(sampleLuma(x, y) - top_ref) > tol then
                        bad = bad + 1
                        if bad > row_max_noise then break end
                    end
                end
                if bad > row_max_noise then break end
                y = y + 1
            end
            top = y
        end
        if top >= h then
            return buildFullBBox(w, h, "min_content_guard")
        end

        -- Bottom
        wc, ws, bc, bs = 0, 0, 0, 0
        for x = 0, w - 1, step do
            local v = sampleLuma(x, h - 1)
            if v >= white_min then wc = wc + 1; ws = ws + v
            elseif v <= black_max then bc = bc + 1; bs = bs + v end
        end
        local bot_ref
        bot_ref, bottom_kind = classifyMarginEdge(wc, ws, bc, bs, row_samples, allow_dark)
        if bot_ref then
            local y = h - 1
            while y >= top do
                local bad = 0
                for x = 0, w - 1, step do
                    if abs(sampleLuma(x, y) - bot_ref) > tol then
                        bad = bad + 1
                        if bad > row_max_noise then break end
                    end
                end
                if bad > row_max_noise then break end
                y = y - 1
            end
            bottom = y
        end
        if bottom < top then
            return buildFullBBox(w, h, "min_content_guard")
        end

        local col_samples = floor((bottom - top) / step) + 1
        local col_max_noise = (noise_ratio > 0) and max(1, floor(col_samples * noise_ratio)) or 0

        -- Left
        wc, ws, bc, bs = 0, 0, 0, 0
        for y = top, bottom, step do
            local v = sampleLuma(0, y)
            if v >= white_min then wc = wc + 1; ws = ws + v
            elseif v <= black_max then bc = bc + 1; bs = bs + v end
        end
        local left_ref
        left_ref, left_kind = classifyMarginEdge(wc, ws, bc, bs, col_samples, allow_dark)
        if left_ref then
            local x = 0
            while x < w do
                local bad = 0
                for y = top, bottom, step do
                    if abs(sampleLuma(x, y) - left_ref) > tol then
                        bad = bad + 1
                        if bad > col_max_noise then break end
                    end
                end
                if bad > col_max_noise then break end
                x = x + 1
            end
            left = x
        end
        if left >= w then
            return buildFullBBox(w, h, "min_content_guard")
        end

        -- Right
        wc, ws, bc, bs = 0, 0, 0, 0
        for y = top, bottom, step do
            local v = sampleLuma(w - 1, y)
            if v >= white_min then wc = wc + 1; ws = ws + v
            elseif v <= black_max then bc = bc + 1; bs = bs + v end
        end
        local right_ref
        right_ref, right_kind = classifyMarginEdge(wc, ws, bc, bs, col_samples, allow_dark)
        if right_ref then
            local x = w - 1
            while x >= left do
                local bad = 0
                for y = top, bottom, step do
                    if abs(sampleLuma(x, y) - right_ref) > tol then
                        bad = bad + 1
                        if bad > col_max_noise then break end
                    end
                end
                if bad > col_max_noise then break end
                x = x - 1
            end
            right = x
        end
    else
        return buildFullBBox(w, h, "invalid_bb")
    end

    if right < left or bottom < top then
        return buildFullBBox(w, h, "min_content_guard")
    end

    -- Apply safety padding (clamped within image bounds)
    local x0 = max(0, left - padding)
    local y0 = max(0, top - padding)
    local x1 = min(w, right + 1 + padding)
    local y1 = min(h, bottom + 1 + padding)

    local crop_w = x1 - x0
    local crop_h = y1 - y0

    -- Guard 1: never over-crop minimalist / splash / blank pages
    if crop_w < w * min_content_ratio or crop_h < h * min_content_ratio then
        return buildFullBBox(w, h, "min_content_guard")
    end

    -- Guard 2: reject extreme single-side trims (e.g. half-blank chapter title or sky bleed)
    if (x0 / w) > max_side_ratio or ((w - x1) / w) > max_side_ratio
            or (y0 / h) > max_side_ratio or ((h - y1) / h) > max_side_ratio then
        return buildFullBBox(w, h, "min_content_guard")
    end

    -- Guard 3: skip trivial crops below meaningful margin threshold
    local trimmed_w_ratio = (w - crop_w) / w
    local trimmed_h_ratio = (h - crop_h) / h
    if trimmed_w_ratio < min_margin_ratio and trimmed_h_ratio < min_margin_ratio then
        return buildFullBBox(w, h, (x0 == 0 and y0 == 0 and x1 == w and y1 == h) and "full_bleed" or "min_margin_guard")
    end

    -- Determine margin type summary
    local has_white, has_black = false, false
    if top > 0 then
        if top_kind == "white" then has_white = true elseif top_kind == "black" then has_black = true end
    end
    if bottom < h - 1 then
        if bottom_kind == "white" then has_white = true elseif bottom_kind == "black" then has_black = true end
    end
    if left > 0 then
        if left_kind == "white" then has_white = true elseif left_kind == "black" then has_black = true end
    end
    if right < w - 1 then
        if right_kind == "white" then has_white = true elseif right_kind == "black" then has_black = true end
    end
    local margin_type = "none"
    if has_white and has_black then
        margin_type = "mixed"
    elseif has_white then
        margin_type = "white"
    elseif has_black then
        margin_type = "black"
    end

    return {
        x0 = x0,
        y0 = y0,
        x1 = x1,
        y1 = y1,
        w = crop_w,
        h = crop_h,
        orig_w = w,
        orig_h = h,
        cropped = true,
        margin_type = margin_type,
        reason = nil,
    }
end

--------------------------------------------------------------------------------
-- Adaptive Manga Black-Level & White-Point LUT Contrast (enhanceMangaContrastBB8)
--------------------------------------------------------------------------------

local contrast_lut_cache = {}

local function buildContrastLUT(black_pt, white_pt, gamma)
    black_pt = max(0, min(254, floor(tonumber(black_pt) or 0)))
    white_pt = max(black_pt + 1, min(255, floor(tonumber(white_pt) or 255)))
    gamma = tonumber(gamma) or 1.0
    if gamma <= 0.05 then gamma = 0.05 end

    local lut = ffi.new("uint8_t[256]")
    local span = white_pt - black_pt
    for v = 0, 255 do
        if v <= black_pt then
            lut[v] = 0
        elseif v >= white_pt then
            lut[v] = 255
        else
            local t = (v - black_pt) / span
            local mapped = floor((t ^ gamma) * 255 + 0.5)
            if mapped < 0 then
                mapped = 0
            elseif mapped > 255 then
                mapped = 255
            end
            lut[v] = mapped
        end
    end
    return lut
end

--- Return cached 256-entry FFI uint8_t LUT for a named contrast preset or custom spec.
-- @tparam string|table|nil preset "off"|"subtle"|"crisp"|"deep_ink" or { black_pt, white_pt, gamma }
-- @treturn cdata|nil uint8_t[256] LUT (nil when preset is "off" / identity)
function KaleidoManga.getContrastLUT(preset)
    if preset == nil then
        preset = KaleidoManga.DEFAULT_CONTRAST_PRESET
    end
    if type(preset) == "string" then
        if preset == "off" then
            return nil
        end
        local cached = contrast_lut_cache[preset]
        if cached then
            return cached
        end
        local spec = KaleidoManga.CONTRAST_PRESETS[preset]
        if not spec then
            return nil
        end
        if spec.black_pt == 0 and spec.white_pt == 255 and abs((spec.gamma or 1.0) - 1.0) < 0.001 then
            return nil
        end
        local lut = buildContrastLUT(spec.black_pt, spec.white_pt, spec.gamma)
        contrast_lut_cache[preset] = lut
        return lut
    elseif type(preset) == "table" then
        local bp = preset.black_pt or 0
        local wp = preset.white_pt or 255
        local gm = preset.gamma or 1.0
        if bp <= 0 and wp >= 255 and abs(gm - 1.0) < 0.001 then
            return nil
        end
        return buildContrastLUT(bp, wp, gm)
    end
    return nil
end

--- O(1)-per-pixel 256-entry LUT contrast pass on compacted B&W TYPE_BB8 manga tiles.
-- Pushes washed-out paper backgrounds (>= white_pt) to pure 255 white and deepens
-- faded gray ink (<= black_pt) to jet-black 0 while enhancing mid-gray separation.
-- @tparam BlitBuffer bb TYPE_BB8 buffer
-- @tparam string|table|nil preset "off"|"subtle"|"crisp" (default)|"deep_ink" or custom table
-- @treturn BlitBuffer bb
-- @treturn boolean applied
function KaleidoManga.enhanceMangaContrastBB8(bb, preset)
    if not bb then
        return bb, false
    end
    local lut = KaleidoManga.getContrastLUT(preset)
    if not lut then
        return bb, false
    end

    local BB = getBlitbuffer()
    local bb_type = getBBType(bb, BB, BB.TYPE_BB8)
    if bb_type ~= BB.TYPE_BB8 then
        return bb, false
    end

    local w = tonumber(bb.w) or 0
    local h = tonumber(bb.h) or 0
    if w <= 0 or h <= 0 then
        return bb, false
    end

    local stride = tonumber(bb.stride) or w
    if stride < w then
        return bb, false
    end

    if type(bb.data) == "cdata" then
        local ptr = ffi.cast("uint8_t*", bb.data)
        if stride == w then
            local n = w * h
            for i = 0, n - 1 do
                ptr[i] = lut[ptr[i]]
            end
        else
            for y = 0, h - 1 do
                local row = y * stride
                for x = 0, w - 1 do
                    ptr[row + x] = lut[ptr[row + x]]
                end
            end
        end
        return bb, true
    elseif type(bb.data) == "table" then
        local data = bb.data
        local base = (data[0] ~= nil) and 0 or 1
        for y = 0, h - 1 do
            local row = base + y * stride
            for x = 0, w - 1 do
                local idx = row + x
                local v = data[idx] or 0
                if v < 0 then v = 0 elseif v > 255 then v = 255 end
                data[idx] = lut[v]
            end
        end
        return bb, true
    end

    return bb, false
end

return KaleidoManga
