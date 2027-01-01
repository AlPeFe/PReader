# PReader v3.1 — Kobo Clara Colour Manga Edition

**PReader** is a fast, hardened, manga-first fork of [KOReader](https://github.com/koreader/koreader) engineered specifically for the **Kobo Clara Colour** (MediaTek MT8113T dual-core ARM, 512 MB RAM, 6" 1072×1448 Kaleido 3 E-Ink panel) with a built-in **Visual Cover Library**, supercharged **Komga** manga client (streaming + bulk downloads + Read Lists), **Webtoon** mode, and **native Spanish (`es`) UI**.

## New in v3.1

- **3×2 cover grid** in both the Visual Library and Komga: six large covers per page.
- **SQLite3 library index** sized for 40,000+ files, updated incrementally by a background scan.
- **Text search and filter** in every Library and Komga list, ignoring case and accents. A chip shows the active filter; tap it to clear.
- **Cover-first Komga hub**: "Continue reading" card with its cover on top, everything else one tap away. Closing a chapter opened from Komga returns to the hub.
- **One-page menus**: each main menu tab fits on a single page in the default setup.
- **Downloading ahead is now opt-in** (Komga → Settings → Reading), because the screen does not respond while a chapter downloads.

## What makes PReader different on Kobo Clara Colour

### 1. Visual Cover Library — *Biblioteca Visual* (`plugins/library.koplugin`, v3.1)
Enabled by default and pinned at the top of the Main menu (`preader_library`) — engineered for **40,000+ local files** on 512 MB RAM:
- **Multi-Folder Sources**: Add arbitrary folders (e.g. `/mnt/onboard/Libros`, `/mnt/onboard/Manga`, `/mnt/onboard/Komga`) tagged as `Auto` (CBZ/CBR/CB7/CBT → Manga; EPUB/PDF/MOBI/AZW3/FB2/DJVU → Books), `Books`, or `Manga`, plus optional `open_on_startup` / `start_with = "library"`.
- **Smart Fuzzy Manga Series Grouper**: Collapses tens of thousands of inconsistently named chapters and volumes into single sorted **Series Cards**:
  - Optional lightweight `ComicInfo.xml` parsing (`<Series>`, `<Volume>`, `<Number>`, `<Title>`).
  - Normalizes scanlation brackets, language/edition/year tags, Mihon 6-hex chapter hashes, Syncthing conflict suffixes, macrons/diacritics, and Romaji/English folder-filename pairs while keeping distinct sequels separate.
  - Natural `(volume, chapter, extra)` sorting inside every Series Card (`Vol. 1`, `Vol. 2`, `Cap. 10`, `Cap. 10.5`, `Extra`) — grouping 40,000 files in ~1 second in LuaJIT.
- **Incremental SQLite3 Index & Progress**: Keyed by `(path, mtime, size)` in `<settingsDir>/preader_library_index.sqlite3` (plain-text `.tsv` fallback where SQLite is missing; the old Lua index is imported once), reading `.sdr` progress strictly via `DocSettings`.
- **Bounded LRU Cover Cache & Visual Browser**: 3×2 color cover grid & list views, filter tabs (**Todo / Libros / Manga / Leyendo**, plus *No leídos* and *Terminados* in the menu), text search, sort (*Reciente / Título / Progreso / Añadido*), `SeriesView` with 1-tap **Continue Reading** hero, and Dispatcher actions `preader_open_library` & `preader_scan_library`.

### 2. Hybrid Kaleido 3 Manga & Webtoon Engine (v3.0)
- **Webtoon / Vertical Strip Mode (`preader_auto_webtoon`, `preader_toggle_webtoon_mode`)**:
  - Pure aspect-ratio detector (`isWebtoonPage` ≥ 2.1, `shouldAutoEnableWebtoon`) auto-enables Webtoon Mode for vertical strips (toggleable in `ReaderManga`).
  - Sets fit-width (`pagewidth`), seamless 0 px continuous vertical scroll, preserves Kaleido 3 color saturation boost (`1.28×`+) across color strips without excessive full flashes mid-scroll, and cleanly saves/restores your previous Manga Mode & spread-split state on exit.
- **Per-Page Color & Ink Classifier**: Ultra-fast LuaJIT FFI pixel scanner (BGRA-aware) classifies each manga page as pure B&W vs. Color and measures ink darkness and screentone density.
- **True 300 PPI B&W / 150 PPI Color Switching**:
  - Pure B&W manga pages render without `CFA_EINK_G2` / `GLRC16` softening — crisp 300 PPI `GLR16` (REAGL) with zero per-page flash.
  - Color covers and color chapters automatically engage Kaleido 3 color dithering (`GCC16` + `CFA_EINK_G2`) plus configurable **color-only saturation boost** (default `1.28×`) without ever washing out B&W line art.
- **Adaptive Manga Black-Level & White-Point LUT Contrast (`preader_manga_contrast_preset`)**: Cached 256-entry LuaJIT FFI lookup table (~0.29 ms/page at 1072×1448) applied on compacted B&W `TYPE_BB8` tiles to push washed-out paper backgrounds to pure white and deepen faded gray ink to jet-black. Presets: `off`, `subtle`, `crisp` (default), `deep_ink` — plus Dispatcher action `preader_cycle_manga_contrast`.
- **Fast FFI Smart Margin Auto-Crop (`preader_smart_margin_crop`)**: Sub-millisecond LuaJIT FFI border scanner (<0.3 ms/page, zero `k2pdfopt`/Leptonica overhead) trimming uniform white/black scan borders with safety padding, dust-speck noise tolerance, and minimum-content guards. Toggle via `ReaderManga` or Dispatcher action `preader_toggle_smart_margin_crop`.
- **4× RAM B&W Tile Compaction & Zero-Copy MuPDF Render**: Pure B&W 32bpp renders (`6.2 MB`) compact in-place to 8bpp `TYPE_BB8` (`1.55 MB`), quadrupling cache capacity on 512 MB RAM; uses `page:draw_new()` directly with `DocCache:memoryPressureCheck()`.
- **Edge-Preserving Anti-Rainbow Screentone Filter & Smart Ghost-Busting Refresh**: ~3 KB FFI diagonal moiré suppressor targeting Kaleido 3 45°/135° halftone rainbows + clean `"full"` refreshes only when entering/leaving color or heavy black splash pages.
- **Double-Page Spread Handling (`manga_spread_mode` & `preader_spread_indicator`)**: **Split in Portrait** (`"split"`, default, with `1/2 ◀` / `2/2 ▶` RTL or `1/2 ▶` / `2/2 ◀` LTR corner indicator) or **Auto-Rotate to Landscape** (`"rotate"`), plus Dispatcher action `preader_toggle_spread_mode`.
- **Bidirectional Prefetch + Dual-Core Hint Burst & Slim Boot**: Pre-renders `page+1..page+2` AND keeps `page-1` cached inside a single MT8113T dual-core CPU burst (`CanvasContext:enableCPUCores(2)` → `(1)`) with `no_side_effects = true` on `ReaderZooming:getZoom()`, and disables 21 unused/dev plugins at first boot.

### 3. Built-in Supercharged Komga Manga Extension (`plugins/komga.koplugin`, v3.1)
Enabled by default — no external plugin hunting required:
- **On-Demand Page Streaming (Read Without Downloading!)**:
  - 1-tap **Read online** (*Leer en línea*) directly from Series or Chapter action menus (`page_streamer.lua` + `stream_reader.lua`).
  - Streams `/api/v1/books/{id}/pages/{n}` with automatic `?convert=jpeg|png` for AVIF/HEIF/JXL/WebP compatibility on Kobo, bounded LRU disk cache (`<cacheDir>/komga_stream/`, default 32 MB / 40 pages), 2–3 page prefetch, RTL/LTR navigation, 1-tap **Download** fallback, and two-way Komga read-progress sync.
- **Full Komga Read Lists (*Listas de lectura*)**:
  - Browse **Read lists** from the Komga hub with cover thumbnails and preserved list order, or long-press any Read List to bulk-download **All** or **Unread** chapters with the storage guardrail.
- **Series Subscriptions + 1-Tap Sync All**:
  - Long-press any series to **Subscribe / Unsubscribe**, then tap **Sync subscriptions** (or Dispatcher action `komga_sync_subscriptions`) to pull new unread chapters across every subscribed series, run optional finished-chapter cleanup, and auto-disable Wi-Fi on completion.
- **Smart Continue Reading Hero (Online & 100% Offline) & Progress Visuals**:
  - Top Hub **Continue Reading** hero resumes local/offline chapters (auto-advancing to the next downloaded chapter) or falls back to Komga Keep Reading / On Deck when online; grid and list views show reading progress and unread counts.
- **Multi-Server Profiles, Cloudflare Zero Trust, Live Speed & Storage Guardrail**:
  - 1-tap switching between saved server profiles (`Home LAN` + `Remote HTTPS`) with masked `CF-Access-Client-Id` & `CF-Access-Client-Secret` headers.
  - Four-line download popup with chapter, percentage and speed, low-storage pre-flight guardrail (`min_free_space_mb`, default `100 MB`), atomic `.part` + CBZ magic verification, exponential-backoff retry, and native Spanish UI.

### 4. Native Spanish (`es`) Interface Overlay (v3.0)
- Zero-overhead `frontend/ui/preader_i18n.lua` hooked into `frontend/gettext.lua` translates all custom PReader, `ReaderManga`/Webtoon, `Komga`, and `Biblioteca Visual` strings whenever the device language is Spanish (`es`, `es_ES`, `es_MX`, …), while preserving upstream `.mo` translations for all other languages.
- Dedicated native Spanish Quickstart Guide in `frontend/ui/quickstart.lua`.

### 5. Security Hardening
- **Strict TLS Verification & Redirect Hardening**: `ssl.https` and `httpasync` verify peer certificates (`verify = "peer"`) against `data/ca-bundle.crt` with TLS 1.2+ options, block HTTPS→HTTP redirect downgrades, and strip sensitive headers (`Authorization`, `Cookie`, `Proxy-Authorization`, `X-API-Key`, `X-Auth-Key`, `CF-Access-Client-Secret`, `CF-Access-Client-Id`) on cross-origin redirects. Explicit opt-in toggle in Komga for self-signed LAN servers.
- **Sandboxed Loaders Everywhere**: `LuaSettings:open()`, `library_index.lua`, `cover_cache.lua`, and `page_streamer.lua` use text-only sandboxed `loadfile(path, "t", {})` + `setfenv` + bytecode (`0x1B`) rejection (zero unsandboxed `dofile`).
- **Crash-Log Sanitization on FAT32 `/mnt/onboard`**: POSIX-clean `platform/kobo/koreader.sh` redacts `X-API-Key`, `Authorization`, `CF-Access-Client-Secret`, `CF-Access-Client-Id`, and `user:pass@` URLs before displaying or persisting `crash.log`.
- **Zip Slip & Path Traversal Protection**: Containment and symlink checks in `tools/build-kobo-clara-colour.py`, `library.koplugin/lib_common/pathutil.lua`, and `komga.koplugin/common/pathutil.lua` (FAT32 reserved names, `..` rejection, UTF-8 byte-length clamping, allowlisted cache keys).
- **Credential Hygiene & Reduced Attack Surface**: `httpinspector`/`SSH`/`terminal` disabled by default (`httpinspector` bound to `127.0.0.1`), HTTPS-only PReader OTA endpoint, case-insensitive header & URL redaction, and masked secret dialogs.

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
4. Open **Biblioteca Visual** to add your local Books/Manga folders, or **Komga Manga** to stream & bulk-download from Komga!

### Option B: 1-Click Launch with KFMon
1. Extract the ZIP into `/mnt/onboard/.adds/` — this installs `/mnt/onboard/.adds/kfmon/config/preader.ini` (`reboot_on_exit=false` returns cleanly to Nickel).
2. Copy `/mnt/onboard/.adds/preader.png` to `/mnt/onboard/preader.png` so Nickel indexes the PReader icon.
3. Safely eject your Kobo and tap the **PReader** icon in Nickel.

### Option C: Drop-in replacement (`--mode drop-in`)
Build with `--mode drop-in` to target `/mnt/onboard/.adds/koreader/` directly (both `nm/preader` and `kfmon/config/preader.ini` are adapted automatically).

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
luajit spec/preader/test_library.lua .
```

## License & Attribution

PReader is free and open-source software licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** — see [COPYING](COPYING).

- Forked from [KOReader](https://github.com/koreader/koreader) (AGPL-3.0).
- `plugins/komga.koplugin` draws architectural inspiration from [JimDBh/kokomga.koplugin](https://github.com/JimDBh/kokomga.koplugin) (MIT) and [akamuraasai/koreader-komga](https://github.com/akamuraasai/koreader-komga) (AGPL-3.0).
