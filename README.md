# HaloConvert

<p align="center">
  <strong>A ~2.6 MB 100% Native macOS Radial File Converter, Watermark Cleaner & Checksum Utility</strong><br/>
  Pure Swift / SwiftUI / AppKit · Zero Python Dependencies · Completely Offline
</p>

<p align="center">
  <strong>English</strong> | <a href="./README_CN.md">简体中文</a>
</p>

---

## Highlights

- **Frosted-Glass Multi-Ring Radial Halo & Concentric Info Ring**:
  - Hold `⌥ Option` (customizable) and left-click any file or multi-selected files in Finder/Desktop — or simply **drag & drop files onto the menu bar icon** — to summon a zero-focus-stealing radial menu. Preserves native Finder `Option + Drag` copy and multi-select gestures.
  - **Center File Identity Hub & Outer Info Halo**: The center hub displays real macOS icons, EXIF-oriented image thumbnails, or a Finder-style stacked multi-file badge. Hovering the center blooms a **concentric outer info halo** on Ring 2's track (curved arc ribbon for a single file, segmented frosted-glass petals for multi-select) with **zero occlusion of Ring 1**, fading out smoothly the instant you move into the action petals.
- **100% Local & Private**: All conversions, watermark cleaning, OCR, and cryptographic hashing run locally on your Mac. No cloud uploads, no bundled Python runtimes, ~2.6 MB compressed Universal DMG.
- **Apple macOS HIG Native UI & Live i18n**: System Settings–style 3-tab Preferences, clean Control Center–style menu bar popover, floating always-on-top checksum verifier, full Light/Dark mode support, and instant **English / Simplified Chinese** switching without restart.
- **Systems-Grade Reliability & Hardening**: Dedicated background `CGEventTap` thread (never stalls mouse input), sleep/wake auto-recovery, `flock` + `O_CLOEXEC` single-instance lock, `POSIX_SPAWN_CLOEXEC_DEFAULT` + `poll()` 4 MB-capped pipe draining, bounded concurrency queue, APFS case-insensitive path reservations with atomic commits/rollback, FFmpeg `-protocol_whitelist file` SSRF guard, and a monotonic-clock dual-signal **CPU + Output-Growth Stall Watchdog** so huge 200+ MB Office docs or multi-hour videos never get killed prematurely.

---

## Supported Conversions & Tools

### 1. Images (`PNG / JPG / JPEG / WebP / HEIC / HEIF / BMP / TIFF / GIF / ICO`)
- **Single Image**: Convert to `JPG`, `PNG`, `WebP` (if supported by system or `cwebp`, else `TIFF`), `HEIC` (with sRGB software fallback), `BMP`, `ICO`; export to `A4 PDF` or `Original-Size PDF` (`/DCTDecode` passthrough, zero bloat).
- **Multi-Selected Images**: Merge to PDF (`Fit A4` / `Exact Size`), Batch Convert Format (auto-creates subfolder), or Stitch Long Image (`Vertical` / `Horizontal` two-pass streaming with 48 MP OOM cap).

### 2. PDF (`.pdf`)
- **To Images**: Export pages to `PNG`, `JPG`, `WebP/TIFF`, `BMP`, or **Single Stitched Long Image**. Preserves full sRGB color fidelity across all quality presets, respects `.cropBox` & 90°/270° rotation, writes accurate physical DPI metadata, and auto-detects scanned PDF native DPI (**never upscales**).
- **Compress PDF**: Dual-channel engine (`QuartzFilter` vector preservation + strict monochrome-aware `/DCTDecode` resampling) with verified page count & anti-bloat guard.
- **3-Layer Hybrid Watermark Removal**:
  1. Removes `/Watermark` and watermark `/Stamp` annotations.
  2. Losslessly strips vector content-stream watermarks (`/Artifact /Watermark`, watermark OCG layers, rotated/low-alpha Form XObjects, tiling patterns, slanted text) with per-page `/Resources` scoping.
  3. Smart raster image watermark cleaner for screenshot/scanned PDFs — removes light watermarks while preserving dark text anti-aliasing, colored accents, gray table headers, and 1 px gridlines.
- **Extract Text**: Export to `Markdown` or `TXT` with automatic **Apple Vision OCR** for scanned pages (Chinese & English).
- **Merge PDFs**: Select multiple PDFs → one-click leaf merge.

### 3. Documents (`DOCX / DOC / RTF / Markdown`)
- **Word ↔ PDF (3 User-Selectable Engines in Settings)**:
  1. **Smart Headless (Default)**: Uses silent headless `LibreOffice` with isolated per-task profiles if installed (one-click transparent Terminal installer or website link), falling back to built-in `AppKit TextKit` / structured native table reconstruction.
  2. **Microsoft Word (Opt-in)**: Uses Office Group Container staging (zero file-access modal prompts), serialized AppleScript automation, **clean final PDF export** (automatically hides/accepts Track Changes markup & gray comment margins on the temp copy without ever touching the original `.docx`), and **automatic 3-layer PDF watermark cleanup** before PDF → Word reflow.
  3. **Built-in Native Engine Only**: Zero external software. Includes pure-Swift OpenXML `<w:tbl>` table + merged-cell (`gridSpan` / `vMerge`) reconstruction and slanted watermark filtering.
- **Word → Images / Markdown / TXT** & **Markdown → PDF / Long Image / Word / HTML** (with XSS `href` scheme sanitization).

### 4. Video & Audio
- **Zero-Dependency Native (`MOV / MP4 / M4V`)**: Convert to `MP4` (Original / 1080p / 720p), `GIF` (up to 30s, OOM-capped), or extract `M4A` via macOS `AVFoundation`.
- **Optional FFmpeg Engine (`MKV / TS / M2TS / FLV / AVI / WebM / WMV`)**:
  - **Original (Fast Remux)**: Lossless `-c copy` container remux with TS timestamp repair — converts gigabyte `.mkv` / `.ts` files to `.mp4` in seconds.
  - **Balanced (1080p Universal H.264)**: Keeps 1080p clarity with even-dimension scaling; uses macOS `h264_videotoolbox` hardware acceleration for high-bitrate videos and falls back smoothly to `libx264 veryfast`.
  - **Compact (720p HEVC)**: Hardware `hevc_videotoolbox` (`hvc1` tag) with automatic `libx264` fallback.
  - **Palette GIF & Audio Extraction**: High-clarity palette GIF + clean `M4A` / `MP3` audio extraction (`-map 0:a:0 -vn -sn -dn`).
  - Works with or without Homebrew: supports Terminal Homebrew install or direct no-`sudo` Mach-O binary import into `~/Library/Application Support/HaloConvert/bin/ffmpeg`.

### 5. File Checksums (Any Single File: `.dmg`, `.zip`, `.iso`, `.pkg`, etc.)
- Single-pass 1 MB streaming computation of **MD5, SHA-1, SHA-256, SHA-512** via Apple `CryptoKit` (with regular-file validation to reject FIFO/device nodes).
- Floating non-activating **always-on-top** HIG verification window with per-row Copy, Copy All, Done-and-Copy, `Esc` pure Close, uppercase/lowercase toggle, and an instant **Paste Official Checksum to Verify** comparator.

---

## Installation

### Download Prebuilt Universal DMG (Apple Silicon & Intel)
1. Download the latest `HaloConvert-*-macOS-universal.dmg` (and optional `.sha256`) from [GitHub Releases](../../releases).
2. Open the DMG and drag **HaloConvert.app** into **Applications**.
3. **First Launch (Unsigned / Ad-hoc Open-Source Build)**:
   If macOS Gatekeeper warns that the developer cannot be verified, right-click **HaloConvert.app** → **Open**, or run:
   ```bash
   xattr -cr /Applications/HaloConvert.app
   ```
4. Grant **Accessibility** permission in `System Settings → Privacy & Security → Accessibility` to enable `⌥ Option + Click` in Finder (or drag files directly onto the menu bar icon without Accessibility permission).

---

## Build from Source

Requires macOS 11.0+ (works with full Xcode **or** pure Command Line Tools / Swift 5.3+).

```bash
# Build HaloConvert.app (auto-generates AppIcon.icns & copies .lproj localizations)
./scripts/build_app.sh

# Run full P0/P1/P2 boundary, security & end-to-end regression tests
./scripts/run_tests.sh

# Package compressed DMG + verifiable relative SHA-256 checksum
./scripts/build_dmg.sh
```

---

## Architecture

Strict unidirectional 5-module Swift Package decoupling:

```text
HaloCore  ◀──  HaloConverters (Image / PDF / Document / Media / Utility)
          ◀──  HaloEventMonitor (CGEventTap background thread + AX/Finder)
          ◀──  HaloRadialUI (Radial Halo / Concentric Info Ring / HUD / Checksum Panel)
          ◀──  HaloConvertApp (Menu Bar / HIG Settings / Coordinator)
```

---

## License

[MIT License](./LICENSE)
