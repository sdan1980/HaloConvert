import SwiftUI
import AppKit
import HaloCore
import HaloConverters

private enum PreferencesTab: String, CaseIterable, Identifiable {
    case general
    case output
    case engines

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L10n.t("通用", "General")
        case .output: return L10n.t("输出与画质", "Output")
        case .engines: return L10n.t("转换引擎", "Engines")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .output: return "slider.horizontal.3"
        case .engines: return "cpu"
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var settings: AppSettingsStore

    @State private var selectedTab: PreferencesTab = .general
    @State private var wordTestStatus: String? = nil
    @State private var wordTestIsError: Bool = false
    @State private var isTestingWord: Bool = false
    @State private var ffmpegImportStatus: String? = nil
    @State private var ffmpegImportIsError: Bool = false
    @State private var isImportingFFmpeg: Bool = false

    var body: some View {
        let _ = settings.appLanguage // 订阅语言变更，实现零重启热切换且保留当前 Tab
        VStack(spacing: 0) {
            tabBarHeader
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch selectedTab {
                    case .general:
                        generalTabContent
                    case .output:
                        outputTabContent
                    case .engines:
                        enginesTabContent
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .frame(width: 600, height: 530)
    }

    // MARK: - macOS 偏好设置顶部图标分栏

    private var tabBarHeader: some View {
        HStack(spacing: 8) {
            ForEach(PreferencesTab.allCases) { tab in
                PreferencesTabButton(
                    title: tab.title,
                    symbol: tab.symbol,
                    isSelected: selectedTab == tab
                ) {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selectedTab = tab
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.65))
    }

    // MARK: - Tab 1: 通用

    @ViewBuilder
    private var generalTabContent: some View {
        HIGSettingsGroup(title: L10n.t("呼出方式与交互", "Trigger & Interaction")) {
            VStack(spacing: 0) {
                HIGSettingRow(
                    icon: "globe",
                    iconColor: Color.blue,
                    title: L10n.t("界面语言", "Interface Language"),
                    subtitle: L10n.t("实时切换简体中文或英文，无需重启应用", "Switch between English and Simplified Chinese instantly")
                ) {
                    Picker("", selection: $settings.appLanguage) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(PopUpButtonPickerStyle())
                    .frame(width: 170)
                }

                HIGRowDivider()

                HIGSettingRow(
                    icon: "command",
                    iconColor: Color.blue,
                    title: L10n.t("光环触发快捷键", "Radial Trigger Modifier"),
                    subtitle: L10n.t(
                        "按住快捷键拖拽超过 12pt 自动放行，保留 Finder 原生拖拽复制；也支持直接拖文件到菜单栏图标",
                        "Dragging >12pt replays native Finder drag-copy; you can also drop files onto the menu bar icon"
                    )
                ) {
                    Picker("", selection: $settings.triggerModifier) {
                        ForEach(TriggerModifier.allCases) { mod in
                            Text(mod.displayName).tag(mod)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(PopUpButtonPickerStyle())
                    .frame(width: 240)
                }

                HIGRowDivider()

                HIGSettingRow(
                    icon: "hand.tap.fill",
                    iconColor: Color.purple,
                    title: L10n.t("触控板微震反馈", "Trackpad Haptic Feedback"),
                    subtitle: L10n.t("悬停或点击径向花瓣扇区时提供细腻触觉反馈", "Subtle haptic tap when hovering or clicking radial petals")
                ) {
                    Toggle("", isOn: $settings.enableHaptics)
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                }
            }
        }

        HIGSettingsGroup(title: L10n.t("启动与系统权限", "Startup & Permissions")) {
            VStack(spacing: 0) {
                HIGSettingRow(
                    icon: "power.circle.fill",
                    iconColor: Color.green,
                    title: L10n.t("开机自动启动", "Launch at Login"),
                    subtitle: L10n.t("登录 macOS 时自动在菜单栏静默运行 HaloConvert（默认关闭）", "Start HaloConvert silently in the menu bar when signing in (off by default)")
                ) {
                    Toggle("", isOn: $settings.launchAtLogin)
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                }

                HIGRowDivider()

                HIGSettingRow(
                    icon: "hand.raised.fill",
                    iconColor: coordinator.isAccessibilityGranted ? Color.green : Color.orange,
                    title: L10n.t("辅助功能权限", "Accessibility Permission"),
                    subtitle: coordinator.isAccessibilityGranted
                        ? L10n.t("已授权并运行中，支持在 Finder 与桌面呼出转换光环", "Granted and active for Finder and Desktop triggers")
                        : L10n.t("需在「系统设置 → 隐私与安全性 → 辅助功能」勾选 HaloConvert", "Enable HaloConvert in System Settings → Privacy & Security → Accessibility")
                ) {
                    HStack(spacing: 8) {
                        HIGStatusBadge(
                            text: coordinator.isAccessibilityGranted ? L10n.t("已授权", "Granted") : L10n.t("未授权", "Required"),
                            color: coordinator.isAccessibilityGranted ? Color.green : Color.orange
                        )
                        if !coordinator.isAccessibilityGranted {
                            Button(L10n.t("请求授权…", "Request…")) {
                                coordinator.requestAccessibility()
                            }
                            .controlSize(.small)

                            Button(L10n.t("打开设置", "Settings")) {
                                coordinator.openAccessibilitySettingsDirectly()
                            }
                            .buttonStyle(PlainButtonStyle())
                            .font(.caption)
                            .foregroundColor(.accentColor)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: 输出与画质

    @ViewBuilder
    private var outputTabContent: some View {
        HIGSettingsGroup(title: L10n.t("文件输出行为", "Output Behavior")) {
            VStack(spacing: 0) {
                HIGSettingRow(
                    icon: "folder.fill.badge.plus",
                    iconColor: Color.blue,
                    title: L10n.t("多文件自动新建子文件夹", "Auto-Create Subfolder for Multi-File Output"),
                    subtitle: L10n.t("PDF 转多页图、多图批量转格式时自动归档至源目录同名文件夹", "Automatically group multi-page or batch outputs into a subfolder")
                ) {
                    Toggle("", isOn: $settings.createSubfolderForMultiOutput)
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                }

                HIGRowDivider()

                HIGSettingRow(
                    icon: "text.viewfinder",
                    iconColor: Color.green,
                    title: L10n.t("扫描版 PDF 自动启用 Vision OCR", "Auto Apple Vision OCR for Scanned PDFs"),
                    subtitle: L10n.t("提取文本或原生转 Word 时，使用 Apple 原生视觉引擎识别中英文", "Recognize Chinese & English text on scanned pages during text/Word extraction")
                ) {
                    Toggle("", isOn: $settings.enableOCRForScannedPDF)
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                }
            }
        }

        HIGSettingsGroup(title: L10n.t("三档画质与智能自适应标准", "Quality Presets & Adaptive Standards")) {
            VStack(spacing: 0) {
                qualitySpecRow(
                    badge: L10n.t("原图", "Orig"),
                    badgeColor: Color.blue,
                    title: L10n.t("无损直出 · 原始清晰度", "Lossless · Original Fidelity"),
                    detail: L10n.t(
                        "图片 100% 原尺寸（质量 0.95）；矢量 PDF 300 DPI，扫描件按原 DPI 不放大；视频优先无损秒转封装",
                        "Images at 100% size (0.95); Vector PDF 300 DPI, scanned PDFs never upscaled; Videos remux losslessly"
                    )
                )
                HIGRowDivider()
                qualitySpecRow(
                    badge: L10n.t("均衡", "Bal"),
                    badgeColor: Color.green,
                    title: L10n.t("推荐 · 清晰度与体积最佳平衡", "Recommended · Best Clarity & Size Balance"),
                    detail: L10n.t(
                        "图片长边 ≤4096px（质量 0.78）；PDF ≤200 DPI + 黑白自动灰度；视频保留 1080p 通用 H.264",
                        "Images ≤4096px (0.78); PDF ≤200 DPI with mono grayscale; Videos keep 1080p universal H.264"
                    )
                )
                HIGRowDivider()
                qualitySpecRow(
                    badge: L10n.t("轻巧", "Mini"),
                    badgeColor: Color.purple,
                    title: L10n.t("快传 · 面向聊天与邮件分享", "Compact · Ideal for Chat & Email"),
                    detail: L10n.t(
                        "图片长边 ≤1600px（质量 0.55）；PDF ≤120 DPI 保底 72 DPI；视频 720p 优先 HEVC 硬件高压缩",
                        "Images ≤1600px (0.55); PDF ≤120 DPI (min 72 DPI); Videos 720p HEVC hardware high compression"
                    )
                )
            }
        }
    }

    // MARK: - Tab 3: 转换引擎

    @ViewBuilder
    private var enginesTabContent: some View {
        HIGSettingsGroup(title: L10n.t("Word ↔ PDF 转换策略", "Word ↔ PDF Engine Policy")) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("", selection: $settings.officeEnginePreference) {
                        ForEach(OfficeEnginePreference.allCases) { pref in
                            Text(pref.displayName)
                                .font(.callout)
                                .tag(pref)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(RadioGroupPickerStyle())
                }
                .padding(12)

                HIGRowDivider()

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("Word → PDF:")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(
                                coordinator.detectedEngines
                                    .preferredWordToPDFOrder(for: settings.officeEnginePreference)
                                    .map { $0.localizedTitle }
                                    .joined(separator: " → ")
                            )
                            .font(.caption)
                            .foregroundColor(.primary)
                        }
                        HStack(spacing: 4) {
                            Text("PDF → Word:")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(
                                coordinator.detectedEngines
                                    .preferredPDFToWordOrder(for: settings.officeEnginePreference)
                                    .map { $0.localizedTitle }
                                    .joined(separator: " → ")
                            )
                            .font(.caption)
                            .foregroundColor(.primary)
                        }
                    }
                    Spacer()
                    Button(L10n.t("重新检测", "Refresh")) {
                        coordinator.refreshDetectedEngines()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }

        HIGSettingsGroup(title: L10n.t("可选增强引擎（保持主程序 2MB 轻量）", "Optional External Engines (Keeps App ~2MB)")) {
            VStack(spacing: 0) {
                libreOfficeRow
                HIGRowDivider()
                microsoftWordRow
                HIGRowDivider()
                ffmpegRow
            }
        }
    }

    // MARK: - 三个独立引擎行

    private var libreOfficeRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HIGSettingRow(
                icon: "doc.richtext.fill",
                iconColor: Color.blue,
                title: L10n.t("LibreOffice 无头高保真引擎", "LibreOffice Headless Engine"),
                subtitle: L10n.t("免费开源，后台静默完成 99% 办公级 Word ↔ PDF 排版还原（零弹窗）", "Free & open-source silent background Office layout conversion without modal dialogs")
            ) {
                HIGStatusBadge(
                    text: coordinator.detectedEngines.hasLibreOffice ? L10n.t("已安装", "Installed") : L10n.t("未安装", "Not Installed"),
                    color: coordinator.detectedEngines.hasLibreOffice ? Color.green : Color.secondary
                )
            }

            if !coordinator.detectedEngines.hasLibreOffice {
                HStack(spacing: 8) {
                    if coordinator.detectedEngines.hasHomebrew {
                        Button(L10n.t("终端一键安装 (Homebrew)", "Install via Terminal (Homebrew)")) {
                            OfficeEngineDetector.openTerminalToInstallLibreOffice(
                                brewPath: coordinator.detectedEngines.homebrewPath
                            )
                        }
                        .controlSize(.small)
                    }
                    Button(L10n.t("前往官网下载…", "Download Website…")) {
                        OfficeEngineDetector.openLibreOfficeDownloadPage()
                    }
                    .controlSize(.small)
                }
                .padding(.leading, 46)
                .padding(.bottom, 12)
                .padding(.trailing, 12)
            }
        }
    }

    private var microsoftWordRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HIGSettingRow(
                icon: "doc.text.fill",
                iconColor: Color(red: 0.14, green: 0.42, blue: 0.86),
                title: L10n.t("Microsoft Word 原版引擎", "Microsoft Word Engine"),
                subtitle: L10n.t("沙盒安全中转免权限弹窗 + PDF 中转无损去水印 + 活跃看门狗自动续期", "Sandbox staging without file prompts + lossless PDF watermark cleanup + activity watchdog")
            ) {
                HStack(spacing: 8) {
                    HIGStatusBadge(
                        text: coordinator.detectedEngines.hasMicrosoftWord ? L10n.t("已安装", "Installed") : L10n.t("未安装", "Not Installed"),
                        color: coordinator.detectedEngines.hasMicrosoftWord ? Color.green : Color.secondary
                    )
                    if coordinator.detectedEngines.hasMicrosoftWord {
                        Button(isTestingWord ? L10n.t("检测中…", "Checking…") : L10n.t("检测并授权", "Test & Authorize")) {
                            isTestingWord = true
                            wordTestStatus = nil
                            OfficeEngineDetector.testMicrosoftWordAutomation { res in
                                isTestingWord = false
                                switch res {
                                case .success(let msg):
                                    wordTestIsError = false
                                    wordTestStatus = msg
                                case .failure(let err):
                                    wordTestIsError = true
                                    wordTestStatus = err.localizedDescription
                                }
                            }
                        }
                        .disabled(isTestingWord)
                        .controlSize(.small)
                    }
                }
            }

            if let statusMsg = wordTestStatus {
                Text(statusMsg)
                    .font(.caption)
                    .foregroundColor(wordTestIsError ? Color.orange : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 46)
                    .padding(.trailing, 12)
                    .padding(.bottom, 10)
            }
        }
    }

    private var ffmpegRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HIGSettingRow(
                icon: "film.fill",
                iconColor: Color.purple,
                title: L10n.t("FFmpeg 全格式视频引擎", "FFmpeg Video Engine"),
                subtitle: L10n.t("不安装（macOS 原生）：支持 MOV / MP4 / M4V 转 MP4、GIF、提取 M4A", "Without FFmpeg (macOS Native): MOV / MP4 / M4V → MP4, GIF, M4A")
            ) {
                HIGStatusBadge(
                    text: coordinator.detectedEngines.hasFFmpeg ? L10n.t("已就绪", "Ready") : L10n.t("未安装", "Not Installed"),
                    color: coordinator.detectedEngines.hasFFmpeg ? Color.green : Color.secondary
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t(
                    "安装后（按需可选）：额外支持 MKV / TS / M2TS / FLV / AVI / WebM / WMV 无损秒转 MP4、硬件加速压缩、调色板高清 GIF 及提取 MP3 音频。",
                    "With FFmpeg (Optional): Adds MKV / TS / M2TS / FLV / AVI / WebM / WMV lossless MP4 remux, hardware compression, palette GIF, and MP3 extraction."
                ))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let path = coordinator.detectedEngines.ffmpegPath {
                    Text(L10n.t("生效路径：\(path)", "Path: \(path)"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 8) {
                    if !coordinator.detectedEngines.hasFFmpeg && coordinator.detectedEngines.hasHomebrew {
                        Button(L10n.t("终端一键安装 (Homebrew)", "Install via Terminal")) {
                            OfficeEngineDetector.openTerminalToInstallFFmpeg(
                                brewPath: coordinator.detectedEngines.homebrewPath
                            )
                        }
                        .controlSize(.small)
                    }
                    if !coordinator.detectedEngines.hasFFmpeg {
                        Button(L10n.t("官网下载 macOS 版…", "Download macOS Build…")) {
                            OfficeEngineDetector.openFFmpegDownloadPage()
                        }
                        .controlSize(.small)
                    }
                    Button(
                        coordinator.detectedEngines.hasFFmpeg
                            ? L10n.t("更换本地 ffmpeg…", "Replace ffmpeg…")
                            : L10n.t("导入本地 ffmpeg…", "Import ffmpeg…")
                    ) {
                        pickAndImportFFmpeg()
                    }
                    .controlSize(.small)
                }
                .padding(.top, 2)

                if let msg = ffmpegImportStatus {
                    Text(msg)
                        .font(.caption)
                        .foregroundColor(ffmpegImportIsError ? Color.orange : Color.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 46)
            .padding(.trailing, 12)
            .padding(.bottom, 12)
        }
    }

    private func qualitySpecRow(badge: String, badgeColor: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(badge)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.white)
                .frame(width: 44, height: 22)
                .background(badgeColor)
                .cornerRadius(6)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundColor(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func pickAndImportFFmpeg() {
        guard !isImportingFFmpeg else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.t("选择解压后的 ffmpeg 可执行文件", "Select Extracted ffmpeg Binary")
        panel.message = L10n.t(
            "导入后将保存在应用专属目录（免 sudo），立即支持 MKV / TS / FLV / AVI / WebM 与 MP3 提取",
            "Saved in user Application Support (no sudo required) to unlock MKV / TS / FLV / AVI / WebM & MP3"
        )
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        // 异步 begin + 后台线程校验拷贝，彻底消除主线程彩虹球卡死与 runModal 阻塞 SIGTERM
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            isImportingFFmpeg = true
            ffmpegImportIsError = false
            ffmpegImportStatus = L10n.t("正在校验并导入 ffmpeg 二进制…", "Verifying and importing ffmpeg binary…")
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let dest = try OfficeEngineDetector.installImportedFFmpeg(from: url)
                    DispatchQueue.main.async {
                        coordinator.refreshDetectedEngines()
                        ffmpegImportIsError = false
                        ffmpegImportStatus = L10n.t("导入成功，已安装至 \(dest.path)", "Imported successfully to \(dest.path)")
                        isImportingFFmpeg = false
                    }
                } catch {
                    DispatchQueue.main.async {
                        ffmpegImportIsError = true
                        ffmpegImportStatus = error.localizedDescription
                        isImportingFFmpeg = false
                    }
                }
            }
        }
    }
}

// MARK: - Apple macOS HIG 可复用设置原语组件

private struct PreferencesTabButton: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.caption)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundColor(isSelected ? Color.primary : Color.secondary)
            }
            .frame(width: 96, height: 48)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(0.14)
                            : (isHovering ? Color.primary.opacity(0.05) : Color.clear)
                    )
            )
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { h in isHovering = h }
    }
}

private struct HIGSettingsGroup<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .padding(.leading, 4)

            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color(NSColor.separatorColor).opacity(0.55), lineWidth: 0.75)
                )
        }
    }
}

private struct HIGSettingRow<Trailing: View>: View {
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String?
    let trailing: Trailing

    init(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.icon = icon
        self.iconColor = iconColor
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(iconColor)
                    .frame(width: 24, height: 24)
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundColor(.primary)
                if let sub = subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct HIGRowDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 46)
    }
}

private struct HIGStatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundColor(color == Color.secondary ? Color.secondary : color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12))
        .cornerRadius(6)
    }
}
