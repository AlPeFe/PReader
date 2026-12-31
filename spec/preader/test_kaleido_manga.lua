#!/usr/bin/env luajit
--[[--
Standalone LuaJIT test suite for PReader's Kobo Clara Colour (Kaleido 3) Manga Engine.
Run with: luajit PReader/spec/preader/test_kaleido_manga.lua
--]]

local ffi = require("ffi")

-- Resolve PReader root relative to this script or CWD
local script_path = debug.getinfo(1, "S").source:sub(2)
local preader_root = script_path:match("^(.*)/spec/preader/test_kaleido_manga%.lua$")
if not preader_root or preader_root == "" then
    preader_root = "PReader"
end

package.path = preader_root .. "/frontend/?.lua;" .. package.path

-- Minimal BlitBuffer mock compatible with KOReader's ffi/blitbuffer API
local MockBB = {
    TYPE_BB4 = 0,
    TYPE_BB8 = 1,
    TYPE_BB8A = 2,
    TYPE_BBRGB16 = 3,
    TYPE_BBRGB24 = 4,
    TYPE_BBRGB32 = 5,
}
MockBB.__index = MockBB

function MockBB.new(w, h, fmt)
    fmt = fmt or MockBB.TYPE_BB8
    local bpp = 1
    if fmt == MockBB.TYPE_BBRGB32 then
        bpp = 4
    elseif fmt == MockBB.TYPE_BBRGB24 then
        bpp = 3
    elseif fmt == MockBB.TYPE_BBRGB16 or fmt == MockBB.TYPE_BB8A then
        bpp = 2
    end
    local stride = w * bpp
    local data = ffi.new("uint8_t[?]", stride * h)
    local self = setmetatable({
        w = w,
        h = h,
        fmt = fmt,
        bpp = bpp,
        stride = stride,
        data = data,
        freed = false,
    }, MockBB)
    return self
end

function MockBB:getType()
    return self.fmt
end

function MockBB:getSize()
    return self.stride * self.h
end

function MockBB:free()
    self.freed = true
end

function MockBB:setPixelRGB(x, y, r, g, b, is_bgr)
    local idx = y * self.stride + x * self.bpp
    if is_bgr then
        self.data[idx] = b
        self.data[idx + 1] = g
        self.data[idx + 2] = r
    else
        self.data[idx] = r
        self.data[idx + 1] = g
        self.data[idx + 2] = b
    end
    if self.bpp == 4 then
        self.data[idx + 3] = 255
    end
end

function MockBB:fillRGB(r, g, b, is_bgr)
    for y = 0, self.h - 1 do
        for x = 0, self.w - 1 do
            self:setPixelRGB(x, y, r, g, b, is_bgr)
        end
    end
end

function MockBB:getPixel8(x, y)
    return self.data[y * self.stride + x]
end

function MockBB:setPixel8(x, y, v)
    self.data[y * self.stride + x] = v
end

-- Register mock before requiring kaleido_manga
package.loaded["ffi/blitbuffer"] = MockBB

local KaleidoManga = require("ui/kaleido_manga")

-- Test runner helpers
local passed = 0
local failed = 0

local function assert_true(cond, msg)
    if not cond then
        error("ASSERTION FAILED: " .. tostring(msg), 2)
    end
end

local function assert_eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("ASSERTION FAILED (%s): expected %s, got %s",
            tostring(msg), tostring(expected), tostring(actual)), 2)
    end
end

local function run_test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        io.write(string.format("  [PASS] %s\n", name))
    else
        failed = failed + 1
        io.write(string.format("  [FAIL] %s: %s\n", name, tostring(err)))
    end
end

local function region_variance_bb8(bb, x0, y0, x1, y1)
    local sum, count = 0, 0
    for y = y0, y1 do
        for x = x0, x1 do
            sum = sum + bb:getPixel8(x, y)
            count = count + 1
        end
    end
    local mean = sum / count
    local vsum = 0
    for y = y0, y1 do
        for x = x0, x1 do
            local d = bb:getPixel8(x, y) - mean
            vsum = vsum + d * d
        end
    end
    return vsum / count, mean
end

print("Running PReader Kaleido 3 Manga Engine tests...")

--------------------------------------------------------------------------------
-- 1. analyzeBlitBuffer tests (RGBA, BGRA, BB8, pure-Lua table fallback)
--------------------------------------------------------------------------------
run_test("analyzeBlitBuffer: pure B&W line art (RGBA & BGRA)", function()
    for _, is_bgr in ipairs({ false, true }) do
        local bb = MockBB.new(120, 160, MockBB.TYPE_BBRGB32)
        bb:fillRGB(248, 248, 248, is_bgr)
        -- Draw crisp black vertical and horizontal ink panel borders
        for y = 10, 150 do
            for dx = 0, 2 do
                bb:setPixelRGB(20 + dx, y, 10, 10, 10, is_bgr)
                bb:setPixelRGB(98 + dx, y, 10, 10, 10, is_bgr)
            end
        end
        for x = 20, 100 do
            for dy = 0, 2 do
                bb:setPixelRGB(x, 10 + dy, 10, 10, 10, is_bgr)
                bb:setPixelRGB(x, 148 + dy, 10, 10, 10, is_bgr)
            end
        end

        local meta = KaleidoManga.analyzeBlitBuffer(bb, { is_bgr = is_bgr })
        assert_eq(meta.is_colored, false, "B&W line art must not be colored")
        assert_eq(meta.has_screentone, false, "B&W line art must not trigger screentone")
        assert_true(meta.dark_ratio < 0.2, "B&W line art should have low dark_ratio")
        assert_true(meta.avg_luma > 200, "B&W line art should have bright avg_luma")
    end
end)

run_test("analyzeBlitBuffer: noisy B&W scan ignores JPEG chroma noise", function()
    for _, is_bgr in ipairs({ false, true }) do
        local bb = MockBB.new(120, 160, MockBB.TYPE_BBRGB32)
        for y = 0, 159 do
            for x = 0, 119 do
                -- Subtle JPEG chroma artifacts (+/- 12) well below tolerance 22
                local base = ((x + y) % 5 == 0) and 230 or 240
                local r = base + ((x % 3) - 1) * 5
                local g = base
                local b = base - ((y % 3) - 1) * 5
                bb:setPixelRGB(x, y, r, g, b, is_bgr)
            end
        end
        -- Add 1 isolated colorful dust speck (< 0.08% threshold)
        bb:setPixelRGB(10, 10, 255, 0, 0, is_bgr)

        local meta = KaleidoManga.analyzeBlitBuffer(bb, { is_bgr = is_bgr })
        assert_eq(meta.is_colored, false, "Noisy B&W scan must stay B&W")
        assert_true(meta.color_ratio <= 0.0008, "color_ratio should be below threshold")
    end
end)

run_test("analyzeBlitBuffer: color cover/panel detected in RGBA & BGRA", function()
    for _, is_bgr in ipairs({ false, true }) do
        local bb = MockBB.new(120, 160, MockBB.TYPE_BBRGB32)
        bb:fillRGB(245, 245, 245, is_bgr)
        -- Paint a vivid red & cyan color panel (15% of page)
        for y = 20, 60 do
            for x = 20, 100 do
                if x < 60 then
                    bb:setPixelRGB(x, y, 220, 35, 45, is_bgr)
                else
                    bb:setPixelRGB(x, y, 20, 175, 230, is_bgr)
                end
            end
        end

        local meta = KaleidoManga.analyzeBlitBuffer(bb, { is_bgr = is_bgr })
        assert_eq(meta.is_colored, true, "Color panel must be detected as colored")
        assert_true(meta.color_ratio > 0.10, "color_ratio should reflect colored region")
    end
end)

run_test("analyzeBlitBuffer: dark black manga splash page detection", function()
    local bb = MockBB.new(120, 160, MockBB.TYPE_BBRGB32)
    bb:fillRGB(12, 12, 12, true)
    -- Small white speech bubble in the center
    for y = 60, 90 do
        for x = 40, 80 do
            bb:setPixelRGB(x, y, 245, 245, 245, true)
        end
    end

    local meta = KaleidoManga.analyzeBlitBuffer(bb, { is_bgr = true })
    assert_eq(meta.is_colored, false, "Dark B&W splash must not be colored")
    assert_true(meta.dark_ratio > 0.70, "Dark splash must have high dark_ratio")
    assert_true(meta.avg_luma < 80, "Dark splash must have low avg_luma")
end)

run_test("analyzeBlitBuffer: fine diagonal screentone detection (RGBA & BGRA)", function()
    for _, is_bgr in ipairs({ false, true }) do
        local bb = MockBB.new(120, 160, MockBB.TYPE_BBRGB32)
        bb:fillRGB(245, 245, 245, is_bgr)
        -- Fill central panel with fine 1x1 checkerboard screentone
        for y = 20, 120 do
            for x = 15, 105 do
                local v = ((x + y) % 2 == 0) and 235 or 45
                bb:setPixelRGB(x, y, v, v, v, is_bgr)
            end
        end

        local meta = KaleidoManga.analyzeBlitBuffer(bb, { is_bgr = is_bgr })
        assert_eq(meta.is_colored, false, "Screentone page is B&W")
        assert_eq(meta.has_screentone, true, "Screentone must be detected")
        assert_true(meta.screentone_ratio > 0.30, "screentone_ratio should reflect patterned region")
    end
end)

run_test("analyzeBlitBuffer: TYPE_BB8 and pure-Lua table fallback", function()
    local bb8 = MockBB.new(64, 64, MockBB.TYPE_BB8)
    for y = 0, 63 do
        for x = 0, 63 do
            bb8:setPixel8(x, y, ((x + y) % 2 == 0) and 240 or 30)
        end
    end
    local meta8 = KaleidoManga.analyzeBlitBuffer(bb8)
    assert_eq(meta8.is_colored, false, "BB8 cannot be colored")
    assert_eq(meta8.has_screentone, true, "BB8 screentone detected")

    -- Pure-Lua table fallback (non-cdata data)
    local w, h = 40, 40
    local tbl = {}
    for y = 0, h - 1 do
        for x = 0, w - 1 do
            local idx = (y * w + x) * 4 + 1
            if x < 20 and y < 20 then
                tbl[idx], tbl[idx + 1], tbl[idx + 2], tbl[idx + 3] = 250, 20, 20, 255
            else
                tbl[idx], tbl[idx + 1], tbl[idx + 2], tbl[idx + 3] = 240, 240, 240, 255
            end
        end
    end
    local lua_bb = { w = w, h = h, stride = w * 4, fmt = MockBB.TYPE_BBRGB32, data = tbl }
    local meta_lua = KaleidoManga.analyzeBlitBuffer(lua_bb, { is_bgr = false })
    assert_eq(meta_lua.is_colored, true, "Pure-Lua table fallback detects color")
    assert_true(meta_lua.color_ratio > 0.20, "Pure-Lua color ratio accurate")
end)

--------------------------------------------------------------------------------
-- 2. compactRGB32ToBB8 & derainbowBB8InPlace tests
--------------------------------------------------------------------------------
run_test("compactRGB32ToBB8: exact 4x RAM savings and BGRA luminance accuracy", function()
    local w, h = 100, 80
    local bb32 = MockBB.new(w, h, MockBB.TYPE_BBRGB32)
    local orig_bytes = bb32:getSize()
    assert_eq(orig_bytes, w * h * 4, "Original RGB32 size is 4*w*h")

    -- Left half: pure Red in BGRA (B=0, G=0, R=255 -> luma ~77)
    -- Right half: pure Blue in BGRA (B=255, G=0, R=0 -> luma ~29)
    for y = 0, h - 1 do
        for x = 0, w - 1 do
            if x < 50 then
                bb32:setPixelRGB(x, y, 255, 0, 0, true)
            else
                bb32:setPixelRGB(x, y, 0, 0, 255, true)
            end
        end
    end

    local bb8, new_bytes = KaleidoManga.compactRGB32ToBB8(bb32, true, 0)
    assert_eq(bb32.freed, true, "Old 32bpp BlitBuffer must be freed")
    assert_eq(bb8:getType(), MockBB.TYPE_BB8, "New BlitBuffer must be TYPE_BB8")
    assert_eq(new_bytes, w * h, "New byte size must equal w * h")
    assert_eq(orig_bytes / new_bytes, 4, "Memory compaction must be exact 4x")

    local luma_red = bb8:getPixel8(10, 10)
    local luma_blue = bb8:getPixel8(70, 10)
    assert_true(math.abs(luma_red - 77) <= 1, "BGRA Red luma should be ~77, got " .. luma_red)
    assert_true(math.abs(luma_blue - 29) <= 1, "BGRA Blue luma should be ~29, got " .. luma_blue)
end)

run_test("derainbowBB8InPlace: >50% checkerboard variance reduction while preserving crisp ink lines", function()
    local w, h = 128, 128
    local bb = MockBB.new(w, h, MockBB.TYPE_BB8)
    for y = 0, h - 1 do
        for x = 0, w - 1 do
            bb:setPixel8(x, y, 250)
        end
    end

    -- Region A: fine diagonal checkerboard screentone (x in [10..60], y in [10..60])
    for y = 10, 60 do
        for x = 10, 60 do
            bb:setPixel8(x, y, ((x + y) % 2 == 0) and 240 or 40)
        end
    end

    -- Region B: sharp vertical 1px & 3px black ink lines (x=80, x=90..92)
    for y = 10, 115 do
        bb:setPixel8(80, y, 0)
        bb:setPixel8(90, y, 0)
        bb:setPixel8(91, y, 0)
        bb:setPixel8(92, y, 0)
    end

    -- Region C: sharp horizontal 1px & 3px black ink lines (y=80, y=95..97)
    for x = 10, 115 do
        bb:setPixel8(x, 80, 0)
        bb:setPixel8(x, 95, 0)
        bb:setPixel8(x, 96, 0)
        bb:setPixel8(x, 97, 0)
    end

    -- Region D: sharp black-to-white step edge block (x in [15..55], y in [105..120])
    for y = 105, 120 do
        for x = 15, 55 do
            bb:setPixel8(x, y, 0)
        end
    end

    local var_before, mean_before = region_variance_bb8(bb, 14, 14, 56, 56)
    assert_true(var_before > 9000, "Initial checkerboard variance should be high")

    KaleidoManga.derainbowBB8InPlace(bb, 0.75)

    local var_after, mean_after = region_variance_bb8(bb, 14, 14, 56, 56)
    local reduction = 1.0 - (var_after / var_before)
    assert_true(reduction > 0.50, string.format("Expected >50%% variance reduction, got %.1f%%", reduction * 100))
    assert_true(math.abs(mean_after - mean_before) < 2.0, "Mean gray level of screentone should be preserved")

    -- Verify crisp vertical & horizontal black ink lines are 100% untouched
    for y = 15, 70 do
        assert_eq(bb:getPixel8(80, y), 0, "1px vertical black line must stay 0 at y=" .. y)
        assert_eq(bb:getPixel8(79, y), 250, "Adjacent white pixel to 1px vertical line must stay 250")
        assert_eq(bb:getPixel8(81, y), 250, "Adjacent white pixel to 1px vertical line must stay 250")
        assert_eq(bb:getPixel8(90, y), 0, "3px vertical border left edge must stay 0")
        assert_eq(bb:getPixel8(91, y), 0, "3px vertical border center must stay 0")
        assert_eq(bb:getPixel8(92, y), 0, "3px vertical border right edge must stay 0")
    end
    for x = 15, 70 do
        assert_eq(bb:getPixel8(x, 80), 0, "1px horizontal black line must stay 0 at x=" .. x)
        assert_eq(bb:getPixel8(x, 79), 250, "Adjacent white pixel to 1px horizontal line must stay 250")
        assert_eq(bb:getPixel8(x, 81), 250, "Adjacent white pixel to 1px horizontal line must stay 250")
        assert_eq(bb:getPixel8(x, 96), 0, "3px horizontal border center must stay 0")
    end
    for x = 18, 52 do
        assert_eq(bb:getPixel8(x, 105), 0, "Sharp step edge must stay 0")
        assert_eq(bb:getPixel8(x, 104), 250, "Adjacent white above step edge must stay 250")
    end
end)

--------------------------------------------------------------------------------
-- 3. boostColorSaturation tests
--------------------------------------------------------------------------------
run_test("boostColorSaturation: uses adjustSaturation when present and FFI fallback otherwise", function()
    -- Case A: bb has native adjustSaturation method
    local called_factor = nil
    local bb_native = MockBB.new(16, 16, MockBB.TYPE_BBRGB32)
    function bb_native:adjustSaturation(f)
        called_factor = f
    end
    local _, applied_a = KaleidoManga.boostColorSaturation(bb_native, 1.28, true)
    assert_eq(applied_a, true, "Native adjustSaturation should apply")
    assert_eq(called_factor, 1.28, "Factor should be forwarded")

    -- Case B: FFI fallback increases chroma on color pixels, keeps neutral gray unchanged
    local bb_ffi = MockBB.new(16, 16, MockBB.TYPE_BBRGB32)
    bb_ffi:fillRGB(150, 150, 150, true)
    bb_ffi:setPixelRGB(4, 4, 200, 100, 100, true) -- muted red
    local _, applied_b = KaleidoManga.boostColorSaturation(bb_ffi, 1.40, true)
    assert_eq(applied_b, true, "FFI saturation boost should apply")
    -- Check neutral pixel unchanged
    local idx_gray = (0 * 16 + 0) * 4
    assert_eq(bb_ffi.data[idx_gray], 150, "Neutral gray B unchanged")
    assert_eq(bb_ffi.data[idx_gray + 1], 150, "Neutral gray G unchanged")
    assert_eq(bb_ffi.data[idx_gray + 2], 150, "Neutral gray R unchanged")
    -- Check muted red became more saturated (R - G increased)
    local idx_red = (4 * 16 + 4) * 4
    local nb, ng, nr = bb_ffi.data[idx_red], bb_ffi.data[idx_red + 1], bb_ffi.data[idx_red + 2]
    assert_true((nr - ng) > 100, string.format("Expected boosted R-G > 100, got %d (R=%d,G=%d,B=%d)", nr - ng, nr, ng, nb))
end)

--------------------------------------------------------------------------------
-- 4. shouldForceFullRefresh tests
--------------------------------------------------------------------------------
run_test("shouldForceFullRefresh: all Kaleido 3 ghost-busting transitions", function()
    local bw_light = { is_colored = false, dark_ratio = 0.08 }
    local bw_dark  = { is_colored = false, dark_ratio = 0.62 }
    local color_pg = { is_colored = true,  dark_ratio = 0.15 }

    local flash, reason
    flash, reason = KaleidoManga.shouldForceFullRefresh(bw_light, bw_light)
    assert_eq(flash, false, "B&W -> B&W must NOT flash")
    assert_eq(reason, nil, "B&W -> B&W reason is nil")

    flash, reason = KaleidoManga.shouldForceFullRefresh(bw_light, color_pg)
    assert_eq(flash, true, "B&W -> Color MUST flash")
    assert_eq(reason, "color_enter", "B&W -> Color reason is color_enter")

    flash, reason = KaleidoManga.shouldForceFullRefresh(color_pg, color_pg)
    assert_eq(flash, true, "Color -> Color MUST flash")
    assert_eq(reason, "color_enter", "Color -> Color reason is color_enter")

    flash, reason = KaleidoManga.shouldForceFullRefresh(color_pg, bw_light)
    assert_eq(flash, true, "Color -> B&W MUST flash")
    assert_eq(reason, "color_exit", "Color -> B&W reason is color_exit")

    flash, reason = KaleidoManga.shouldForceFullRefresh(bw_dark, bw_light)
    assert_eq(flash, true, "Dark splash -> Light B&W MUST flash")
    assert_eq(reason, "dark_exit", "Dark -> Light reason is dark_exit")

    flash, reason = KaleidoManga.shouldForceFullRefresh(bw_dark, bw_dark)
    assert_eq(flash, false, "Dark -> Dark must NOT flash")
    assert_eq(reason, nil, "Dark -> Dark reason is nil")

    flash, reason = KaleidoManga.shouldForceFullRefresh(nil, bw_light)
    assert_eq(flash, false, "First page B&W must NOT flash")

    flash, reason = KaleidoManga.shouldForceFullRefresh(nil, color_pg)
    assert_eq(flash, true, "First page Color MUST flash")
    assert_eq(reason, "color_enter", "First page Color reason is color_enter")
end)

--------------------------------------------------------------------------------
-- 5. isDoubleSpread & RTL/LTR virtual spread navigation state machine
--------------------------------------------------------------------------------
run_test("isDoubleSpread: portrait vs landscape detection", function()
    -- Kobo Clara Colour portrait: 1072x1448
    assert_eq(KaleidoManga.isDoubleSpread(2000, 1400, 1072, 1448), true, "Wide spread on portrait screen")
    assert_eq(KaleidoManga.isDoubleSpread(1000, 1400, 1072, 1448), false, "Single portrait page")
    assert_eq(KaleidoManga.isDoubleSpread(1100, 1000, 1072, 1448), false, "Slightly wide page below 1.15 threshold")
    assert_eq(KaleidoManga.isDoubleSpread(2000, 1400, 1448, 1072), false, "Landscape screen disables split")
    assert_eq(KaleidoManga.isDoubleSpread(0, 1400, 1072, 1448), false, "Zero dim safe guard")
end)

run_test("RTL & LTR virtual spread navigation across mixed single + spread pages", function()
    -- Book layout: Page 1 (single), Page 2 (spread), Page 3 (spread), Page 4 (single)
    local spreads = { [1] = false, [2] = true, [3] = true, [4] = false }
    local function is_spread(p) return spreads[p] == true end

    -- Trace full forward traversal: (1,1) -> (2,1) -> (2,2) -> (3,1) -> (3,2) -> (4,1) -> EndOfBook
    local expected_fwd = {
        { 2, 1, true,  false },
        { 2, 2, false, false },
        { 3, 1, true,  false },
        { 3, 2, false, false },
        { 4, 1, true,  false },
        { 4, 1, false, true  }, -- end_of_book
    }
    local page, half = 1, 1
    for i, exp in ipairs(expected_fwd) do
        local st = KaleidoManga.stepSpreadNavigation(page, half, 1, 4, is_spread)
        assert_eq(st.page, exp[1], "fwd step " .. i .. " page")
        assert_eq(st.half, exp[2], "fwd step " .. i .. " half")
        assert_eq(st.turned_page, exp[3], "fwd step " .. i .. " turned_page")
        assert_eq(st.end_of_book, exp[4], "fwd step " .. i .. " end_of_book")
        page, half = st.page, st.half
    end

    -- Trace full backward traversal from (4,1): -> (3,2) -> (3,1) -> (2,2) -> (2,1) -> (1,1) -> StartOfBook
    local expected_bwd = {
        { 3, 2, true,  false },
        { 3, 1, false, false },
        { 2, 2, true,  false },
        { 2, 1, false, false },
        { 1, 1, true,  false },
        { 1, 1, false, true  }, -- start_of_book
    }
    for i, exp in ipairs(expected_bwd) do
        local st = KaleidoManga.stepSpreadNavigation(page, half, -1, 4, is_spread)
        assert_eq(st.page, exp[1], "bwd step " .. i .. " page")
        assert_eq(st.half, exp[2], "bwd step " .. i .. " half")
        assert_eq(st.turned_page, exp[3], "bwd step " .. i .. " turned_page")
        assert_eq(st.start_of_book, exp[4], "bwd step " .. i .. " start_of_book")
        page, half = st.page, st.half
    end

    -- Verify RTL vs LTR horizontal viewport offsets on a 2144x1448 spread on 1072x1448 screen
    assert_eq(KaleidoManga.getSpreadHalfOffsetX(0, 2144, 1072, 1, true), 1072, "RTL half 1 = right half")
    assert_eq(KaleidoManga.getSpreadHalfOffsetX(0, 2144, 1072, 2, true), 0,    "RTL half 2 = left half")
    assert_eq(KaleidoManga.getSpreadHalfOffsetX(0, 2144, 1072, 1, false), 0,   "LTR half 1 = left half")
    assert_eq(KaleidoManga.getSpreadHalfOffsetX(0, 2144, 1072, 2, false), 1072, "LTR half 2 = right half")
end)

--------------------------------------------------------------------------------
-- 6. Fast FFI Smart Margin Auto-Crop (detectContentBBox) tests & benchmark
--------------------------------------------------------------------------------
run_test("detectContentBBox: crops uniform white margins on BB8 & RGB32 (RGBA/BGRA) with safety padding", function()
    -- Case A: BB8 200x300 with 30px white margins around a dark panel [30..169] x [40..259]
    local bb8 = MockBB.new(200, 300, MockBB.TYPE_BB8)
    for y = 0, 299 do
        for x = 0, 199 do
            bb8:setPixel8(x, y, 246)
        end
    end
    for y = 40, 259 do
        for x = 30, 169 do
            bb8:setPixel8(x, y, ((x + y) % 7 == 0) and 20 or 140)
        end
    end
    -- Add a single isolated dust speck in the top margin (must be ignored by noise_ratio)
    bb8:setPixel8(100, 5, 0)

    local box8 = KaleidoManga.detectContentBBox(bb8, { padding = 6 })
    assert_eq(box8.cropped, true, "White-bordered BB8 scan must be cropped")
    assert_eq(box8.margin_type, "white", "Margin type should be white")
    assert_true(box8.x0 <= 30 and box8.x0 >= 20, "x0 includes safety padding, got " .. box8.x0)
    assert_true(box8.y0 <= 40 and box8.y0 >= 30, "y0 includes safety padding, got " .. box8.y0)
    assert_true(box8.x1 >= 170 and box8.x1 <= 180, "x1 includes safety padding, got " .. box8.x1)
    assert_true(box8.y1 >= 260 and box8.y1 <= 270, "y1 includes safety padding, got " .. box8.y1)

    -- Case B: RGB32 (both RGBA and BGRA)
    for _, is_bgr in ipairs({ false, true }) do
        local bb32 = MockBB.new(200, 300, MockBB.TYPE_BBRGB32)
        bb32:fillRGB(248, 247, 245, is_bgr)
        for y = 36, 263 do
            for x = 28, 171 do
                bb32:setPixelRGB(x, y, 30, 30, 30, is_bgr)
            end
        end
        local box32 = KaleidoManga.detectContentBBox(bb32, { is_bgr = is_bgr, padding = 4 })
        assert_eq(box32.cropped, true, "White-bordered RGB32 scan must be cropped")
        assert_eq(box32.margin_type, "white", "RGB32 margin type should be white")
        assert_true(box32.x0 <= 28 and box32.x0 >= 20, "RGB32 x0 padded")
        assert_true(box32.y0 <= 36 and box32.y0 >= 28, "RGB32 y0 padded")
    end
end)

run_test("detectContentBBox: crops uniform black margins (letterbox/frame)", function()
    local bb = MockBB.new(200, 300, MockBB.TYPE_BB8)
    for y = 0, 299 do
        for x = 0, 199 do
            bb:setPixel8(x, y, 14)
        end
    end
    for y = 45, 254 do
        for x = 24, 175 do
            bb:setPixel8(x, y, 225)
        end
    end

    local box = KaleidoManga.detectContentBBox(bb, { padding = 5 })
    assert_eq(box.cropped, true, "Black-bordered scan must be cropped")
    assert_eq(box.margin_type, "black", "Margin type should be black")
    assert_true(box.x0 <= 24 and box.x0 >= 15, "Black-margin x0 accurate")
    assert_true(box.y0 <= 45 and box.y0 >= 36, "Black-margin y0 accurate")
    assert_true(box.x1 >= 176 and box.x1 <= 185, "Black-margin x1 accurate")
    assert_true(box.y1 >= 255 and box.y1 <= 264, "Black-margin y1 accurate")
end)

run_test("detectContentBBox: full-bleed page is NOT cropped", function()
    local bb = MockBB.new(200, 300, MockBB.TYPE_BB8)
    for y = 0, 299 do
        for x = 0, 199 do
            -- Artwork spanning all 4 edges with textured mid-grays and ink
            bb:setPixel8(x, y, ((x * 3 + y * 5) % 2 == 0) and 40 or 180)
        end
    end
    local box = KaleidoManga.detectContentBBox(bb)
    assert_eq(box.cropped, false, "Full-bleed page must not be cropped")
    assert_eq(box.x0, 0, "Full-bleed x0 == 0")
    assert_eq(box.y0, 0, "Full-bleed y0 == 0")
    assert_eq(box.x1, 200, "Full-bleed x1 == w")
    assert_eq(box.y1, 300, "Full-bleed y1 == h")
end)

run_test("detectContentBBox: minimalist/splash & blank pages guarded against over-cropping", function()
    -- Minimalist white splash page: tiny centered title block (30x20 on 200x300)
    local white_splash = MockBB.new(200, 300, MockBB.TYPE_BB8)
    for y = 0, 299 do
        for x = 0, 199 do
            white_splash:setPixel8(x, y, 250)
        end
    end
    for y = 140, 159 do
        for x = 85, 114 do
            white_splash:setPixel8(x, y, 10)
        end
    end
    local box_ws = KaleidoManga.detectContentBBox(white_splash)
    assert_eq(box_ws.cropped, false, "Minimalist white splash must NOT be over-cropped")
    assert_eq(box_ws.reason, "min_content_guard", "Should hit min_content_guard")
    assert_eq(box_ws.w, 200, "Full width preserved")
    assert_eq(box_ws.h, 300, "Full height preserved")

    -- Minimalist black splash page: small centered white speech bubble
    local black_splash = MockBB.new(200, 300, MockBB.TYPE_BB8)
    for y = 0, 299 do
        for x = 0, 199 do
            black_splash:setPixel8(x, y, 8)
        end
    end
    for y = 120, 170 do
        for x = 75, 125 do
            black_splash:setPixel8(x, y, 245)
        end
    end
    local box_bs = KaleidoManga.detectContentBBox(black_splash)
    assert_eq(box_bs.cropped, false, "Minimalist black splash must NOT be over-cropped")
    assert_eq(box_bs.reason, "min_content_guard", "Black splash hits min_content_guard")

    -- Completely blank white page
    local blank = MockBB.new(200, 300, MockBB.TYPE_BB8)
    for y = 0, 299 do
        for x = 0, 199 do
            blank:setPixel8(x, y, 255)
        end
    end
    local box_blank = KaleidoManga.detectContentBBox(blank)
    assert_eq(box_blank.cropped, false, "Blank page must not be cropped")

    -- Pure-Lua table fallback
    local w, h = 100, 140
    local tbl = {}
    for y = 0, h - 1 do
        for x = 0, w - 1 do
            local is_art = (x >= 16 and x <= 83 and y >= 20 and y <= 119)
            tbl[y * w + x + 1] = is_art and 40 or 248
        end
    end
    local lua_bb = { w = w, h = h, stride = w, fmt = MockBB.TYPE_BB8, data = tbl }
    local box_lua = KaleidoManga.detectContentBBox(lua_bb, { padding = 2 })
    assert_eq(box_lua.cropped, true, "Pure-Lua table fallback crops bordered page")
    assert_true(box_lua.x0 <= 16 and box_lua.y0 <= 20, "Pure-Lua fallback padding honored")
end)

run_test("detectContentBBox: benchmark < 2ms at Kobo Clara Colour 1072x1448", function()
    local w, h = 1072, 1448
    local bb8 = MockBB.new(w, h, MockBB.TYPE_BB8)
    ffi.fill(bb8.data, w * h, 245)
    for y = 90, h - 91 do
        ffi.fill(bb8.data + y * w + 70, w - 140, 32)
    end

    -- Warm up LuaJIT traces
    for _ = 1, 5 do
        local b = KaleidoManga.detectContentBBox(bb8)
        assert_eq(b.cropped, true, "1072x1448 bordered page must crop")
    end

    local iters = 30
    local t0 = os.clock()
    for _ = 1, iters do
        KaleidoManga.detectContentBBox(bb8)
    end
    local ms_bb8 = ((os.clock() - t0) * 1000) / iters
    io.write(string.format("    [BENCH] detectContentBBox(1072x1448 BB8): %.3f ms/page\n", ms_bb8))
    assert_true(ms_bb8 < 2.0, string.format("Expected <2.0ms (BB8) at 1072x1448, got %.3fms", ms_bb8))

    -- Also benchmark 32bpp RGB32 at 1072x1448
    local bb32 = MockBB.new(w, h, MockBB.TYPE_BBRGB32)
    ffi.fill(bb32.data, w * h * 4, 245)
    for y = 90, h - 91 do
        ffi.fill(bb32.data + y * w * 4 + 70 * 4, (w - 140) * 4, 32)
    end
    for _ = 1, 5 do
        local b = KaleidoManga.detectContentBBox(bb32, { is_bgr = true })
        assert_eq(b.cropped, true, "1072x1448 RGB32 bordered page must crop")
    end
    local t1 = os.clock()
    for _ = 1, iters do
        KaleidoManga.detectContentBBox(bb32, { is_bgr = true })
    end
    local ms_rgb32 = ((os.clock() - t1) * 1000) / iters
    io.write(string.format("    [BENCH] detectContentBBox(1072x1448 RGB32): %.3f ms/page\n", ms_rgb32))
    assert_true(ms_rgb32 < 2.0, string.format("Expected <2.0ms (RGB32) at 1072x1448, got %.3fms", ms_rgb32))
end)

--------------------------------------------------------------------------------
-- 7. Adaptive Manga Black-Level & White-Point LUT Contrast tests & benchmark
--------------------------------------------------------------------------------
run_test("enhanceMangaContrastBB8: presets preserve 0/255, clip washed paper & faded ink, widen mid-grays", function()
    -- Build a 256x1 ramp covering every 8-bit grayscale value [0..255]
    local function runPresetOnRamp(preset)
        local bb = MockBB.new(256, 1, MockBB.TYPE_BB8)
        for v = 0, 255 do
            bb:setPixel8(v, 0, v)
        end
        local _, applied = KaleidoManga.enhanceMangaContrastBB8(bb, preset)
        return bb, applied
    end

    -- "off" is a no-op
    local bb_off, app_off = runPresetOnRamp("off")
    assert_eq(app_off, false, "'off' preset should not apply")
    for v = 0, 255 do
        assert_eq(bb_off:getPixel8(v, 0), v, "'off' leaves all values unchanged")
    end

    -- Active presets: subtle, crisp (default), deep_ink
    local prev_sep = 60 -- original separation between 100 and 160
    for _, preset in ipairs({ "subtle", "crisp", "deep_ink" }) do
        local spec = KaleidoManga.CONTRAST_PRESETS[preset]
        local bb, applied = runPresetOnRamp(preset)
        assert_eq(applied, true, preset .. " preset must apply")

        -- Pure black & pure white strictly preserved
        assert_eq(bb:getPixel8(0, 0), 0, preset .. ": pure black 0 preserved")
        assert_eq(bb:getPixel8(255, 0), 255, preset .. ": pure white 255 preserved")

        -- Faded gray ink <= black_pt pushed to jet-black 0
        assert_eq(bb:getPixel8(spec.black_pt, 0), 0, preset .. ": black_pt pushed to 0")
        assert_eq(bb:getPixel8(math.max(0, spec.black_pt - 5), 0), 0, preset .. ": <black_pt pushed to 0")

        -- Washed-out paper >= white_pt pushed to pure 255 white
        assert_eq(bb:getPixel8(spec.white_pt, 0), 255, preset .. ": white_pt pushed to 255")
        assert_eq(bb:getPixel8(math.min(255, spec.white_pt + 5), 0), 255, preset .. ": >white_pt pushed to 255")

        -- Strictly monotonic LUT (no tonal inversions)
        for v = 0, 254 do
            assert_true(bb:getPixel8(v, 0) <= bb:getPixel8(v + 1, 0),
                string.format("%s: non-monotonic at %d (%d > %d)", preset, v, bb:getPixel8(v, 0), bb:getPixel8(v + 1, 0)))
        end

        -- Mid-gray separation increases with stronger presets
        local sep = bb:getPixel8(160, 0) - bb:getPixel8(100, 0)
        assert_true(sep > prev_sep,
            string.format("%s: expected mid-gray separation > %d, got %d", preset, prev_sep, sep))
        prev_sep = sep
    end

    -- Non-BB8 buffer safely skipped
    local bb32 = MockBB.new(16, 16, MockBB.TYPE_BBRGB32)
    bb32:fillRGB(240, 240, 240, true)
    local _, app32 = KaleidoManga.enhanceMangaContrastBB8(bb32, "crisp")
    assert_eq(app32, false, "RGB32 buffer must be safely skipped")

    -- Pure-Lua table fallback
    local tbl = { 0, 18, 128, 240, 255 }
    local lua_bb = { w = 5, h = 1, stride = 5, fmt = MockBB.TYPE_BB8, data = tbl }
    local _, app_lua = KaleidoManga.enhanceMangaContrastBB8(lua_bb, "crisp")
    assert_eq(app_lua, true, "Pure-Lua table fallback applies LUT")
    assert_eq(tbl[1], 0, "Lua fallback 0 -> 0")
    assert_eq(tbl[2], 0, "Lua fallback 18 (<24) -> 0")
    assert_eq(tbl[4], 255, "Lua fallback 240 (>234) -> 255")
    assert_eq(tbl[5], 255, "Lua fallback 255 -> 255")
end)

run_test("enhanceMangaContrastBB8: benchmark at 1072x1448 TYPE_BB8", function()
    local w, h = 1072, 1448
    local bb = MockBB.new(w, h, MockBB.TYPE_BB8)
    ffi.fill(bb.data, w * h, 180)
    -- Warm up JIT
    for _ = 1, 3 do
        KaleidoManga.enhanceMangaContrastBB8(bb, "crisp")
    end
    local iters = 20
    local t0 = os.clock()
    for _ = 1, iters do
        KaleidoManga.enhanceMangaContrastBB8(bb, "crisp")
    end
    local ms_per_call = ((os.clock() - t0) * 1000) / iters
    io.write(string.format("    [BENCH] enhanceMangaContrastBB8(1072x1448 BB8): %.3f ms/page\n", ms_per_call))
    assert_true(ms_per_call < 5.0, string.format("Expected <5.0ms at 1072x1448, got %.3fms", ms_per_call))
end)

--------------------------------------------------------------------------------
-- 7b. Strict real-KOReader FFI cdata BlitBuffer regression test
-- (FFI cdata structs THROW on indexing non-existent members like getSize/adjustSaturation/fmt/new)
--------------------------------------------------------------------------------
run_test("strict FFI cdata BlitBuffer structs: zero invalid-member crashes across entire KaleidoManga API", function()
    ffi.cdef[[
        struct TestStrictBBRGB32 {
            unsigned int w;
            unsigned int h;
            size_t stride;
            uint8_t *data;
        };
        struct TestStrictBB8 {
            unsigned int w;
            unsigned int h;
            size_t stride;
            uint8_t *data;
        };
    ]]
    local freed_count = 0
    local rgb32_mt = {
        __index = {
            getType = function() return MockBB.TYPE_BBRGB32 end,
            free = function() freed_count = freed_count + 1 end,
        },
    }
    local bb8_mt = {
        __index = {
            getType = function() return MockBB.TYPE_BB8 end,
            free = function() freed_count = freed_count + 1 end,
        },
    }
    local StrictRGB32 = ffi.metatype("struct TestStrictBBRGB32", rgb32_mt)
    local StrictBB8 = ffi.metatype("struct TestStrictBB8", bb8_mt)

    local w, h = 64, 64
    local raw32 = ffi.new("uint8_t[?]", w * h * 4)
    local cbb32 = StrictRGB32(w, h, w * 4, raw32)
    -- Fill with white border + red center so both color & crop paths run
    ffi.fill(raw32, w * h * 4, 245)
    for y = 12, 51 do
        for x = 12, 51 do
            local idx = (y * w + x) * 4
            raw32[idx] = 210     -- R
            raw32[idx + 1] = 80  -- G
            raw32[idx + 2] = 80  -- B
            raw32[idx + 3] = 255
        end
    end

    assert_eq(KaleidoManga.getBBByteSize(cbb32), w * h * 4, "cdata getBBByteSize works without getSize")
    local meta = KaleidoManga.analyzeBlitBuffer(cbb32, { is_bgr = false })
    assert_eq(meta.is_colored, true, "cdata RGB32 color detected")
    local _, sat_applied = KaleidoManga.boostColorSaturation(cbb32, 1.35, false)
    assert_eq(sat_applied, true, "cdata boostColorSaturation falls back cleanly to FFI loop")
    local box32 = KaleidoManga.detectContentBBox(cbb32, { is_bgr = false, padding = 2 })
    assert_eq(box32.cropped, true, "cdata RGB32 detectContentBBox works")

    -- Compact strict cdata RGB32 -> strict cdata BB8
    local keep_bufs = {}
    local strict_factory = {
        TYPE_BB8 = MockBB.TYPE_BB8,
        TYPE_BBRGB32 = MockBB.TYPE_BBRGB32,
        TYPE_BBRGB24 = MockBB.TYPE_BBRGB24,
        new = function(nw, nh, fmt)
            assert_eq(fmt, MockBB.TYPE_BB8, "factory allocates BB8")
            local raw8 = ffi.new("uint8_t[?]", nw * nh)
            table.insert(keep_bufs, raw8)
            return StrictBB8(nw, nh, nw, raw8)
        end,
    }
    local cbb8, bytes8 = KaleidoManga.compactRGB32ToBB8(cbb32, false, 0.65, strict_factory)
    assert_eq(bytes8, w * h, "cdata compactRGB32ToBB8 exact 4x savings")
    assert_eq(freed_count, 1, "cdata old RGB32 freed")
    assert_eq(KaleidoManga.getBBByteSize(cbb8), w * h, "cdata BB8 getBBByteSize works")
    local _, lut_ok = KaleidoManga.enhanceMangaContrastBB8(cbb8, "crisp")
    assert_eq(lut_ok, true, "cdata BB8 enhanceMangaContrastBB8 works")
    local box8 = KaleidoManga.detectContentBBox(cbb8, { padding = 2 })
    assert_eq(box8.cropped, true, "cdata BB8 detectContentBBox works")
    KaleidoManga.derainbowBB8InPlace(cbb8, 0.7)
end)

--------------------------------------------------------------------------------
-- 8. Bidirectional Prefetch + Dual-Core Hint Burst (readerhinting.lua)
--------------------------------------------------------------------------------
run_test("ReaderHinting: bidirectional prefetch (page+1..+N & page-1), no_side_effects, dual-core burst", function()
    local saved_defaults = _G.G_defaults
    local saved_canvas = package.loaded["document/canvascontext"]
    local saved_evlistener = package.loaded["ui/widget/eventlistener"]
    local saved_hinting = package.loaded["apps/reader/modules/readerhinting"]

    local cpu_calls = {}
    local mock_canvas = {
        device = true,
        enableCPUCores = function(_, n)
            table.insert(cpu_calls, n)
        end,
    }
    local mock_evlistener = {
        extend = function(_, tbl)
            local cls = tbl or {}
            cls.__index = cls
            function cls:new(o)
                o = setmetatable(o or {}, cls)
                if o.init then o:init() end
                return o
            end
            return cls
        end,
    }
    _G.G_defaults = {
        readSetting = function(_, k)
            if k == "DHINTCOUNT" then return 2 end
            return nil
        end,
    }
    package.loaded["document/canvascontext"] = mock_canvas
    package.loaded["ui/widget/eventlistener"] = mock_evlistener
    package.loaded["apps/reader/modules/readerhinting"] = nil

    local ok, err = pcall(function()
        local ReaderHinting = require("apps/reader/modules/readerhinting")

        local hinted_pages = {}
        local zoom_calls = {}
        local cached_set = {}
        local burst_flags = {}

        local doc = {
            info = { number_of_pages = 10 },
            isPageCached = function(_, p) return cached_set[p] == true end,
            hintPage = function(self_doc, p)
                table.insert(hinted_pages, p)
                table.insert(burst_flags, self_doc._hint_burst_active == true)
            end,
        }
        local rh = ReaderHinting:new{
            view = {
                hinting = true,
                state = { page = 5, rotation = 0, gamma = 1.0, saturation = 1.0 },
            },
            document = doc,
            zoom = {
                getZoom = function(_, p, no_side_effects)
                    table.insert(zoom_calls, { page = p, no_side_effects = no_side_effects })
                    return 1.0
                end,
            },
        }

        -- Case 1: none cached -> hints 6, 7, 4 in one dual-core burst
        rh:onHintPage()
        assert_eq(#hinted_pages, 3, "Must hint page+1, page+2, and page-1")
        assert_eq(hinted_pages[1], 6, "First hint is page+1")
        assert_eq(hinted_pages[2], 7, "Second hint is page+2")
        assert_eq(hinted_pages[3], 4, "Third hint is page-1 (backward prefetch)")
        for i, zc in ipairs(zoom_calls) do
            assert_eq(zc.no_side_effects, true, "getZoom call " .. i .. " must pass no_side_effects=true")
        end
        assert_eq(#cpu_calls, 2, "Dual-core burst toggles CPU cores ONCE (2 -> 1)")
        assert_eq(cpu_calls[1], 2, "Burst enables 2 cores first")
        assert_eq(cpu_calls[2], 1, "Burst restores 1 core after")
        assert_eq(doc._hint_burst_active, nil, "_hint_burst_active cleared after burst")
        assert_eq(burst_flags[1], true, "_hint_burst_active active during hintPage")

        -- Case 2: page 6 & page 4 already cached -> only hints 7
        hinted_pages, zoom_calls, cpu_calls = {}, {}, {}
        cached_set = { [6] = true, [4] = true }
        rh:onHintPage()
        assert_eq(#hinted_pages, 1, "Only uncached page 7 hinted")
        assert_eq(hinted_pages[1], 7, "Page 7 hinted")
        assert_eq(#cpu_calls, 2, "Single burst for uncached page 7")

        -- Case 3: all targets cached -> 0 hint calls, 0 CPU hotplug calls
        hinted_pages, zoom_calls, cpu_calls = {}, {}, {}
        cached_set = { [6] = true, [7] = true, [4] = true }
        rh:onHintPage()
        assert_eq(#hinted_pages, 0, "No hints when all adjacent pages cached")
        assert_eq(#cpu_calls, 0, "No CPU core hotplug when all adjacent pages cached")

        -- Case 4: page 1 boundary -> no page 0 hinted
        hinted_pages, zoom_calls, cpu_calls, cached_set = {}, {}, {}, {}
        rh.view.state.page = 1
        rh:onHintPage()
        assert_eq(#hinted_pages, 2, "Page 1 hints only pages 2 and 3")
        assert_eq(hinted_pages[1], 2, "Page 1 first hint = 2")
        assert_eq(hinted_pages[2], 3, "Page 1 second hint = 3")

        -- Case 5: last page boundary -> hints page 9 (backward) only
        hinted_pages, zoom_calls, cpu_calls, cached_set = {}, {}, {}, {}
        rh.view.state.page = 10
        rh:onHintPage()
        assert_eq(#hinted_pages, 1, "Last page hints only page-1")
        assert_eq(hinted_pages[1], 9, "Last page hints page 9")
    end)

    -- Restore globals & package cache
    _G.G_defaults = saved_defaults
    package.loaded["document/canvascontext"] = saved_canvas
    package.loaded["ui/widget/eventlistener"] = saved_evlistener
    package.loaded["apps/reader/modules/readerhinting"] = saved_hinting
    if not ok then error(err) end
end)

--------------------------------------------------------------------------------
-- 9. Spread Indicator (RTL/LTR) & Auto-Rotate Landscape Mode (readerpaging.lua)
--------------------------------------------------------------------------------
run_test("formatSpreadIndicator & ReaderPaging:getSpreadIndicatorText + auto-rotate mode", function()
    -- Pure helper checks
    assert_eq(KaleidoManga.formatSpreadIndicator(1, true),  "1/2 ◀", "RTL half 1")
    assert_eq(KaleidoManga.formatSpreadIndicator(2, true),  "2/2 ▶", "RTL half 2")
    assert_eq(KaleidoManga.formatSpreadIndicator(1, false), "1/2 ▶", "LTR half 1")
    assert_eq(KaleidoManga.formatSpreadIndicator(2, false), "2/2 ◀", "LTR half 2")
    assert_eq(KaleidoManga.isWideSpreadPage(2000, 1400), true,  "Wide spread page true")
    assert_eq(KaleidoManga.isWideSpreadPage(1000, 1400), false, "Portrait page false")

    -- Integration check on real ReaderPaging with lightweight stubs
    local saved_globals = { G_defaults = _G.G_defaults, G_reader_settings = _G.G_reader_settings }
    local stub_mods = {
        "ui/bidi", "device", "ui/event", "ui/geometry",
        "ui/widget/container/inputcontainer", "optmath", "ui/uimanager",
        "logger", "util", "ui/time", "gettext", "apps/reader/modules/readerpaging",
    }
    local saved_mods = {}
    for _, m in ipairs(stub_mods) do saved_mods[m] = package.loaded[m] end

    local curr_rot = 0 -- DEVICE_ROTATED_UPRIGHT (portrait)
    local rot_log = {}
    local mock_screen = {
        DEVICE_ROTATED_UPRIGHT = 0,
        DEVICE_ROTATED_CLOCKWISE = 1,
        DEVICE_ROTATED_UPSIDE_DOWN = 2,
        DEVICE_ROTATED_COUNTER_CLOCKWISE = 3,
        scaleBySize = function(_, v) return v end,
        getSize = function()
            if curr_rot % 2 == 1 then
                return { w = 1448, h = 1072 }
            end
            return { w = 1072, h = 1448 }
        end,
        getRotationMode = function() return curr_rot end,
        setRotationMode = function(_, r) curr_rot = r end,
    }
    _G.G_defaults = { readSetting = function() return 10 end }
    _G.G_reader_settings = {
        isTrue = function() return false end,
        readSetting = function() return nil end,
    }
    package.loaded["ui/bidi"] = { mirroredUILayout = function() return false end }
    package.loaded["device"] = { screen = mock_screen, input = {} }
    package.loaded["ui/event"] = { new = function(_, name, ...) return { name = name, args = { ... } } end }
    package.loaded["ui/geometry"] = { new = function(_, t) return t or {} end }
    package.loaded["ui/widget/container/inputcontainer"] = {
        extend = function(_, tbl)
            local cls = tbl or {}
            cls.__index = cls
            function cls:new(o) return setmetatable(o or {}, cls) end
            return cls
        end,
    }
    package.loaded["optmath"] = {}
    package.loaded["ui/uimanager"] = { setDirty = function() end }
    package.loaded["logger"] = { dbg = function() end, warn = function() end, info = function() end }
    package.loaded["util"] = {}
    package.loaded["ui/time"] = { s = function(v) return v end, ms = function(v) return v end }
    package.loaded["gettext"] = function(s) return s end
    package.loaded["apps/reader/modules/readerpaging"] = nil

    local ok, err = pcall(function()
        local ReaderPaging = require("apps/reader/modules/readerpaging")
        -- Page 1: portrait (1000x1400), Page 2: wide spread (2144x1448), Page 3: portrait (1000x1400)
        local page_dims = {
            [1] = { w = 1000, h = 1400 },
            [2] = { w = 2144, h = 1448 },
            [3] = { w = 1000, h = 1400 },
        }
        local view
        view = {
            page_scroll = false,
            zoom_mode = "page",
            inverse_reading_order = true, -- RTL
            dimen = { w = 1072, h = 1448 },
            dialog = {},
            onSetRotationMode = function(_, mode, no_notif)
                curr_rot = mode
                view.dimen = mock_screen:getSize()
                table.insert(rot_log, { mode = mode, no_notif = no_notif })
            end,
        }
        local rp = ReaderPaging:new{
            current_page = 2,
            number_of_pages = 3,
            zoom_mode = "page",
            manga_split_spreads = true,
            manga_spread_mode = "split",
            _spread_half = 1,
            view = view,
            ui = {
                document = {
                    configurable = { text_wrap = 0, writing_direction = 1 },
                    getNativePageDimensions = function(_, p) return page_dims[p] end,
                },
                handleEvent = function() end,
            },
        }

        -- Split mode (default): RTL & LTR spread indicator
        assert_eq(rp:getSpreadIndicatorText(), "1/2 ◀", "ReaderPaging RTL half 1 indicator")
        rp._spread_half = 2
        assert_eq(rp:getSpreadIndicatorText(), "2/2 ▶", "ReaderPaging RTL half 2 indicator")

        view.inverse_reading_order = false
        rp.ui.document.configurable.writing_direction = 0
        rp._spread_half = 1
        assert_eq(rp:getSpreadIndicatorText(), "1/2 ▶", "ReaderPaging LTR half 1 indicator")
        rp._spread_half = 2
        assert_eq(rp:getSpreadIndicatorText(), "2/2 ◀", "ReaderPaging LTR half 2 indicator")

        -- Single portrait page returns nil indicator
        assert_eq(rp:getSpreadIndicatorText(1), nil, "Single page returns nil indicator")

        -- Full-spread override returns nil indicator
        rp._full_spread_override_page = 2
        assert_eq(rp:getSpreadIndicatorText(2), nil, "Full-spread override returns nil indicator")
        rp._full_spread_override_page = nil

        -- Switch to "rotate" mode while on spread page 2: auto-rotates Portrait (0) -> Landscape (1)
        rp:setMangaSpreadMode("rotate")
        assert_eq(rp:shouldSplitSpreadPage(2), false, "Rotate mode disables portrait splitting")
        assert_eq(rp:getSpreadIndicatorText(2), nil, "Rotate mode returns nil split indicator")
        assert_eq(curr_rot, 1, "Auto-rotated to Landscape (1) on wide spread")
        assert_eq(rp._spread_auto_rotated_from, 0, "Saved previous Portrait (0) rotation")
        assert_eq(rot_log[#rot_log].no_notif, true, "Auto-rotation suppresses toast spam")

        -- Turn to portrait page 3: automatically restores Portrait (0)
        rp:onPageUpdate(3)
        assert_eq(curr_rot, 0, "Restored Portrait (0) on normal page")
        assert_eq(rp._spread_auto_rotated_from, nil, "Cleared auto-rotate restore marker")

        -- Turn back to wide spread page 2, then switch mode back to "split": restores Portrait (0)
        rp:onPageUpdate(2)
        assert_eq(curr_rot, 1, "Re-entered Landscape on spread page 2")
        rp:setMangaSpreadMode("split")
        assert_eq(curr_rot, 0, "Switching back to split mode restores Portrait (0)")
        assert_eq(rp._spread_auto_rotated_from, nil, "Cleared marker on mode switch")

        -- Manual Landscape untouched: if user is already in Landscape (1) before reaching spread
        rp:setMangaSpreadMode("rotate")
        rp:onPageUpdate(1)
        curr_rot = 1
        view.dimen = { w = 1448, h = 1072 }
        rp:onPageUpdate(2)
        assert_eq(rp._spread_auto_rotated_from, nil, "Manual landscape must not record auto-rotate")
        rp:onPageUpdate(3)
        assert_eq(curr_rot, 1, "Manual landscape remains untouched after leaving spread")
    end)

    -- Restore globals & package cache
    _G.G_defaults = saved_globals.G_defaults
    _G.G_reader_settings = saved_globals.G_reader_settings
    for _, m in ipairs(stub_mods) do package.loaded[m] = saved_mods[m] end
    if not ok then error(err) end
end)

--------------------------------------------------------------------------------
-- 10. Webtoon / Vertical Strip Mode detection & Manga <-> Webtoon state machine
--------------------------------------------------------------------------------
run_test("isWebtoonPage & shouldAutoEnableWebtoon: tall strips vs normal manga pages", function()
    -- isWebtoonPage checks
    assert_eq(KaleidoManga.isWebtoonPage(800, 2000), true,  "800x2000 strip (2.5x) is webtoon")
    assert_eq(KaleidoManga.isWebtoonPage(800, 1680), true,  "800x1680 boundary (2.1x) is webtoon")
    assert_eq(KaleidoManga.isWebtoonPage(800, 1679), false, "800x1679 just below 2.1x is not webtoon")
    assert_eq(KaleidoManga.isWebtoonPage(1000, 1448), false, "Standard portrait manga page is not webtoon")
    assert_eq(KaleidoManga.isWebtoonPage(2000, 1400), false, "Landscape double spread is not webtoon")
    assert_eq(KaleidoManga.isWebtoonPage(800, 2000, 3.0), false, "Custom threshold 3.0 rejects 2.5x")
    assert_eq(KaleidoManga.isWebtoonPage(800, 2400, 3.0), true,  "Custom threshold 3.0 accepts 3.0x")
    assert_eq(KaleidoManga.isWebtoonPage(0, 2000), false, "Zero width safe guard")
    assert_eq(KaleidoManga.isWebtoonPage(nil, 2000), false, "Nil width safe guard")

    -- shouldAutoEnableWebtoon checks
    local ok1, st1 = KaleidoManga.shouldAutoEnableWebtoon({ { w = 800, h = 6400 } })
    assert_eq(ok1, true, "Single long strip enables webtoon")
    assert_eq(st1.valid_pages, 1, "Single strip valid_pages=1")
    assert_eq(st1.webtoon_pages, 1, "Single strip webtoon_pages=1")

    -- Chapter with 1 normal cover + 7 tall strips -> 7/8 = 0.875 >= 0.6 -> true
    local webtoon_ch = { { w = 800, h = 1150 } }
    for _ = 1, 7 do table.insert(webtoon_ch, { w = 800, h = 3800 }) end
    local ok2, st2 = KaleidoManga.shouldAutoEnableWebtoon(webtoon_ch)
    assert_eq(ok2, true, "Cover + 7 tall strips enables webtoon")
    assert_eq(st2.webtoon_pages, 7, "7 webtoon pages counted")

    -- Standard manga with 19 normal pages + 1 tall 4-koma bonus -> 1/20 = 0.05 < 0.6 -> false
    local manga_vol = { { w = 700, h = 1900 } }
    for _ = 1, 19 do table.insert(manga_vol, { w = 1000, h = 1448 }) end
    local ok3, st3 = KaleidoManga.shouldAutoEnableWebtoon(manga_vol)
    assert_eq(ok3, false, "Standard manga volume does not trigger webtoon")
    assert_eq(st3.valid_pages, 20, "All 20 pages counted")

    -- Empty / nil / invalid dims -> false
    local ok4 = KaleidoManga.shouldAutoEnableWebtoon({})
    assert_eq(ok4, false, "Empty list returns false")
    local ok5 = KaleidoManga.shouldAutoEnableWebtoon(nil)
    assert_eq(ok5, false, "Nil list returns false")
    local ok6 = KaleidoManga.shouldAutoEnableWebtoon({ { w = 0, h = 3000 } })
    assert_eq(ok6, false, "Zero-width dim ignored")
end)

run_test("ReaderManga: Webtoon <-> Manga Mode toggle/restore & onReaderReady auto-detection", function()
    local saved_settings = _G.G_reader_settings
    local stub_mods = {
        "device", "dispatcher", "ui/event", "ui/widget/container/inputcontainer",
        "ui/widget/notification", "ui/uimanager", "gettext", "ffi/util",
        "apps/reader/modules/readermanga",
    }
    local saved_mods = {}
    for _, m in ipairs(stub_mods) do saved_mods[m] = package.loaded[m] end

    local global_store = { preader_auto_webtoon = true, manga_split_spreads = true }
    _G.G_reader_settings = {
        readSetting = function(_, k) return global_store[k] end,
        saveSetting = function(_, k, v) global_store[k] = v end,
        isTrue = function(_, k) return global_store[k] == true end,
        nilOrTrue = function(_, k) return global_store[k] ~= false end,
    }

    local registered_actions = {}
    local notifications = {}
    package.loaded["device"] = {
        hasColorScreen = function() return true end,
        hasKaleidoWfm = function() return true end,
    }
    package.loaded["dispatcher"] = {
        registerAction = function(_, id, def) registered_actions[id] = def end,
    }
    package.loaded["ui/event"] = {
        new = function(_, name, ...) return { name = name, args = { ... } } end,
    }
    package.loaded["ui/widget/container/inputcontainer"] = {
        extend = function(_, tbl)
            local cls = tbl or {}
            cls.__index = cls
            function cls:new(o)
                o = setmetatable(o or {}, cls)
                if o.init then o:init() end
                return o
            end
            return cls
        end,
    }
    package.loaded["ui/widget/notification"] = {
        notify = function(_, msg) table.insert(notifications, msg) end,
    }
    package.loaded["ui/uimanager"] = { setDirty = function() end }
    package.loaded["gettext"] = function(s) return s end
    package.loaded["ffi/util"] = {
        template = function(fmt, a) return tostring(fmt):gsub("%%1", tostring(a)) end,
    }
    package.loaded["apps/reader/modules/readermanga"] = nil

    local ok, err = pcall(function()
        local ReaderManga = require("apps/reader/modules/readermanga")

        local function makeDocConfig(initial)
            local s = {}
            for k, v in pairs(initial or {}) do s[k] = v end
            return {
                store = s,
                has = function(_, k) return s[k] ~= nil end,
                isTrue = function(_, k) return s[k] == true end,
                readSetting = function(_, k) return s[k] end,
                saveSetting = function(_, k, v) s[k] = v end,
                delSetting = function(_, k) s[k] = nil end,
            }
        end

        local function makeHarness(page_dims, doc_cfg)
            local event_order = {}
            local view = {
                page_scroll = false,
                zoom_mode = "page",
                page_gap = { height = 8 },
                state = { drawn = true },
                dialog = {},
            }
            local paging = {
                manga_split_spreads = false,
                manga_spread_mode = "split",
                setMangaSplitSpreads = function(self_p, v)
                    self_p.manga_split_spreads = v and true or false
                end,
            }
            local zooming = {
                zoom_mode = "page",
                setZoomMode = function(self_z, mode)
                    self_z.zoom_mode = mode
                    view.zoom_mode = mode
                    table.insert(event_order, "zoom:" .. mode)
                end,
            }
            local doc = {
                info = { has_pages = true, number_of_pages = #page_dims },
                configurable = { zoom_direction = 7, writing_direction = 0, page_scroll = 0, trim_page = 3 },
                getNativePageDimensions = function(_, p) return page_dims[p] end,
            }
            local ui = {
                paging = paging,
                zooming = zooming,
                doc_settings = doc_cfg,
                handleEvent = function(_, ev)
                    if ev.name == "SetScrollMode" then
                        view.page_scroll = ev.args[1] and true or false
                        table.insert(event_order, "scroll:" .. tostring(view.page_scroll))
                    elseif ev.name == "ToggleReadingOrder" then
                        view.inverse_reading_order = ev.args[1] and true or false
                        table.insert(event_order, "rtl:" .. tostring(view.inverse_reading_order))
                    end
                end,
            }
            local rm = ReaderManga:new{
                ui = ui,
                view = view,
                document = doc,
            }
            return rm, view, paging, zooming, doc, event_order
        end

        -- 0. Verify lazy dispatcher require (no top-level circular require on load)
        local rm_src_f = assert(io.open(preader_root .. "/frontend/apps/reader/modules/readermanga.lua", "r"))
        local rm_src = rm_src_f:read("*a")
        rm_src_f:close()
        assert_true(not rm_src:find('\nlocal%s+Dispatcher%s*=%s*require%(["\']dispatcher["\']%)'),
            "readermanga.lua must not require('dispatcher') at top-level")
        assert_true(not rm_src:find("\\u{"),
            "readermanga.lua must not use Lua 5.3 \\u{} escapes")

        -- 1. Dispatcher action wiring
        local normal_dims = { { w = 1000, h = 1448 }, { w = 1000, h = 1448 } }
        local cfg1 = makeDocConfig({})
        local rm, view, paging, zooming, doc, order = makeHarness(normal_dims, cfg1)
        assert_true(registered_actions.preader_toggle_webtoon_mode ~= nil, "Dispatcher preader_toggle_webtoon_mode registered")
        assert_eq(registered_actions.preader_toggle_webtoon_mode.event, "ToggleWebtoonMode", "Dispatcher event is ToggleWebtoonMode")

        -- 2. Start in Manga Mode -> toggle Webtoon Mode ON -> toggle Webtoon Mode OFF restores Manga Mode!
        rm:setMangaMode(true)
        assert_eq(rm.manga_mode, true, "Manga mode enabled")
        assert_eq(paging.manga_split_spreads, true, "Spread split enabled in manga mode")
        assert_eq(view.page_scroll, false, "Scroll disabled in manga mode")
        assert_eq(zooming.zoom_mode, "page", "Fit-page in manga mode")

        for i = #order, 1, -1 do order[i] = nil end
        rm:onToggleWebtoonMode()
        assert_eq(rm.webtoon_mode, true, "Webtoon mode ON")
        assert_eq(rm.manga_mode, false, "Manga mode suspended while webtoon active")
        assert_eq(zooming.zoom_mode, "pagewidth", "Webtoon uses fit-width")
        assert_eq(view.page_scroll, true, "Webtoon enables continuous scroll")
        assert_eq(doc.configurable.page_scroll, 1, "doc.configurable.page_scroll = 1")
        assert_eq(doc.configurable.trim_page, 3, "doc.configurable.trim_page = 3")
        assert_eq(paging.manga_split_spreads, false, "Spread split disabled during webtoon")
        assert_eq(view.page_gap.height, 0, "Seamless 0px page gap in webtoon mode")
        -- Verify fit-width applied BEFORE scroll mode (prevents KOReader warning popup)
        local zi, si
        for i, ev in ipairs(order) do
            if ev == "zoom:pagewidth" then zi = i end
            if ev == "scroll:true" then si = i end
        end
        assert_true(zi and si and zi < si, "setZoomMode('pagewidth') must run before SetScrollMode(true)")

        -- Exit Webtoon Mode -> cleanly restores prior Manga Mode, spread split, zoom, scroll, and gap!
        rm:onToggleWebtoonMode()
        assert_eq(rm.webtoon_mode, false, "Webtoon mode OFF")
        assert_eq(rm.manga_mode, true, "Prior Manga mode restored")
        assert_eq(paging.manga_split_spreads, true, "Prior spread split restored")
        assert_eq(zooming.zoom_mode, "page", "Prior zoom_mode restored")
        assert_eq(view.page_scroll, false, "Prior page_scroll restored")
        assert_eq(view.page_gap.height, 8, "Prior page_gap.height restored")

        -- 3. Webtoon ON -> directly enable Manga Mode -> cleanly exits Webtoon & restores page_gap
        rm:setWebtoonMode(true)
        assert_eq(rm.webtoon_mode, true, "Webtoon re-enabled")
        assert_eq(view.page_gap.height, 0, "Gap 0 in webtoon")
        rm:setMangaMode(true)
        assert_eq(rm.webtoon_mode, false, "Manga mode exits webtoon mode")
        assert_eq(rm.manga_mode, true, "Manga mode active")
        assert_eq(view.page_gap.height, 8, "Gap restored when switching Webtoon -> Manga")

        -- 4. Auto-detect Webtoon in onReaderReady
        local strip_dims = {
            { w = 800, h = 1100 }, -- cover
            { w = 800, h = 4200 },
            { w = 800, h = 3900 },
            { w = 800, h = 4500 },
        }
        local cfg_wt = makeDocConfig({})
        local rm2, view2, paging2, zooming2 = makeHarness(strip_dims, cfg_wt)
        rm2:onReadSettings(cfg_wt)
        rm2:onReaderReady()
        assert_eq(rm2.webtoon_mode, true, "Auto-detected webtoon enabled in onReaderReady")
        assert_eq(zooming2.zoom_mode, "pagewidth", "Auto-detected webtoon uses pagewidth")
        assert_eq(view2.page_scroll, true, "Auto-detected webtoon enables scroll")
        assert_eq(paging2.manga_split_spreads, false, "Auto-detected webtoon disables spread split")

        -- User disables Webtoon -> override persisted -> re-opening does NOT re-enable
        rm2:setWebtoonMode(false)
        assert_eq(cfg_wt.store.webtoon_mode, false, "User override webtoon_mode=false persisted")
        local rm3 = makeHarness(strip_dims, cfg_wt)
        rm3:onReadSettings(cfg_wt)
        rm3:onReaderReady()
        assert_eq(rm3.webtoon_mode, false, "Explicit webtoon_mode=false override respected on reopen")

        -- Global preader_auto_webtoon = false prevents auto-detection on fresh doc
        global_store.preader_auto_webtoon = false
        local cfg_fresh = makeDocConfig({})
        local rm4 = makeHarness(strip_dims, cfg_fresh)
        rm4:onReadSettings(cfg_fresh)
        rm4:onReaderReady()
        assert_eq(rm4.webtoon_mode, false, "preader_auto_webtoon=false disables auto-detection")
        global_store.preader_auto_webtoon = true

        -- 5. Exercise addToMainMenu & every submenu builder / text_func (catches `_` gettext shadowing!)
        local menu_items = {}
        rm:addToMainMenu(menu_items)
        assert_true(menu_items.preader_manga ~= nil, "preader_manga menu registered")
        local sub = menu_items.preader_manga.sub_item_table
        assert_true(type(sub) == "table" and #sub >= 10, "preader_manga has menu entries")
        for __, entry in ipairs(sub) do
            if type(entry.text_func) == "function" then
                local txt = entry.text_func()
                assert_true(type(txt) == "string" and #txt > 0, "text_func returns non-empty string")
            end
            if type(entry.sub_item_table) == "table" then
                assert_true(#entry.sub_item_table >= 2, "submenu populated")
                for __, child in ipairs(entry.sub_item_table) do
                    assert_true(type(child.text) == "string" and #child.text > 0, "submenu item text is string")
                    if type(child.checked_func) == "function" then
                        child.checked_func()
                    end
                end
            end
        end

        -- Normal manga doc does not trigger auto-webtoon
        local cfg_norm = makeDocConfig({})
        local rm5 = makeHarness(normal_dims, cfg_norm)
        rm5:onReadSettings(cfg_norm)
        rm5:onReaderReady()
        assert_eq(rm5.webtoon_mode, false, "Normal manga doc must not trigger auto-webtoon")
    end)

    _G.G_reader_settings = saved_settings
    for _, m in ipairs(stub_mods) do package.loaded[m] = saved_mods[m] end
    if not ok then error(err) end
end)

--------------------------------------------------------------------------------
-- 11. LuaJIT syntax & bytecode (`luajit -bl`) check on all owned Lua files
--------------------------------------------------------------------------------
local owned_files = {
    "frontend/ui/kaleido_manga.lua",
    "frontend/apps/reader/modules/readermanga.lua",
    "frontend/apps/reader/modules/readerpaging.lua",
    "frontend/apps/reader/modules/readerzooming.lua",
    "frontend/apps/reader/modules/readerview.lua",
    "frontend/apps/reader/modules/readerhinting.lua",
    "frontend/document/document.lua",
    "frontend/document/doccache.lua",
    "frontend/apps/reader/modules/readerhighlight.lua",
    "frontend/apps/reader/readerui.lua",
}

for _, rel in ipairs(owned_files) do
    run_test("syntax & bytecode check (loadfile + luajit -bl): " .. rel, function()
        local full_path = preader_root .. "/" .. rel
        local fn, err = loadfile(full_path)
        assert_true(fn ~= nil, "Syntax error in " .. full_path .. ": " .. tostring(err))
        local cmd = string.format("luajit -bl %q >/dev/null 2>&1", full_path)
        local rc = os.execute(cmd)
        assert_true(rc == 0 or rc == true, "luajit -bl failed on " .. full_path)
    end)
end

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
