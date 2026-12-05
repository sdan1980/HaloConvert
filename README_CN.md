# HaloConvert

<p align="center">
  <strong>仅约 2.6 MB 的纯原生 macOS 径向光环文件转换、智能去水印与校验工具</strong><br/>
  纯 Swift / SwiftUI / AppKit · 零 Python 依赖 · 100% 本地离线运行
</p>

<p align="center">
  <a href="./README.md">English</a> | <strong>简体中文</strong>
</p>

---

## 核心特性

- **毛玻璃多级径向光环 & 同心信息光环**：
  - 在 Finder 或桌面按住自定义修饰键（默认 `⌥ Option`）+ 左键单击单个或圈选的多个文件，或者**直接把文件拖到顶部菜单栏图标松手**，即刻呼出零焦点抢占的多级花瓣圆环。完整保留 Finder 原生 `Option + 拖拽` 复制与多选状态。
  - **中心文件身份锚点 + 第一环外侧同心信息光环**：圆心实时展示真实系统文件图标、EXIF 正向图片缩略图或 Finder 风格多选叠卡；悬停圆心时在第一环外侧（第二环同心轨道）浮出**单文件顶弧光环**或**多选分段弧块清单**，**彻底零遮挡第一环 360° 功能区**，鼠标滑入功能区即刻淡出无缝让位给二/三级子环。
- **纯原生零依赖、绝对隐私**：不依赖 Python 运行时、不上传任何云端服务器，所有格式转换、去水印、OCR 与哈希计算均在本地完成，Universal 安装镜像仅约 **2.6 MB**。
- **Apple macOS HIG 原生美学 & 实时中英双语**：系统设置风格 3 分栏偏好设置、极简控制中心风格菜单栏弹窗、默认置顶非抢焦校验窗口，完美适配浅色/深色模式，支持 **跟随系统 / 简体中文 / English** 无重启热切换与开机自动启动（默认关闭，自动拦截 App Translocation 隔离路径）。
- **系统级稳定性与安全加固**：`CGEventTap` 独立后台线程（35ms 辅助功能探测硬预算，绝不卡顿鼠标）、休眠唤醒自愈、`flock` + `O_CLOEXEC` 单实例锁、`POSIX_SPAWN_CLOEXEC_DEFAULT` + `poll()` 4 MB 封顶管道抽干、有界并发队列、APFS 大小写不敏感路径保留锁与同盘原子落盘回滚、FFmpeg `-protocol_whitelist file` 本地协议白名单防护，以及单调时钟「CPU 活跃度 + 输出增长」**双信号卡死看门狗**。

---

## 支持的功能矩阵

### 1. 图片转换（支持：`PNG / JPG / JPEG / WebP / HEIC / HEIF / BMP / TIFF / GIF / ICO`）
- **单张图片**：互转为 `JPG`、`PNG`、`WebP`（若系统或 `cwebp` 支持，否则自动切换 `TIFF`）、`HEIC`（自带 sRGB 软件编码兜底）、`BMP`、`ICO`；转 `适配 A4 PDF` 或 `原尺寸 PDF`（`/DCTDecode` 直通写入防体积虚胖）。
- **圈选多图**：一键合并 PDF（`适配 A4` / `原尺寸`）、批量转格式（自动建同名子文件夹，失败自动回滚）、两遍流式拼长图（`竖向` / `横向`，48 MP 像素上限防 OOM）。

### 2. PDF 处理（支持：单份 / 多份 `.pdf`）
- **转图片**：逐页导出为 `PNG`、`JPG`、`WebP/TIFF`、`BMP` 或**单张长图**。全画质档位 100% 保留 sRGB 原色彩，精准适配 `.cropBox` 与 `90°/270°` 旋转、写入物理 DPI 元数据，扫描件自动探测原图 DPI **绝不虚胖放大**。
- **压缩 PDF**：「QuartzFilter 保留矢量文本 + 严格黑白感知 `/DCTDecode` 重采样」双通道，自带页数完整性与防越压越大校验。
- **三层混合智能去水印**：
  1. **注释层**：无损移除 `/Watermark` 与水印 `/Stamp` 注释。
  2. **矢量内容流层**：按页/Form 独立隔离 `/Resources` 作用域，无损剥离 `/Artifact /Watermark`、水印 OCG 图层、旋转/低透明度 Form XObject、平铺水印 Pattern 与独立斜向文字块。
  3. **光栅图像层**：针对截图/扫描型 PDF 内嵌图像，智能清除浅色水印像素，同时精准保护深色正文抗锯齿、彩色内容、灰底表头与 1px 表格细线。
- **提取文本**：导出 `Markdown` / `TXT`，扫描件自动启用 **Apple 原生 Vision OCR**（中英繁）。
- **多份合并**：圈选多份 PDF → 叶子节点一键合并。

### 3. 文档与办公（支持：`DOCX / DOC / RTF / Markdown`）
- **Word ↔ PDF（偏好设置 3 档自主选择）**：
  1. **智能无头模式（默认推荐）**：本机已装 `LibreOffice` 时优先独立配置隔离后台无头高保真转换（支持打开系统 Terminal 一键安装或官网下载），未装时走内置 `AppKit TextKit` 排版 / 结构化原生表格重建引擎。
  2. **Microsoft Word 模式**：通过 Office 沙盒 Group Container 中转免文件权限弹窗与全局串行锁；**Word → PDF 自动按干净最终定稿导出**（仅对临时中转副本隐藏/接受修订与批注，彻底消除右侧灰色批注栏与“设置了格式”气泡，绝不改动原 `.docx`）；**PDF → Word 自动先执行三层去水印预处理**。
  3. **纯原生模式**：零外部依赖。内置纯 Swift OpenXML `<w:tbl>` 真表格 + 跨行/跨列合并单元格（`gridSpan` / `vMerge`）重建与斜向水印过滤。
- **Word → 图片 / Markdown / TXT**，以及 **Markdown → PDF / 长图 / Word / HTML**（内置 `href` 安全协议白名单防 XSS）。

### 4. 视频与音频
- **无需外部依赖（macOS 原生）**：直接支持 `MOV / MP4 / M4V` 转 MP4（原画 / 1080p / 720p）、转 GIF（最长 30 秒，防 OOM 封顶）、提取 `M4A` 音频。
- **可选 FFmpeg 扩展引擎（`MKV / TS / M2TS / FLV / AVI / WebM / WMV`）**：
  - **原画（无损秒转）**：`-c copy` 极速换封装并修复 TS 时间戳跳变，GB 级 `.mkv`/`.ts` 几秒无损转 `.mp4`。
  - **均衡（1080p 通用）**：保留原 1080p 分辨率并自动偶对齐宽高；高码率优先走 `h264_videotoolbox` 硬件加速，低码率或硬件受限时平滑回落 `libx264 veryfast`。
  - **轻巧（720p HEVC）**：优先使用 `hevc_videotoolbox` (`hvc1`) 硬件高压缩比，异常自动回落 `libx264`。
  - **调色板高清 GIF & 纯净音频提取**：高质量调色板 GIF 以及 `M4A` / `MP3` 提取（`-map 0:a:0 -vn -sn -dn` 避免图形字幕干扰）。
  - 无论是否安装 Homebrew：支持终端一键安装，也支持官网下载后免 `sudo` 一键校验（Mach-O / `-version`）并导入至 `~/Library/Application Support/HaloConvert/bin/ffmpeg`。

### 5. 文件校验值（支持任意单个文件：`.dmg`、`.zip`、`.iso`、`.pkg` 等）
- 基于 Apple 原生 `CryptoKit` 1 MB 分块单遍流式计算 **MD5、SHA-1、SHA-256、SHA-512**（自动拦截设备节点/FIFO 防无限读），几十 GB 大文件内存恒定极低。
- **置顶非抢焦结果窗口**：默认固定在最上层（支持图钉开关），每行独立「复制」+ 底部「复制全部值」+ `Esc` 纯关闭 + 点击「完成」自动复制全部并关闭；内置**粘贴官方校验值实时比对**输入框，一眼高亮匹配算法。

---

## 安装与首次打开

1. 从 [GitHub Releases](../../releases) 下载最新 `HaloConvert-*-macOS-universal.dmg`（同时原生支持 Apple Silicon M1~M4 与 Intel Mac），可配合同名 `.sha256` 文件校验完整性。
2. 双击镜像并将 **HaloConvert.app** 拖入 **Applications（应用程序）**。
3. **首次打开说明（开源未公证构建）**：
   如遇 macOS 提示“无法验证开发者”，请右键点击 **HaloConvert.app** 选择「打开」，或在终端运行：
   ```bash
   xattr -cr /Applications/HaloConvert.app
   ```
4. 如需在 Finder / 桌面通过 `⌥ Option + 左键单击` 呼出光环，请在「系统设置 → 隐私与安全性 → 辅助功能」勾选 HaloConvert（不授权限也可直接拖拽文件到菜单栏图标使用）。

---

## 本地构建与测试

支持 macOS 11.0+（兼容完整 Xcode 或纯 Command Line Tools / Swift 5.3+ 环境）：

```bash
# 编译打包 HaloConvert.app（自动生成 AppIcon.icns 与多语言 .lproj 资源）
./scripts/build_app.sh

# 运行全量 P0/P1/P2 边界异常、安全防护与端到端回归测试
./scripts/run_tests.sh

# 封装标准拖拽安装镜像 .dmg 与相对路径 SHA-256 校验文件
./scripts/build_dmg.sh
```

---

## 开源协议

[MIT License](./LICENSE)
