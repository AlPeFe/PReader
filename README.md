# PReader v2.0 — Kobo Clara Colour Manga Edition

**PReader** is a fast, hardened, manga-first fork of [KOReader](https://github.com/koreader/koreader) engineered specifically for the **Kobo Clara Colour** (MediaTek MT8113T dual-core ARM, 512 MB RAM, 6" 1072×1448 Kaleido 3 E-Ink panel) with a built-in, supercharged **Komga** manga client.

## What makes PReader different on Kobo Clara Colour

### 1. Hybrid Kaleido 3 Manga Engine (v2.0)
- **Per-Page Color & Ink Classifier**: Ultra-fast LuaJIT FFI pixel scanner (BGRA-aware) classifies each manga page as pure B&W vs. Color and measures ink darkness and screentone density.
- **True 300 PPI B&W / 150 PPI Color Switching**:
  - Pure B&W manga pages render without `CFA_EINK_G2` / `GLRC16` softening — crisp 300 PPI `GLR16` (REAGL) with zero per-page flash.
  - Color covers and color chapters automatically engage Kaleido 3 color dithering (`GCC16` + `CFA_EINK_G2`) plus configurable **color-only saturation boost** (default `1.28×`) without ever washing out B&W line art.
- **Adaptive Manga Black-Level & White-Point LUT Contrast (`preader_manga_contrast_preset`)**: Cached 256-entry LuaJIT FFI lookup table (~0.29 ms/page at 1072×1448) applied on compacted B&W `TYPE_BB8` tiles to push washed-out paper backgrounds to pure white and deepen faded gray ink to jet-black on Kaleido 3 / Carta 1300. Presets: `off`, `subtle`, `crisp` (default), `deep_ink` — plus Dispatcher action `preader_cycle_manga_contrast`.
- **Fast FFI Smart Margin Auto-Crop (`preader_smart_margin_crop`)**: Sub-millisecond LuaJIT FFI border scanner (<0.3 ms/page, zero `k2pdfopt`/Leptonica overhead) that trims uniform white/black scan borders while preserving safety padding, dust-speck noise tolerance, and minimum-content guards so minimalist and splash pages are never over-cropped. Toggle in ReaderManga menu or via Dispatcher action `preader_toggle_smart_margin_crop`.
- **4× RAM B&W Tile Compaction**: Pure B&W 32bpp renders (`6.2 MB` per page) are compacted in-place to 8bpp `TYPE_BB8` (`1.55 MB`), quadrupling page cache capacity on the Clara Colour's 512 MB RAM while keeping `DocCache` byte accounting exact.
- **Zero-Copy MuPDF Render & Anti-OOM Guardrails**: Uses MuPDF's `page:draw_new()` directly (eliminating a 6.2 MB duplicate allocation + memcpy every page turn), enforces `DocCache:memoryPressureCheck()` before allocations, and caps cache size cleanly for 512 MB devices.
- **Edge-Preserving Anti-Rainbow Screentone Filter**: Lightweight LuaJIT FFI diagonal moiré suppressor (~3 KB scratch memory, zero 43 MB FFT bloat) targeting Kaleido 3's 45°/135° CFA rainbow artifacts on fine manga halftones while preserving sharp black ink lines and text.
- **Smart Ghost-Busting Refresh**: Automatically triggers a clean `"full"` flash only when entering/leaving color pages or leaving heavy black splash pages — reducing routine flashes while keeping manga pages spotless.
- **Double-Page Spread Handling (`manga_spread_mode` & `preader_spread_indicator`)**:
  - **Split in Portrait** (`"split"`, default): detects wide spreads (`w > h * 1.15`) in portrait mode and splits them into two full-height halves in reading order (RTL for manga, LTR for western comics), with a corner half indicator (`1/2 ◀` / `2/2 ▶` RTL, `1/2 ▶` / `2/2 ◀` LTR) and 1-tap full-spread toggle.
  - **Auto-Rotate to Landscape** (`"rotate"`): automatically rotates wide spreads to landscape and restores portrait on exit/next page. Switch via ReaderManga menu or Dispatcher action `preader_toggle_spread_mode`.
- **Bidirectional Prefetch + Dual-Core Hint Burst & Slim Boot**: Pre-renders `page+1..page+2` AND keeps `page-1` cached for instant backward flips, wraps uncached hints in a dual-core MT8113T CPU burst (`CanvasContext:enableCPUCores(2)` → `(1)`), passes `no_side_effects = true` on `ReaderZooming:getZoom()`, disables slow per-page `k2pdfopt` auto-crop by default, and disables 21 unused/dev plugins at first boot for instant startup.

### 2. Built-in Supercharged Komga Manga Extension (`plugins/komga.koplugin`, v2.0)
Enabled by default — no external plugin hunting required:
- **Series Subscriptions + 1-Tap Sync All**:
  - Long-press any series in Libraries, All Series, Collections, Recently Added, or Search to **★ Subscribe / Unsubscribe** (persisted across metadata clears).
  - Tap **★ Sync Subscriptions (Download New Chapters)** at the top of the Komga Home Hub — or trigger Dispatcher action `komga_sync_subscriptions` — to pull the latest chapters across every subscribed manga, queue all new unread chapters, run optional finished-chapter cleanup, and auto-disable Wi-Fi when done.
- **Smart Continue Reading Hero (Online & 100% Offline)**:
  - Prominent **Continue Reading** hero at the top of the Komga Home Hub finds your most recently read or in-progress downloaded manga with 1-tap resume (or auto-opens the next downloaded chapter offline), falling back to Komga Keep Reading / On Deck when online.
- **Rich Visual Progress Bars & Subscription Badges**:
  - 3×3 color cover grid & list views render dual-layer completion + download progress bars on series tiles/rows alongside `★` subscription badges and bounded LRU cover caching (with real disk eviction + `.cover.jpg` saved for native CoverBrowser).
- **Bulk & Multi-Series Downloads**:
  - Long-press any Series to download **Entire Series**, **All Unread**, **Next N Unread**, or a **Chapter Range** with one tap.
  - Enable **Select Series** to batch-queue multiple manga series in one unattended download run.
- **Live Speed (MB/s), ETA & Storage Guardrail**:
  - Real-time transfer speed and ETA during batch downloads (`[Series] Ch 14/87 — 68% — 4.1 MB/s — ETA 1m 40s`).
  - Automatic low-storage pre-flight guardrail (`min_free_space_mb`, default `100 MB`) before starting large multi-series downloads.
- **Multi-Server Profiles & Cloudflare Zero Trust Access**:
  - Save and switch between multiple server profiles (e.g., `Home LAN` + `Remote HTTPS`) in 1 tap.
  - Built-in support for `CF-Access-Client-Id` and `CF-Access-Client-Secret` headers — masked (`text_type = "password"`) in UI dialogs and strictly redacted in all logs.
- **Crash-Proof Persistent Download Queue & True Offline Mode**:
  - Atomic `.part` streaming writes with `Content-Length` + CBZ ZIP magic (`PK\x03\x04`) verification and checked `os.rename`.
  - Survives Wi-Fi drops and reboots with exponential-backoff retry, pause/resume, mid-chapter cancel, orphan `.part` cleanup, multi-format support (`.cbz`, `.cbr`, `.pdf`, `.epub`) + optional AVIF/HEIF/JXL → `.cbz` conversion, wake lock, and optional **auto-Wi-Fi-off** on completion.
  - Dedicated **Downloaded / Offline Library**, seamless **Next-Chapter** transitions, background prefetch, two-way offline-queued read-progress sync, and automatic **Manga Mode** activation via Komga's `RIGHT_TO_LEFT` metadata.

### 3. Security Hardening (v2.0)
- **Strict TLS Verification & Redirect Hardening**: `ssl.https` and `httpasync` verify peer certificates (`verify = "peer"`) against `data/ca-bundle.crt` with TLS 1.2+ options, block HTTPS→HTTP redirect downgrades, and strip sensitive headers (`Authorization`, `Cookie`, `Proxy-Authorization`, `X-API-Key`, `X-Auth-Key`, `CF-Access-Client-Secret`, `CF-Access-Client-Id`) on cross-origin redirects. Explicit opt-in toggle in Komga for self-signed LAN servers.
- **Sandboxed Settings Loader**: `LuaSettings:open()` replaces unsandboxed `dofile` with text-only sandboxed `loadfile(path, "t", {})` + bytecode (`0x1B`) rejection, preventing arbitrary code execution via crafted `.sdr` metadata files.
- **Crash-Log Sanitization on FAT32 `/mnt/onboard`**: `platform/kobo/koreader.sh` runs a POSIX `sh`/BusyBox-compatible sanitization pass before displaying crash tails or persisting `crash.log` (redacting `X-API-Key`, `Authorization`, `CF-Access-Client-Secret`, `CF-Access-Client-Id`, and `user:pass@` URL credentials).
- **Zip Slip & Path Traversal Protection**: Containment and symlink checks in `tools/build-kobo-clara-colour.py` (input extraction + post-build verification), archive extraction, and `komga.koplugin/common/pathutil.lua` (FAT32 reserved names, `..` rejection, UTF-8 byte-length clamping, allowlisted cover keys).
- **Shell Injection & Network Exposure Fixes**: Quoted paths in script execution, POSIX-clean Kobo launcher scripts (`sh -n`), `chmod 755` on launcher, `httpinspector`/`SSH`/`terminal` disabled by default (and `httpinspector` bound to `127.0.0.1`), and HTTPS-only PReader OTA endpoint.
- **Credential Hygiene**: Case-insensitive header redaction (`X-API-Key`, `Authorization`, `Cookie`, `x-auth-key`, `CF-Access-Client-Secret`, `CF-Access-Client-Id`), URL userinfo/query token redaction, and masked password/secret dialogs.

## Installing on Kobo Clara Colour

Check your Kobo Clara Colour firmware version (Settings → Device Information, or `/mnt/onboard/.kobo/version`):
- **Firmware 4.x** (standard Kobo Clara Colour): use `PReader-kobo-clara-colour-fw4.zip`.
- **Firmware 5.x / 6.x** (Tolino / unified newer firmware): use `PReader-kobo-clara-colour-fw5.zip`.

### Option A: Side-by-side install with NickelMenu (Recommended)
1. Connect Kobo Clara Colour via USB and ensure [NickelMenu](https://pgaskin.net/NickelMenu/) is installed.
2. Extract the ZIP into `/mnt/onboard/.adds/` so you have:
   - `/mnt/onboard/.adds/preader/`
   - `/mnt/onboard/.adds/nm/preader`
3. Safely eject your Kobo and tap **NickelMenu → PReader**.
4. Open **Tools → Komga Manga** (or **Search → Komga Manga**), configure your Komga server profile & API Key (and optional Cloudflare Access headers), and long-press any series to download or **★ Subscribe**!

### Option B: 1-Click Launch with KFMon
1. Extract the ZIP into `/mnt/onboard/.adds/` — this also installs `/mnt/onboard/.adds/kfmon/config/preader.ini` (with `reboot_on_exit=false` so exiting PReader returns cleanly to Nickel).
2. Copy `/mnt/onboard/.adds/preader.png` to `/mnt/onboard/preader.png` so Nickel indexes the PReader icon in your library.
3. Safely eject your Kobo and tap the **PReader** icon in Nickel to launch via KFMon.

### Option C: Drop-in replacement (`--mode drop-in`)
If you prefer replacing `/mnt/onboard/.adds/koreader/` directly, build with `--mode drop-in` (both `nm/preader` and `kfmon/config/preader.ini` are automatically updated to point to `/mnt/onboard/.adds/koreader/preader.sh`).

## Building & Verifying Kobo Clara Colour Packages Locally

```bash
# Side-by-side package (default: .adds/preader/ + nm/preader + kfmon/config/preader.ini + .sha256)
python3 tools/build-kobo-clara-colour.py \
  --repo . \
  --base-zip /path/to/koreader-kobo-v2026.07.1.zip \
  --out dist/PReader-kobo-clara-colour-fw4.zip \
  --target kobo \
  --mode side-by-side \
  --sha256-out dist/SHA256SUMS.txt

# Drop-in replacement package (.adds/koreader/)
python3 tools/build-kobo-clara-colour.py \
  --repo . \
  --base-zip /path/to/koreader-kobov5-v2026.07.1.zip \
  --out dist/PReader-kobo-clara-colour-fw5.zip \
  --target kobov5 \
  --mode drop-in

# Verify an already-built ZIP package (CRC, required files, exec bits, launcher configs, 0 Zip Slip)
python3 tools/build-kobo-clara-colour.py --verify-only dist/PReader-kobo-clara-colour-fw4.zip

# Run CI synthetic packaging + Zip Slip self-test (no upstream base zip needed)
python3 tools/build-kobo-clara-colour.py --verify-only --repo .
```

## Running Tests & Validation

```bash
sh -n platform/kobo/koreader.sh platform/kobo/preader.sh
python3 -m py_compile tools/build-kobo-clara-colour.py
python3 tools/build-kobo-clara-colour.py --verify-only --repo .
luajit spec/preader/test_core_security.lua .
luajit spec/preader/test_kaleido_manga.lua .
luajit spec/preader/test_komga.lua .
```

## License & Attribution

PReader is free and open-source software licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** — see [COPYING](COPYING).

- Forked from [KOReader](https://github.com/koreader/koreader) (AGPL-3.0).
- `plugins/komga.koplugin` draws architectural inspiration from [JimDBh/kokomga.koplugin](https://github.com/JimDBh/kokomga.koplugin) (MIT) and [akamuraasai/koreader-komga](https://github.com/akamuraasai/koreader-komga) (AGPL-3.0).
