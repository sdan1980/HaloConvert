import Foundation
import AppKit
import SwiftUI
import HaloCore

/// 真正不抢占系统应用焦点的透明悬浮面板
private final class FloatingRadialPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 负责在光标触发点周围弹出并管理圆角毛玻璃径向菜单（零焦点抢占 + 屏幕边缘智能防裁切）
public final class RadialPanelController {
    private var panel: FloatingRadialPanel?
    private let viewModel = RadialMenuViewModel()
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalMoveMonitor: Any?
    private var localMoveMonitor: Any?

    private let panelSize: CGFloat = 440

    public init() {}

    deinit {
        dismiss()
    }

    public func show(
        at screenPoint: NSPoint,
        urls: [URL],
        nodes: [ConversionNode],
        enableHaptics: Bool,
        onSelectAction: @escaping (ConversionAction) -> Void
    ) {
        dismiss()

        viewModel.onSelectAction = { [weak self] action in
            self?.dismiss()
            onSelectAction(action)
        }
        viewModel.onDismiss = { [weak self] in
            self?.dismiss()
        }
        let clampedFrame = clampedPanelFrame(centeredAt: screenPoint)
        let dx = clampedFrame.midX - screenPoint.x
        let dy = clampedFrame.midY - screenPoint.y
        let cursorStartsAtCenter = hypot(dx, dy) <= 44.0
        viewModel.configure(
            urls: urls,
            nodes: nodes,
            enableHaptics: enableHaptics,
            initiallyCenterHovered: cursorStartsAtCenter
        )
        let hostingView = NSHostingView(rootView: RadialMenuView(viewModel: viewModel))
        hostingView.frame = NSRect(origin: .zero, size: clampedFrame.size)

        let panel = FloatingRadialPanel(
            contentRect: clampedFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.contentView = hostingView

        self.panel = panel
        // 使用 orderFrontRegardless() 悬浮展示，绝不调用 NSApp.activate 或 makeKey 抢占 Finder 窗口焦点
        panel.orderFrontRegardless()

        // 在非激活面板（canBecomeKey == false）下，SwiftUI .onHover 在 Finder 为前台时可能不触发；
        // 用全局 + 本地 mouseMoved 按真实屏幕坐标到圆心的欧氏距离精确驱动中心悬停胶囊（关闭即销毁，零常驻开销）
        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.updateCenterHoverFromMouse()
        }
        localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.updateCenterHoverFromMouse()
            return event
        }
        // 弹出瞬间以当前真实鼠标位置再同步一次悬停态
        updateCenterHoverFromMouse()

        // 点击圆环外部自动关闭（同时覆盖其他应用与本应用自身偏好设置/校验值窗口）
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, let p = self.panel else { return }
            let loc = NSEvent.mouseLocation
            if !p.frame.contains(loc) {
                self.dismiss()
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, let p = self.panel else { return event }
            let loc = NSEvent.mouseLocation
            if !p.frame.contains(loc) {
                self.dismiss()
            }
            return event
        }

        // 在不抢焦点的前提下，同时支持全局 Esc 与本地 Esc 关闭光环
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                DispatchQueue.main.async { self?.dismiss() }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.dismiss()
                return nil
            }
            return event
        }
    }

    public func dismiss() {
        viewModel.resetPendingAnimations()
        if let gm = globalClickMonitor {
            NSEvent.removeMonitor(gm)
            globalClickMonitor = nil
        }
        if let lcm = localClickMonitor {
            NSEvent.removeMonitor(lcm)
            localClickMonitor = nil
        }
        if let gk = globalKeyMonitor {
            NSEvent.removeMonitor(gk)
            globalKeyMonitor = nil
        }
        if let lm = localKeyMonitor {
            NSEvent.removeMonitor(lm)
            localKeyMonitor = nil
        }
        if let gmm = globalMoveMonitor {
            NSEvent.removeMonitor(gmm)
            globalMoveMonitor = nil
        }
        if let lmm = localMoveMonitor {
            NSEvent.removeMonitor(lmm)
            localMoveMonitor = nil
        }
        panel?.orderOut(nil)
        panel = nil
    }

    private func updateCenterHoverFromMouse() {
        guard let p = self.panel else { return }
        let loc = NSEvent.mouseLocation
        let dist = hypot(loc.x - p.frame.midX, loc.y - p.frame.midY)
        viewModel.setCenterHovered(dist <= 44.0)
    }

    /// 边缘防裁切：自动检测触发点所在屏幕的可见区域，将圆心平滑内移，确保三层环永不跑出屏幕
    private func clampedPanelFrame(centeredAt point: NSPoint) -> NSRect {
        let half = panelSize / 2
        var originX = point.x - half
        var originY = point.y - half

        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
        if let visible = targetScreen?.visibleFrame {
            let margin: CGFloat = 12
            let minX = visible.minX + margin
            let maxX = visible.maxX - panelSize - margin
            let minY = visible.minY + margin
            let maxY = visible.maxY - panelSize - margin

            originX = min(max(originX, minX), max(minX, maxX))
            originY = min(max(originY, minY), max(minY, maxY))
        }

        return NSRect(x: originX, y: originY, width: panelSize, height: panelSize)
    }
}
