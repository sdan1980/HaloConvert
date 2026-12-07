# Changelog / 更新日志

## [v1.0.1] - 2026-12-07

### English
- **Stability & Security Hardening (Full Codebase Audit Remediation)**:
  - **PDF Watermark Cleaner**: Fixed nested `q ... Q` depth tracking to prevent outer graphics blocks from wiping page body text; fixed inline `/ExtGState` parsing for both nested `<<` dictionaries and `/CA 1 /ca 0.2` key ordering; added overflow-safe image dimension checks and CRLF (`\r\n`) dictionary scanning; switched `CGContext` pixel buffers to self-managed `data: nil` to eliminate `-O` pointer-lifetime UB in JPEG (`DCTDecode`) cleaning and raster table detection; hoisted all 13 regex patterns to static constants and eliminated redundant pass-1 stream copies.
  - **Concurrency, Process Control & Memory Safety**: Made `ConverterRegistry` task startup and `runningGroup.enter()` atomic under `tokenLock`; unified `SafeProcessRunner.run` and `runWithWatchdog` onto a shared `spawnProcess()` path with instant `pipeDrain.abort()` on cancel; wrapped all `PDFKit` operations under `PDFUtilities.withPDFKitLock`; prevented `DocxNativeEngine.parseDocx` >50 MB Zip Bombs from falling back to `textutil`; fixed `renderRichDocumentToPDF` timeout `defer` race; added `OutputPathResolver.confirmOutputDirectory(_:)` and `HaloWordTemp` stale-temp cleanup; fixed `ProgressHUDController` zombie task resurrection and concurrent banner overwrite.
  - **Word / Video / Radial UI Polish & Performance**: Extended Microsoft Word PDF→Word open polling (`openPollLoops = 720`) to match large-file reflow timeouts; fixed `FinderSelectionReader` background query budget forwarding; made single-file curved arc text layout $O(N)$ and cached it in `RadialMenuViewModel`; deduplicated frosted-glass surfaces (`GlassSurface`), LibreOffice runners, OpenXML packaging, and FFmpeg argument builders; kept FFmpeg stall countdown visible mid-progress; added cancellation token propagation to `wordToText` / `mdToImage` and avoided double-opening PDFs in `toImages`; fixed live bilingual refresh for main menu & Preferences title, relative time (`< 60s`), `LibreOffice` status pill, `12pt` drag subtitle, and expanded CI `XCTest` & local regression coverage.

### 简体中文
- **全仓深度审计修复与系统稳定性加固**：
  - **PDF 三层去水印引擎**：修复嵌套 `q ... Q` 深度追踪防止外层块误清正文；修复内联 `/ExtGState` 在嵌套字典与 `/CA 1 /ca 0.2` 键序下的漏检；补齐超大宽高整数防溢出与 Windows PDF `\r\n`（CRLF）字典扫描；将 JPEG（`DCTDecode`）清洗与光栅表格检测的 `CGContext` 改为系统托管缓冲（`data: nil`）杜绝 `-O` 悬垂指针；全部 13 个正则提升为静态常量并消除 Pass 1 冗余流拷贝。
  - **并发控制、子进程与内存安全**：`ConverterRegistry` 将任务启动与 `runningGroup.enter()` 合并为 `tokenLock` 内原子操作；合并 `SafeProcessRunner.run` 与 `runWithWatchdog` 统一进程管理与取消即刻 `pipeDrain.abort()`；补全 `PDFKit` 全局串行锁；`DocxNativeEngine.parseDocx` 对 >50 MB Zip Bomb 落盘前/后均直接拒绝不再回落 `textutil`；修复 `renderRichDocumentToPDF` 超时后 `defer` 删写竞态；新增 `confirmOutputDirectory(_:)` 与 `HaloWordTemp` 残留清扫；修复 `ProgressHUDController` 幽灵任务复活与并发进度冲掉失败横幅。
  - **体验打磨、性能优化与测试补强**：放宽 Word 打开大 PDF 重排轮询至 180 秒；修复 Finder 后台选区查询预算透传；单文件弯弧排字优化为 $O(N)$ 并缓存于 `RadialMenuViewModel`；统一毛玻璃底座 `GlassSurface`、LibreOffice 转换器、OpenXML 封装与 FFmpeg 参数构建；FFmpeg 已有进度时遇卡顿保持倒计时可见；补齐 `wordToText`/`mdToImage` 取消令牌与 `PDF` 转图单次打开复用；修复语言热切换刷新主菜单/设置窗口标题、`< 60s` 相对时间、LibreOffice 状态胶囊与 `12pt` 文案；大幅补齐 CI `XCTest` 与本地自动化回归测试。

## [v1.0.0] - 2026-12-05

### English
- **Radial Halo, Center Identity Hub & Concentric Info Ring**:
  - Multi-ring frosted-glass radial menu triggered via customizable modifier + left-click in Finder/Desktop, preserving native `Option + Drag` file copy and multi-selection (NFD/NFC canonical path matching & 12 pt anti-jitter threshold).
  - Read-only **Center File Identity Hub** showing real macOS file icons, EXIF-oriented image thumbnails, or stacked multi-file badges, paired with a **Concentric Outer Info Halo** on Ring 2's track (curved arc ribbon for single files, segmented frosted-glass petals for multi-select) with zero occlusion of Ring 1.
  - Added menu bar icon drag-and-drop trigger for zero-permission quick access and streamlined the menu bar popover UI.
- **Image, PDF, Office & Video Conversion**:
  - **Images**: Full format conversion (JPG/PNG/WebP or TIFF/HEIC/BMP/ICO), `/DCTDecode` A4/Exact PDF export, batch conversion with subfolder & failure rollback, and 48 MP OOM-safe two-pass streaming long-image stitching.
  - **PDF**: Full sRGB color-faithful image export across all quality tiers (cropBox/rotation-accurate + scanned DPI auto-detection), dual-channel anti-bloat PDF compression, Apple Vision OCR text extraction, PDF merge, and **3-layer hybrid watermark removal** (annotations + per-page scoped vector streams + smart raster screenshot cleaner preserving dark text, table headers, and 1 px borders).
  - **Documents**: 3-mode Word ↔ PDF routing (Smart Headless LibreOffice with isolated profiles / opt-in Microsoft Word with Group Container staging, automatic clean-final PDF export hiding Track Changes markup margins on temp copies, and 3-layer PDF watermark pre-cleaning / built-in AppKit TextKit & structured OpenXML merged-table engine), plus Markdown suite with HTML XSS link sanitization.
  - **Video & Audio**: Native `AVFoundation` (`MOV/MP4/M4V` → MP4 / OOM-capped GIF / M4A) plus optional FFmpeg (`MKV/TS/M2TS/FLV/AVI/WebM/WMV`) with lossless fast remux, 1080p H.264 & 720p HEVC VideoToolbox hardware acceleration (with automatic `libx264` fallback), palette GIF, clean `M4A`/`MP3` extraction, and no-`sudo` binary import.
- **File Checksums Utility**:
  - Single-pass streaming **MD5 / SHA-1 / SHA-256 / SHA-512** computation for any regular file in an always-on-top non-activating HIG window with per-row Copy, Copy All, Done-with-Copy, `Esc` Close, and live official-hash comparison.
- **Systems Hardening, HIG UI, i18n & Distribution**:
  - Completed a comprehensive 34-item security & stability audit (non-blocking `poll()` 4 MB-capped pipes, `O_CLOEXEC` / `POSIX_SPAWN_CLOEXEC_DEFAULT`, FFmpeg `-protocol_whitelist file`, monotonic-clock dual-signal Stall Watchdog, APFS case-insensitive reservation locks, PDFKit concurrency lock, non-modal file pickers, and graceful `SIGTERM`/`SIGINT` cleanup).
  - Apple macOS HIG Preferences, live **English / Simplified Chinese** switching (`Follow System` / `简体中文` / `English`), Launch at Login (off by default, rejects App Translocation), native `AppIcon.icns`, compressed `.dmg` packager with relative `.sha256`, and GitHub Actions Universal (`arm64 + x86_64`) release workflow.

### 简体中文
- **径向光环、中心文件锚点与外圈同心信息光环**：
  - 毛玻璃多级圆角花瓣径向菜单，支持自定义修饰键 + 左键单击呼出，完整保留 Finder 原生拖拽复制与多选（支持 NFD/NFC 路径规范比对与 12pt 防手抖阈值），同时支持直接拖放文件至菜单栏图标免权限呼出。
  - **中心文件身份锚点 + 第一环外侧同心信息光环**：圆心展示真实系统图标 / EXIF 正向缩略图 / 多选叠卡角标；悬停圆心时在第二环同心轨道浮出**单文件顶弧轻弯光环**或**多选分段弧块清单**，彻底零遮挡第一环 360° 功能区，滑入功能区即刻淡出切换子环。
  - 精简菜单栏弹窗布局，去掉冗余大按钮，聚焦实时状态、引擎概览与最近转换记录。
- **全格式本地离线转换与智能去水印**：
  - **图片**：全格式互转（含 HEIC 软件 sRGB 兜底）、`/DCTDecode` 防虚胖转 PDF、多图批量转格式与 48 MP 封顶流式拼长图。
  - **PDF**：全画质档位 100% 保留 sRGB 原色彩出图（适配旋转/裁剪框与扫描件防虚胖自适应 DPI）、双通道防变大压缩、Vision OCR 提字、多份合并、以及**三层混合智能去水印**（注释层 + 按页隔离作用域的矢量流层 + 截图/扫描件光栅图像清洗层）。
  - **文档**：3 档自主可选 Word ↔ PDF 引擎（独立隔离配置无头 LibreOffice / Microsoft Word 沙盒免弹窗 + **临时副本自动定稿消除右侧修订灰栏** + PDF 三层去水印预处理 / 内置 TextKit 与合并单元格真表格重建引擎），以及支持 HTML XSS 过滤的 Markdown 全套转换。
  - **音视频**：原生支持 `MOV/MP4/M4V`（对齐 1080p/720p 与防 OOM GIF），可选 FFmpeg 解锁 `MKV/TS/M2TS/FLV/AVI/WebM/WMV`（原画无损秒转、1080p H.264 / 720p HEVC VideoToolbox 硬件加速与软编自动回退、调色板 GIF、纯净 M4A/MP3 提取及免 `sudo` 二进制导入）。
- **文件校验值工具**：
  - 支持任意普通单文件单遍流式计算 **MD5 / SHA-1 / SHA-256 / SHA-512**，默认置顶非抢焦窗口展示、支持单行复制、复制全部、`Esc` 纯关闭、点击「完成」复制全部及粘贴官方值实时核对。
- **系统级稳定性加固、Apple HIG 双语界面与分发**：
  - 完成 34 项全量代码安全与稳定性审计加固（单线程 `poll()` 4 MB 封顶管道抽干、`O_CLOEXEC`/`POSIX_SPAWN_CLOEXEC_DEFAULT`、FFmpeg 本地协议白名单、单调时钟双信号看门狗、APFS 大小写不敏感保留锁与登记目录防误删、PDFKit 并发锁、异步非阻塞文件选择与 `SIGTERM/SIGINT` 优雅退出）。
  - 系统设置风格 3 分栏设置页、零依赖中英实时热切换、开机自启防 App Translocation 隔离路径、原生 `AppIcon.icns`、`.dmg` 拖拽镜像与相对路径 `.sha256`、以及 GitHub Actions Universal (`arm64 + x86_64`) 自动发布工作流。
