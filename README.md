# PReader — Kobo Clara Colour Manga Edition

**PReader** is a fast, hardened, manga-first fork of [KOReader](https://github.com/koreader/koreader) engineered specifically for the **Kobo Clara Colour** (MediaTek MT8113T dual-core ARM, 512 MB RAM, 6" 1072×1448 Kaleido 3 E-Ink panel) with a built-in, supercharged **Komga** bulk manga client.

## What makes PReader different on Kobo Clara Colour

### 1. Hybrid Kaleido 3 Manga Engine
- **Per-Page Color & Ink Classifier**: Ultra-fast LuaJIT FFI pixel scanner (BGRA-aware) classifies each manga page as pure B&W vs. Color and measures ink darkness and screentone density.
- **True 300 PPI B&W / 150 PPI Color Switching**:
  - Pure B&W manga pages render without `CFA_EINK_G2` / `GLRC16` softening — crisp 300 PPI `GLR16` (REAGL) with zero per-page flash.
  - Color covers and color chapters automatically engage Kaleido 3 color dithering (`GCC16` + `CFA_EINK_G2`) plus configurable **color-only saturation boost** (default `1.28×`) without ever washing out B&W line art.
- **4× RAM B&W Tile Compaction**: Pure B&W 32bpp renders (`6.2 MB` per page) are compacted in-place to 8bpp `TYPE_BB8` (`1.55 MB`), quadrupling page cache capacity on the Clara Colour's 512 MB RAM while keeping `DocCache` byte accounting exact.
- **Zero-Copy MuPDF Render & Anti-OOM Guardrails**: Uses MuPDF's `page:draw_new()` directly (eliminating a 6.2 MB duplicate allocation + memcpy every page turn), enforces `DocCache:memoryPressureCheck()` before allocations, and caps cache size cleanly for 512 MB devices.
- **Edge-Preserving Anti-Rainbow Screentone Filter**: Lightweight LuaJIT FFI diagonal moiré suppressor (~3 KB scratch memory, zero 43 MB FFT bloat) targeting Kaleido 3's 45°/135° CFA rainbow artifacts on fine manga halftones while preserving sharp black ink lines and text.
- **Smart Ghost-Busting Refresh**: Automatically triggers a clean `"full"` flash only when entering/leaving color pages or leaving heavy black splash pages — reducing routine flashes while keeping manga pages spotless.
- **Automatic Double-Page Spread Splitting**: Detects wide manga spreads (`w > h * 1.15`) in portrait mode and splits them into two crisp full-height halves in reading order (Right → Left for manga, Left → Right for western comics), with 1-tap toggle to view the full spread.
- **Faster Prefetching & Slim Boot**: Pre-renders 2 pages ahead (`DHINTCOUNT = 2`) with `ReaderZooming:getZoom()` side effects fixed, disables slow per-page `k2pdfopt` auto-crop by default, and disables 21 unused/dev plugins at first boot for instant startup.

### 2. Built-in Supercharged Komga Manga Extension (`plugins/komga.koplugin`)
Enabled by default — no external plugin hunting required:
- **Download Entire Manga Directly from Main Folders**: Long-press any Series in **All Series**, **Libraries**, **Collections**, **Recently Added**, or **Search** to download the **Entire Series**, **All Unread**, **Next N Unread**, or a **Chapter Range** with one tap — zero chapter-by-chapter navigation.
- **Multi-Series Batch Download**: Enable **Select Series** in any library/series/collection view, tap multiple manga series, and queue all of them in a single unattended download batch.
- **Crash-Proof Persistent Download Queue**:
  - Atomic `.part` streaming writes with `Content-Length` + CBZ ZIP magic (`PK\x03\x04`) verification and checked `os.rename`.
  - Survives Wi-Fi drops and reboots; automatic exponential-backoff retry, pause/resume, mid-chapter cancel, orphan `.part` cleanup.
  - Multi-format support (`.cbz`, `.cbr`, `.pdf`, `.epub`) plus optional server-side AVIF/HEIF/JXL → `.cbz` conversion.
  - Keeps Kobo awake during large batches and can **auto-disable Wi-Fi** when the queue completes to save battery.
- **Visual Grid & List UI + True Offline Mode**:
  - 3×3 color cover grid & rich list views with unread/downloaded badges and bounded LRU cover cache (with real disk eviction + `.cover.jpg` saved into series folders for native CoverBrowser).
  - Dedicated **Downloaded / Offline Library** opens instantly with Wi-Fi off.
  - Seamless **Next-Chapter** transitions, background prefetch of next N chapters, two-way read-progress sync (with offline dirty queue auto-flushing on reconnect), and automatic **Manga Mode** activation via Komga's `RIGHT_TO_LEFT` metadata.

### 3. Security Hardening
- **Strict TLS Verification by Default**: `ssl.https` and `httpasync` verify peer certificates (`verify = "peer"`) against `data/ca-bundle.crt` with TLS 1.2+ options, blocking HTTPS→HTTP redirect downgrades and stripping auth/cookie headers on cross-origin redirects. Explicit opt-in toggle in Komga for self-signed LAN servers.
- **Sandboxed Settings Loader**: `LuaSettings:open()` replaces unsandboxed `dofile` with text-only sandboxed `loadfile(path, "t", {})` + bytecode rejection, preventing arbitrary code execution via crafted `.sdr` metadata files.
- **Zip Slip & Path Traversal Protection**: Containment checks in dictionary/archive extraction, cloud downloads, and `komga.koplugin/common/pathutil.lua` (FAT32 reserved names, `..` rejection, UTF-8 byte-length clamping, allowlisted cover keys).
- **Shell Injection & Network Exposure Fixes**: Quoted paths in script execution, strict IPv4 validation in ping fallback, `chmod 755` on Kobo launcher, `httpinspector`/`SSH`/`terminal` disabled by default (and `httpinspector` restricted to `127.0.0.1`).
- **Credential Hygiene**: Case-insensitive header redaction (`X-API-Key`, `Authorization`, `Cookie`, `x-auth-key`), URL userinfo/query token redaction, masked password/API-key dialogs, and HTTPS-only PReader OTA endpoint so upstream plaintext HTTP OTA never overwrites PReader.

## Installing on Kobo Clara Colour

Check your Kobo Clara Colour firmware version (Settings → Device Information, or check `/mnt/onboard/.kobo/version`):
- **Firmware 4.x** (standard Kobo Clara Colour): use `PReader-kobo-clara-colour-fw4.zip`.
- **Firmware 5.x / 6.x** (Tolino / unified newer firmware): use `PReader-kobo-clara-colour-fw5.zip`.

### Side-by-side install with NickelMenu (Recommended)
1. Connect Kobo Clara Colour via USB and ensure [NickelMenu](https://pgaskin.net/NickelMenu/) is installed.
2. Extract the ZIP into `/mnt/onboard/.adds/` so you have `/mnt/onboard/.adds/preader/` and `/mnt/onboard/.adds/nm/preader`.
3. Safely eject your Kobo and tap **NickelMenu → PReader**.
4. Open **Tools → Komga Manga** (or **Search → Komga Manga**), configure your Komga server URL & API Key (or generate an API key via login), and long-press any series to download the whole manga!

## Building Kobo Clara Colour Packages Locally

```bash
python3 tools/build-kobo-clara-colour.py \
  --repo . \
  --base-zip /path/to/koreader-kobo-v2026.07.1.zip \
  --out dist/PReader-kobo-clara-colour-fw4.zip \
  --target kobo \
  --install-folder preader
```

## Running Tests

```bash
luajit spec/preader/test_core_security.lua .
luajit spec/preader/test_kaleido_manga.lua .
luajit spec/preader/test_komga.lua .
```

## License & Attribution

PReader is free and open-source software licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** — see [COPYING](COPYING).

- Forked from [KOReader](https://github.com/koreader/koreader) (AGPL-3.0).
- `plugins/komga.koplugin` draws architectural inspiration from [JimDBh/kokomga.koplugin](https://github.com/JimDBh/kokomga.koplugin) (MIT) and [akamuraasai/koreader-komga](https://github.com/akamuraasai/koreader-komga) (AGPL-3.0).
