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
-- 6. LuaJIT syntax/bytecode check on all created & modified Lua files
--------------------------------------------------------------------------------
local owned_files = {
    "frontend/ui/kaleido_manga.lua",
    "frontend/apps/reader/modules/readermanga.lua",
    "frontend/document/document.lua",
    "frontend/document/doccache.lua",
    "frontend/apps/reader/modules/readerview.lua",
    "frontend/apps/reader/modules/readerzooming.lua",
    "frontend/apps/reader/modules/readerpaging.lua",
    "frontend/apps/reader/modules/readerhighlight.lua",
    "frontend/apps/reader/readerui.lua",
}

for _, rel in ipairs(owned_files) do
    run_test("syntax check (loadfile): " .. rel, function()
        local full_path = preader_root .. "/" .. rel
        local fn, err = loadfile(full_path)
        assert_true(fn ~= nil, "Syntax error in " .. full_path .. ": " .. tostring(err))
    end)
end

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
