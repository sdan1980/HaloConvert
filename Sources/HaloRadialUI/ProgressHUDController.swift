import Foundation
import AppKit
import SwiftUI
import HaloCore

public enum ProgressHUDState {
    case running(taskID: UUID, title: String, detail: String, progress: Double, queuedCount: Int)
    case success(title: String, detail: String, engine: String, revealURL: URL)
    case cancelled(title: String)
    case failure(title: String, reason: String)
}

public final class ProgressHUDViewModel: ObservableObject {
    @Published public var state: ProgressHUDState = .running(
        taskID: UUID(), title: L10n.t("准备转换...", "Preparing..."), detail: "", progress: 0, queuedCount: 0
    )
    public var onReveal: ((URL) -> Void)?
    public var onCancelTask: ((UUID) -> Void)?
    public var onClose: (() -> Void)?
}

private struct ProgressHUDCapsuleView: View {
    @ObservedObject var viewModel: ProgressHUDViewModel
    @Environment(\.colorScheme) private var colorScheme

    private let monoCaptionFont = Font(NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular))

    var body: some View {
        HStack(spacing: 12) {
            statusIcon
            VStack(alignment: .leading, spacing: 4) {
                Text(titleText)
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(subtitleText)
                    .font(monoCaptionFont)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                if case .running(_, _, _, let p, _) = viewModel.state {
                    ProgressView(value: max(0.02, min(1.0, p)))
                        .progressViewStyle(LinearProgressViewStyle())
                        .frame(width: 220)
                }
            }
            Spacer(minLength: 4)
            trailingControl
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 416)
        .background(
            VisualEffectView(
                material: colorScheme == .dark ? .hudWindow : .popover,
                blendingMode: .behindWindow,
                state: .active
            )
            .overlay(colorScheme == .dark ? Color.black.opacity(0.22) : Color.white.opacity(0.32))
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.10),
                    lineWidth: 0.75
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15.25, style: .continuous)
                .inset(by: 0.75)
                .stroke(
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.75),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.18), radius: 16, x: 0, y: 8)
        .padding(14)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch viewModel.state {
        case .running:
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 30, height: 30)
                ProgressView()
                    .scaleEffect(0.72)
            }
        case .success:
            statusBadgeCircle(symbol: "checkmark", color: Color.green)
        case .cancelled:
            statusBadgeCircle(symbol: "xmark", color: Color.orange)
        case .failure:
            statusBadgeCircle(symbol: "exclamationmark", color: Color.red)
        }
    }

    private func statusBadgeCircle(symbol: String, color: Color) -> some View {
        ZStack {
            Circle()
                .fill(color.opacity(0.16))
                .frame(width: 30, height: 30)
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(color)
        }
    }

    private var titleText: String {
        switch viewModel.state {
        case .running(_, let t, _, _, let q):
            return q > 1 ? L10n.t("\(t)（队列共 \(q) 项）", "\(t) (\(q) queued)") : t
        case .success(let t, _, _, _): return t
        case .cancelled(let t): return t
        case .failure(let t, _): return t
        }
    }

    private var subtitleText: String {
        switch viewModel.state {
        case .running(_, _, let d, let p, _):
            let pct = Int((p * 100).rounded())
            return d.isEmpty ? "\(pct)%" : "\(d) (\(pct)%)"
        case .success(_, let d, let engine, _):
            return "\(d) · \(engine)"
        case .cancelled:
            return L10n.t("已安全中止并清理临时文件", "Safely cancelled and cleaned up")
        case .failure(_, let r):
            return r
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch viewModel.state {
        case .running(let taskID, _, _, _, _):
            Button(L10n.t("取消", "Cancel")) {
                viewModel.onCancelTask?(taskID)
            }
            .buttonStyle(BorderedButtonStyle())
            .controlSize(.small)
        case .success(_, _, _, let revealURL):
            Button(L10n.t("在 Finder 显示", "Show in Finder")) {
                viewModel.onReveal?(revealURL)
                viewModel.onClose?()
            }
            .buttonStyle(BorderedButtonStyle())
            .controlSize(.small)
        case .cancelled, .failure:
            Button(L10n.t("关闭", "Close")) {
                viewModel.onClose?()
            }
            .buttonStyle(BorderedButtonStyle())
            .controlSize(.small)
        }
    }
}

/// 屏幕顶部居中的轻量毛玻璃转换进度胶囊控制器（绑定 taskID 防多任务互相踩踏 + 支持真实取消）
public final class ProgressHUDController {
    private struct RunningTaskEntry {
        let taskID: UUID
        var title: String
        var detail: String
        var progress: Double
        var queuedCount: Int
    }

    private var panel: NSPanel?
    private let viewModel = ProgressHUDViewModel()
    private var autoHideWorkItem: DispatchWorkItem?
    private var activeTaskID: UUID?
    private var runningTasks: [RunningTaskEntry] = []

    public var onCancelTask: ((UUID) -> Void)? {
        didSet { viewModel.onCancelTask = onCancelTask }
    }

    public var currentState: ProgressHUDState { viewModel.state }
    public var trackedRunningTaskCount: Int { runningTasks.count }

    public init() {
        viewModel.onReveal = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        viewModel.onClose = { [weak self] in
            self?.dismiss()
        }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    public func beginTask(taskID: UUID, title: String, queuedCount: Int = 1) {
        onMain {
            let entry = RunningTaskEntry(
                taskID: taskID,
                title: title,
                detail: L10n.t("准备中...", "Preparing..."),
                progress: 0.05,
                queuedCount: max(1, queuedCount)
            )
            self.runningTasks.removeAll { $0.taskID == taskID }
            self.runningTasks.append(entry)
            self.activeTaskID = taskID
            self.autoHideWorkItem?.cancel()
            self.autoHideWorkItem = nil
            self.viewModel.state = .running(
                taskID: entry.taskID,
                title: entry.title,
                detail: entry.detail,
                progress: entry.progress,
                queuedCount: max(self.runningTasks.count, entry.queuedCount)
            )
            self.ensurePanelVisible()
        }
    }

    public func updateProgress(taskID: UUID, title: String, detail: String, progress: Double, queuedCount: Int = 1) {
        onMain {
            // 仅更新仍在运行表中的任务：彻底杜绝已取消/已完成的迟到异步进度复活成幽灵任务卡死 HUD
            guard let idx = self.runningTasks.firstIndex(where: { $0.taskID == taskID }) else { return }
            self.runningTasks[idx].title = title
            self.runningTasks[idx].detail = detail
            self.runningTasks[idx].progress = progress
            self.runningTasks[idx].queuedCount = max(1, queuedCount)
            // 结果横幅（成功/失败/取消）展示期间不抢占画面，仅静默更新后台进度，待横幅计时结束后再恢复展示剩余任务
            guard self.autoHideWorkItem == nil else { return }
            guard self.activeTaskID == nil || self.activeTaskID == taskID else { return }
            self.activeTaskID = taskID
            self.viewModel.state = .running(
                taskID: taskID,
                title: title,
                detail: detail,
                progress: progress,
                queuedCount: max(self.runningTasks.count, queuedCount)
            )
            self.ensurePanelVisible()
        }
    }

    /// 任务静默完成（如校验值已弹出独立面板）：仅移除本任务，若当前无结果横幅且有其他后台任务在跑则立即切回展示剩余任务进度
    public func completeSilently(taskID: UUID) {
        onMain {
            self.runningTasks.removeAll { $0.taskID == taskID }
            guard self.autoHideWorkItem == nil else { return }
            if let remaining = self.runningTasks.last {
                self.activeTaskID = remaining.taskID
                self.viewModel.state = .running(
                    taskID: remaining.taskID,
                    title: remaining.title,
                    detail: remaining.detail,
                    progress: remaining.progress,
                    queuedCount: max(self.runningTasks.count, remaining.queuedCount)
                )
                self.ensurePanelVisible()
            } else if self.activeTaskID == taskID || self.activeTaskID == nil {
                self.dismissInternal()
            }
        }
    }

    public func showSuccess(taskID: UUID, title: String, detail: String, engine: String, revealURL: URL) {
        onMain {
            self.runningTasks.removeAll { $0.taskID == taskID }
            self.activeTaskID = nil
            self.autoHideWorkItem?.cancel()
            self.viewModel.state = .success(title: title, detail: detail, engine: engine, revealURL: revealURL)
            self.ensurePanelVisible()
            self.scheduleAutoDismissOrResume(after: self.runningTasks.isEmpty ? 5.5 : 2.8)
        }
    }

    public func showCancelled(taskID: UUID, title: String) {
        onMain {
            self.runningTasks.removeAll { $0.taskID == taskID }
            self.activeTaskID = nil
            self.autoHideWorkItem?.cancel()
            self.viewModel.state = .cancelled(title: L10n.t("\(title) 已取消", "\(title) Cancelled"))
            self.ensurePanelVisible()
            self.scheduleAutoDismissOrResume(after: self.runningTasks.isEmpty ? 2.5 : 1.5)
        }
    }

    public func showFailure(taskID: UUID? = nil, title: String, reason: String) {
        onMain {
            if let tid = taskID {
                self.runningTasks.removeAll { $0.taskID == tid }
            }
            // 任何并发任务失败都必须向用户反馈，绝不静默丢弃错误
            self.activeTaskID = nil
            self.autoHideWorkItem?.cancel()
            self.viewModel.state = .failure(title: title, reason: reason)
            self.ensurePanelVisible()
            self.scheduleAutoDismissOrResume(after: self.runningTasks.isEmpty ? 6.5 : 4.0)
        }
    }

    public func dismiss() {
        onMain {
            self.dismissInternal()
        }
    }

    private func dismissInternal() {
        self.autoHideWorkItem?.cancel()
        self.autoHideWorkItem = nil
        self.activeTaskID = nil
        self.panel?.orderOut(nil)
        self.panel = nil
    }

    private func scheduleAutoDismissOrResume(after seconds: TimeInterval) {
        self.autoHideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.autoHideWorkItem = nil
            if let remaining = self.runningTasks.last {
                self.activeTaskID = remaining.taskID
                self.viewModel.state = .running(
                    taskID: remaining.taskID,
                    title: remaining.title,
                    detail: remaining.detail,
                    progress: remaining.progress,
                    queuedCount: max(self.runningTasks.count, remaining.queuedCount)
                )
                self.ensurePanelVisible()
            } else {
                self.dismissInternal()
            }
        }
        autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func ensurePanelVisible() {
        guard NSApp != nil else { return }
        if let existing = panel {
            existing.orderFrontRegardless()
            return
        }

        let width: CGFloat = 444
        let height: CGFloat = 108
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = NSRect(
            x: visible.midX - width / 2,
            y: visible.maxY - height - 18,
            width: width,
            height: height
        )

        let hosting = NSHostingView(rootView: ProgressHUDCapsuleView(viewModel: viewModel))
        hosting.frame = NSRect(origin: .zero, size: frame.size)

        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentView = hosting
        p.orderFrontRegardless()
        self.panel = p
    }
}
