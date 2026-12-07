import Foundation
import AppKit
import SwiftUI
import HaloCore

public final class ChecksumPanelViewModel: ObservableObject {
    @Published public var report: FileChecksumReport
    @Published public var isPinned: Bool = true
    @Published public var isUppercase: Bool = false
    @Published public var compareInput: String = ""
    @Published public var copiedKey: String? = nil
    @Published public var copiedAllFeedback: Bool = false

    public var onTogglePin: ((Bool) -> Void)?
    public var onClose: (() -> Void)?

    private var feedbackWorkItem: DispatchWorkItem?
    private var allFeedbackWorkItem: DispatchWorkItem?

    public init(report: FileChecksumReport) {
        self.report = report
    }

    public func displayValue(_ raw: String) -> String {
        isUppercase ? raw.uppercased() : raw.lowercased()
    }

    public var trimmedCompareInput: String {
        compareInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var matchedAlgorithmName: String? {
        guard !trimmedCompareInput.isEmpty else { return nil }
        return report.matchedAlgorithm(for: trimmedCompareInput)
    }

    public func copySingle(key: String, rawValue: String) {
        let text = displayValue(rawValue)
        writeToPasteboard(text)
        copiedKey = key
        feedbackWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            if self?.copiedKey == key {
                self?.copiedKey = nil
            }
        }
        feedbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: item)
    }

    public func copyAll() {
        writeToPasteboard(report.formattedCopyText(uppercase: isUppercase))
        copiedAllFeedback = true
        allFeedbackWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.copiedAllFeedback = false
        }
        allFeedbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    /// 点击「完成」时自动复制当前显示的全部校验值并关闭窗口
    public func finishAndCopyAll() {
        writeToPasteboard(report.formattedCopyText(uppercase: isUppercase))
        onClose?()
    }

    public func pasteForComparison() {
        if let str = NSPasteboard.general.string(forType: .string) {
            compareInput = str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func writeToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

private struct ChecksumPanelView: View {
    @ObservedObject var viewModel: ChecksumPanelViewModel
    @ObservedObject private var settings = AppSettingsStore.shared

    private let monoValueFont = Font(NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular))
    private let monoInputFont = Font(NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular))

    var body: some View {
        let _ = settings.appLanguage
        VStack(alignment: .leading, spacing: 14) {
            fileHeaderCard
            checksumListCard
            compareCard
            footerActionBar
        }
        .padding(18)
        .frame(width: 560)
        .background(Color(NSColor.windowBackgroundColor))
    }

    // MARK: - 顶部文件信息与置顶/大小写控制

    private var fileHeaderCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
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
                    .frame(width: 38, height: 38)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.report.fileName)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(L10n.t(
                    "\(viewModel.report.formattedSize) · \(formatByteCount(viewModel.report.fileSizeBytes)) 字节",
                    "\(viewModel.report.formattedSize) · \(formatByteCount(viewModel.report.fileSizeBytes)) bytes"
                ))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Button(action: {
                    viewModel.isUppercase.toggle()
                }) {
                    Text(viewModel.isUppercase ? "A-F" : "a-f")
                        .font(.caption)
                        .fontWeight(.medium)
                        .frame(width: 32)
                }
                .controlSize(.small)
                .help(L10n.t("切换十六进制大小写显示", "Toggle uppercase/lowercase hex"))

                Button(action: {
                    viewModel.isPinned.toggle()
                    viewModel.onTogglePin?(viewModel.isPinned)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: viewModel.isPinned ? "pin.fill" : "pin.slash")
                            .font(.caption)
                        Text(viewModel.isPinned ? L10n.t("已置顶", "Pinned") : L10n.t("未置顶", "Unpinned"))
                            .font(.caption)
                    }
                    .foregroundColor(viewModel.isPinned ? Color.accentColor : Color.secondary)
                }
                .controlSize(.small)
                .help(L10n.t("切换窗口是否固定在最上层", "Keep window floating on top"))
            }
        }
    }

    // MARK: - 4 项常用哈希值分组卡片（每行独立复制 + 匹配高亮）

    private var checksumListCard: some View {
        VStack(spacing: 0) {
            checksumRow(label: "MD5", color: Color.blue, rawValue: viewModel.report.md5)
            Divider().padding(.leading, 76)
            checksumRow(label: "SHA-1", color: Color.orange, rawValue: viewModel.report.sha1)
            Divider().padding(.leading, 76)
            checksumRow(label: "SHA-256", color: Color.green, rawValue: viewModel.report.sha256)
            Divider().padding(.leading, 76)
            checksumRow(label: "SHA-512", color: Color.purple, rawValue: viewModel.report.sha512)
        }
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(NSColor.separatorColor).opacity(0.6), lineWidth: 0.75)
        )
    }

    private func checksumRow(label: String, color: Color, rawValue: String) -> some View {
        let isMatched = (viewModel.matchedAlgorithmName == label)
        let isCopied = (viewModel.copiedKey == label)

        return HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.white)
                .frame(width: 56, height: 22)
                .background(isMatched ? Color.green : color)
                .cornerRadius(6)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.displayValue(rawValue))
                    .font(monoValueFont)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if isMatched {
                    Text(L10n.t("✓ 与粘贴的官方校验值完全一致", "✓ Exact match with pasted checksum"))
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundColor(.green)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: {
                viewModel.copySingle(key: label, rawValue: rawValue)
            }) {
                HStack(spacing: 3) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(isCopied ? L10n.t("已复制", "Copied") : L10n.t("复制", "Copy"))
                        .font(.caption)
                }
                .foregroundColor(isCopied ? Color.green : Color.primary)
                .frame(width: 62)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isMatched ? Color.green.opacity(0.10) : Color.clear)
    }

    // MARK: - 粘贴官方校验值快速比对卡片

    private var compareCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.t("粘贴官方校验值快速比对", "Verify Against Official Checksum"))
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
                Spacer()
                compareResultBadge
            }

            HStack(spacing: 8) {
                TextField(L10n.t("粘贴 MD5 / SHA-1 / SHA-256 / SHA-512 自动核对…", "Paste MD5 / SHA-1 / SHA-256 / SHA-512 to verify…"), text: $viewModel.compareInput)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .font(monoInputFont)

                Button(L10n.t("粘贴", "Paste")) {
                    viewModel.pasteForComparison()
                }
                .controlSize(.small)

                if !viewModel.compareInput.isEmpty {
                    Button(L10n.t("清空", "Clear")) {
                        viewModel.compareInput = ""
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(compareBorderColor, lineWidth: viewModel.trimmedCompareInput.isEmpty ? 0.75 : 1.25)
        )
    }

    @ViewBuilder
    private var compareResultBadge: some View {
        if viewModel.trimmedCompareInput.isEmpty {
            Text(L10n.t("自动忽略大小写与空格", "Case & whitespace insensitive"))
                .font(.caption2)
                .foregroundColor(.secondary)
        } else if let alg = viewModel.matchedAlgorithmName {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                Text(L10n.t("完全匹配 (\(alg))", "Match (\(alg))"))
                    .font(.caption)
                    .fontWeight(.semibold)
            }
            .foregroundColor(.green)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                Text(L10n.t("校验值不一致", "Mismatch"))
                    .font(.caption)
                    .fontWeight(.semibold)
            }
            .foregroundColor(.red)
        }
    }

    private var compareBorderColor: Color {
        if viewModel.trimmedCompareInput.isEmpty {
            return Color(NSColor.separatorColor).opacity(0.6)
        }
        return viewModel.matchedAlgorithmName != nil ? Color.green.opacity(0.7) : Color.red.opacity(0.7)
    }

    // MARK: - 底部操作栏（总复制 + 完成并复制关闭）

    private var footerActionBar: some View {
        HStack(spacing: 10) {
            Button(action: {
                viewModel.copyAll()
            }) {
                HStack(spacing: 5) {
                    Image(systemName: viewModel.copiedAllFeedback ? "checkmark.circle.fill" : "doc.on.doc.fill")
                        .font(.caption)
                    Text(viewModel.copiedAllFeedback ? L10n.t("已复制全部值", "Copied All") : L10n.t("复制全部值", "Copy All"))
                        .font(.callout)
                }
                .foregroundColor(viewModel.copiedAllFeedback ? Color.green : Color.primary)
            }

            Spacer()

            Text(L10n.t("点「完成」将同时复制全部值", "Done copies all values & closes"))
                .font(.caption2)
                .foregroundColor(.secondary)

            Button(action: {
                viewModel.onClose?()
            }) {
                Text(L10n.t("关闭", "Close"))
                    .font(.callout)
            }
            .keyboardShortcut(.cancelAction)

            // 移除 .defaultAction 避免用户在其他应用或比对输入框内敲回车时误覆剪贴板并秒关窗口
            Button(action: {
                viewModel.finishAndCopyAll()
            }) {
                Text(L10n.t("完成", "Done"))
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                    .background(Color.accentColor)
                    .cornerRadius(7)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.top, 2)
    }

    private static let decimalFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    private func formatByteCount(_ bytes: Int64) -> String {
        Self.decimalFormatter.string(from: NSNumber(value: bytes)) ?? "\(bytes)"
    }
}

/// 置顶文件校验值展示窗口控制器（采用非抢占 .floating NSPanel，后台算完不强夺输入焦点，点击面板可正常输入与 ⌘V 粘贴）
public final class ChecksumPanelController {
    private var panel: NSPanel?
    private var viewModel: ChecksumPanelViewModel?

    public init() {}

    public func show(report: FileChecksumReport) {
        let work = {
            let vm = ChecksumPanelViewModel(report: report)
            self.viewModel = vm

            let view = ChecksumPanelView(viewModel: vm)
            let hosting = NSHostingView(rootView: view)
            let fitting = hosting.fittingSize
            let targetSize = NSSize(width: max(560, fitting.width), height: max(410, fitting.height))

            let win: NSPanel
            if let existing = self.panel {
                win = existing
                win.title = L10n.t("文件校验值", "File Checksums")
                win.contentView = hosting
                win.setContentSize(targetSize)
                if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(win.frame) }) {
                    win.center()
                }
            } else {
                let newWin = NSPanel(
                    contentRect: NSRect(origin: .zero, size: targetSize),
                    styleMask: [.titled, .closable, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                newWin.title = L10n.t("文件校验值", "File Checksums")
                newWin.isReleasedWhenClosed = false
                newWin.hidesOnDeactivate = false
                newWin.becomesKeyOnlyIfNeeded = true
                newWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                newWin.contentView = hosting
                newWin.center()
                self.panel = newWin
                win = newWin
            }

            win.level = .floating
            vm.isPinned = true
            vm.onTogglePin = { [weak win] pinned in
                win?.level = pinned ? .floating : .normal
            }
            vm.onClose = { [weak win] in
                win?.orderOut(nil)
            }

            // 温和置顶展示，不调用 NSApp.activate 强夺前台应用键盘焦点；用户点击窗口/输入框时自动成为 Key Window
            win.orderFrontRegardless()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    public func dismiss() {
        let work: () -> Void = {
            self.panel?.orderOut(nil)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
