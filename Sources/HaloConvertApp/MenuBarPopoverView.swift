import SwiftUI
import AppKit
import HaloCore
import HaloConverters

struct MenuBarPopoverView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var settings: AppSettingsStore
    let onOpenPreferences: () -> Void
    let onRequestAccessibility: () -> Void
    let onOpenAccessibilitySettings: () -> Void

    var body: some View {
        let _ = settings.appLanguage
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if !coordinator.isAccessibilityGranted {
                permissionBanner
            }

            engineSummaryStrip

            Divider()

            historySection

            Spacer(minLength: 0)

            Divider()

            footerActions
        }
        .padding(14)
        .frame(width: 356, height: 410)
    }

    // MARK: - 顶部品牌与实时状态

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            gradient: Gradient(colors: [
                                Color.accentColor,
                                Color.accentColor.opacity(0.75)
                            ]),
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 32, height: 32)
                    .shadow(color: Color.accentColor.opacity(0.28), radius: 4, x: 0, y: 2)

                Image(systemName: "circle.hexagongrid.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("HaloConvert")
                    .font(.headline)
                    .foregroundColor(.primary)

                HStack(spacing: 5) {
                    Circle()
                        .fill(coordinator.isMonitorActive ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(
                        coordinator.isMonitorActive
                            ? L10n.t("已就绪 · \(settings.triggerModifier.shortHint)", "Ready · \(settings.triggerModifier.shortHint)")
                            : L10n.t("等待授予辅助功能权限（也可直接拖文件到图标）", "Needs Accessibility (or drop files onto icon)")
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                }
            }

            Spacer()
        }
    }

    // MARK: - 辅助功能引导卡片

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundColor(.orange)
                    .font(.callout)
                Text(L10n.t("需要「辅助功能」权限", "Accessibility Permission Required"))
                    .font(.callout)
                    .fontWeight(.semibold)
            }
            Text(L10n.t(
                "用于监听「\(settings.triggerModifier.shortHint)」在 Finder 或桌面呼出光环。若更新后已勾选仍未生效，请点「−」移除旧项再重新添加。",
                "Used to trigger the radial halo via \(settings.triggerModifier.shortHint) in Finder. After rebuilds, remove (−) and re-add (+) if needed."
            ))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button(L10n.t("请求辅助功能授权…", "Request Access…")) {
                    onRequestAccessibility()
                }
                .controlSize(.small)

                Button(L10n.t("直接打开设置", "Open Settings")) {
                    onOpenAccessibilitySettings()
                }
                .buttonStyle(PlainButtonStyle())
                .font(.caption)
                .foregroundColor(.accentColor)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
        .cornerRadius(9)
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.orange.opacity(0.32), lineWidth: 0.75)
        )
    }

    // MARK: - 本机引擎状态胶囊条

    private var engineSummaryStrip: some View {
        HStack(spacing: 6) {
            Text(L10n.t("引擎", "Engines"))
                .font(.caption)
                .foregroundColor(.secondary)
            enginePill(L10n.t("原生", "Native"), active: true)
            enginePill("Word", active: settings.officeEnginePreference == .microsoftWord && coordinator.detectedEngines.hasMicrosoftWord)
            enginePill("LibreOffice", active: settings.officeEnginePreference == .autoBest && coordinator.detectedEngines.hasLibreOffice)
            enginePill("FFmpeg", active: coordinator.detectedEngines.hasFFmpeg)
            Spacer()
        }
    }

    private func enginePill(_ name: String, active: Bool) -> some View {
        HStack(spacing: 3) {
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.45))
                .frame(width: 5, height: 5)
            Text(name)
                .font(.caption2)
                .fontWeight(active ? .medium : .regular)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(active ? Color.green.opacity(0.12) : Color.secondary.opacity(0.08))
        .foregroundColor(active ? Color.primary : Color.secondary)
        .cornerRadius(5)
    }

    // MARK: - 最近转换列表

    @ViewBuilder
    private var historySection: some View {
        HStack {
            Text(L10n.t("最近转换", "Recent"))
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
            Spacer()
            if !settings.history.isEmpty {
                Button(L10n.t("清空记录", "Clear")) {
                    settings.clearHistory()
                }
                .buttonStyle(PlainButtonStyle())
                .font(.caption)
                .foregroundColor(.secondary)
            }
        }

        if settings.history.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 22, weight: .light))
                    .foregroundColor(Color.secondary.opacity(0.55))
                Text(L10n.t("暂无转换记录", "No Recent Activity"))
                    .font(.callout)
                    .foregroundColor(.secondary)
                Text(L10n.t(
                    "按住 \(settings.triggerModifier.shortHint) 或将文件拖到菜单栏图标",
                    "Use \(settings.triggerModifier.shortHint) or drop files on this icon"
                ))
                    .font(.caption)
                    .foregroundColor(Color.secondary.opacity(0.8))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(settings.history) { item in
                        HistoryItemRow(item: item)
                    }
                }
            }
        }
    }

    // MARK: - 底部原生菜单栏操作行

    private var footerActions: some View {
        HStack(spacing: 6) {
            PopoverFooterButton(title: L10n.t("设置…", "Settings…"), symbol: "gearshape", shortcut: "⌘,", action: onOpenPreferences)
                .keyboardShortcut(",", modifiers: .command)
            Spacer()
            PopoverFooterButton(title: L10n.t("退出", "Quit"), symbol: "power", shortcut: "⌘Q") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}

private struct HistoryItemRow: View {
    let item: ConversionHistoryItem
    @State private var isHovering: Bool = false

    var body: some View {
        Button(action: {
            let url = URL(fileURLWithPath: item.outputPath)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(iconColor.opacity(0.14))
                        .frame(width: 26, height: 26)
                    Image(systemName: iconName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(iconColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.callout)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(relativeTimeString(from: item.timestamp))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Text("\(item.inputDescription) · \(item.engineUsed)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Image(systemName: "arrow.up.forward.square")
                    .font(.caption)
                    .foregroundColor(isHovering ? Color.accentColor : Color.secondary.opacity(0.55))
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovering ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.03))
            )
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { h in
            withAnimation(.easeOut(duration: 0.1)) { isHovering = h }
        }
    }

    private var ext: String {
        URL(fileURLWithPath: item.outputPath).pathExtension.lowercased()
    }

    private var iconName: String {
        if item.engineUsed.contains("CryptoKit") { return "checkmark.shield" }
        if ["mp4", "mov", "gif"].contains(ext) { return "film" }
        if ["m4a", "mp3"].contains(ext) { return "waveform" }
        if ext == "pdf" { return "doc.richtext" }
        if ["docx", "doc", "md", "txt", "html"].contains(ext) { return "doc.text" }
        if ["jpg", "jpeg", "png", "webp", "heic", "bmp", "tiff", "ico"].contains(ext) { return "photo" }
        return "folder.fill"
    }

    private var iconColor: Color {
        if item.engineUsed.contains("CryptoKit") { return Color.accentColor }
        if ["mp4", "mov", "gif", "m4a", "mp3"].contains(ext) { return Color.purple }
        if ext == "pdf" { return Color.red }
        if ["docx", "doc", "md", "txt", "html"].contains(ext) { return Color.blue }
        return Color.green
    }

    private static let shortDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt
    }()

    private func relativeTimeString(from date: Date) -> String {
        let sec = max(0, Int(Date().timeIntervalSince(date)))
        if sec < 60 { return L10n.t("刚刚", "Just now") }
        if sec < 3600 {
            let mins = sec / 60
            return L10n.plural(mins, zh: "\(mins) 分钟前", enSingular: "1m ago", enPlural: "\(mins)m ago")
        }
        if sec < 86400 {
            let hrs = sec / 3600
            return L10n.plural(hrs, zh: "\(hrs) 小时前", enSingular: "1h ago", enPlural: "\(hrs)h ago")
        }
        return Self.shortDateFormatter.string(from: date)
    }
}

private struct PopoverFooterButton: View {
    let title: String
    let symbol: String
    let shortcut: String
    let action: () -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption)
                Text(title)
                    .font(.callout)
                Text(shortcut)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { h in isHovering = h }
    }
}
