import Foundation
import AppKit
import Combine
import SwiftUI
import HaloCore
import HaloConverters
import HaloEventMonitor
import HaloRadialUI

final class AppCoordinator: ObservableObject {
    let settings = AppSettingsStore.shared
    let registry = DefaultConverterRegistry.make()
    let monitor = GlobalTriggerMonitor()
    let radialController = RadialPanelController()
    let hudController = ProgressHUDController()
    let checksumController = ChecksumPanelController()

    @Published var isAccessibilityGranted: Bool = PermissionManager.isAccessibilityGranted
    @Published var isMonitorActive: Bool = false
    @Published var detectedEngines: DetectedOfficeEngines = OfficeEngineDetector.detect()

    private var cancellables = Set<AnyCancellable>()
    private var permissionPollTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var isSyncingLaunchAtLogin = false

    init() {
        // 启动时清扫上次异常退出可能遗留的临时目录
        TempWorkspaceCleaner.cleanupStaleTempItems()

        monitor.triggerModifier = settings.triggerModifier
        monitor.onTrigger = { [weak self] urls, screenPoint in
            self?.presentRadialMenu(for: urls, at: screenPoint)
        }

        hudController.onCancelTask = { [weak self] taskID in
            self?.registry.cancel(taskID: taskID)
        }

        settings.$triggerModifier
            .sink { [weak self] newMod in
                self?.monitor.triggerModifier = newMod
            }
            .store(in: &cancellables)

        // 启动时先与磁盘 LaunchAgent 真实状态对齐，避免用户手动删除 plist 后设置开关失真
        let actualLaunchAtLogin = LaunchAtLoginManager.isEnabled()
        if settings.launchAtLogin != actualLaunchAtLogin {
            settings.launchAtLogin = actualLaunchAtLogin
        }
        if actualLaunchAtLogin {
            LaunchAtLoginManager.syncPathIfEnabled()
        }

        settings.$launchAtLogin
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self = self, !self.isSyncingLaunchAtLogin else { return }
                do {
                    try LaunchAtLoginManager.setEnabled(enabled)
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.isSyncingLaunchAtLogin = true
                        self.settings.launchAtLogin = LaunchAtLoginManager.isEnabled()
                        self.isSyncingLaunchAtLogin = false
                        self.hudController.showFailure(
                            title: L10n.t("开机自启设置失败", "Launch at Login Failed"),
                            reason: error.localizedDescription
                        )
                    }
                }
            }
            .store(in: &cancellables)

        refreshPermissionsAndStartMonitor()
        if !isMonitorActive {
            startPermissionWatcher()
        }
        observeSystemWake()
    }

    deinit {
        shutdown()
    }

    /// 退出或收到终止信号时彻底释放事件钩子、取消活跃任务、强杀子进程组与清理临时文件
    func shutdown() {
        stopPermissionWatcher()
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        radialController.dismiss()
        hudController.dismiss()
        checksumController.dismiss()
        monitor.stop()
        registry.cancelAll()
        TempWorkspaceCleaner.cleanupStaleTempItems()
    }

    func refreshPermissionsAndStartMonitor() {
        let granted = PermissionManager.isAccessibilityGranted
        isAccessibilityGranted = granted
        if granted {
            if !monitor.isRunning {
                isMonitorActive = monitor.start()
            } else {
                isMonitorActive = true
            }
            // 授权成功且监听已启动，立即停止 2 秒轮询定时器以实现零空耗；若短暂启动失败（如唤醒初期）保持轮询自愈
            if isMonitorActive {
                stopPermissionWatcher()
            } else {
                startPermissionWatcher()
            }
        } else {
            monitor.stop()
            isMonitorActive = false
            startPermissionWatcher()
        }
    }

    func refreshDetectedEngines() {
        detectedEngines = OfficeEngineDetector.detect()
    }

    /// 仅触发 macOS 原生辅助功能授权弹窗（由用户自行点击弹窗中的「打开系统设置」跳转并自动关闭弹窗）
    func requestAccessibility() {
        PermissionManager.requestAccessibilityPermission()
        startPermissionWatcher()
    }

    /// 兜底入口：直接跳转到「系统设置 → 隐私与安全性 → 辅助功能」（不弹系统窗，供系统静默跳过弹窗时使用）
    func openAccessibilitySettingsDirectly() {
        PermissionManager.openAccessibilitySettings()
        startPermissionWatcher()
    }

    /// 仅在未授权期间开启定时轮询，一旦勾选授权并启动监听立刻停止，绝不终生空耗 CPU
    private func startPermissionWatcher() {
        guard permissionPollTimer == nil else { return }
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let granted = PermissionManager.isAccessibilityGranted
            if granted != self.isAccessibilityGranted || (granted && !self.monitor.isRunning) {
                self.refreshPermissionsAndStartMonitor()
            }
        }
    }

    private func stopPermissionWatcher() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    /// 系统从休眠唤醒后，自动检测 CGEventTap 是否仍存活，若被系统挂起则无缝重建
    private func observeSystemWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self?.refreshPermissionsAndStartMonitor()
            }
        }
    }

    func presentRadialMenu(for rawURLs: [URL], at screenPoint: NSPoint) {
        let validURLs = FileClassifier.validRegularFiles(from: rawURLs)
        guard !validURLs.isEmpty else {
            hudController.showFailure(
                title: L10n.t("未检测到可转换文件", "No Valid Files Detected"),
                reason: L10n.t("所选项目不存在、不可读或均为文件夹", "Selected items do not exist, are unreadable, or are folders")
            )
            return
        }

        let nodes = registry.menuNodes(for: validURLs)
        guard !nodes.isEmpty else {
            let ext = validURLs.first?.pathExtension.uppercased() ?? "FILE"
            hudController.showFailure(
                title: L10n.t("暂不支持该文件组合", "Unsupported Selection"),
                reason: validURLs.count > 1
                    ? L10n.t("多选仅支持全为图片或全为 PDF", "Multi-select supports all-images or all-PDFs only")
                    : L10n.t("当前未注册 .\(ext) 的处理方案", "No actions registered for .\(ext)")
            )
            return
        }

        radialController.show(
            at: screenPoint,
            urls: validURLs,
            nodes: nodes,
            enableHaptics: settings.enableHaptics
        ) { [weak self] action in
            self?.runConversion(urls: validURLs, action: action)
        }
    }

    private func runConversion(urls: [URL], action: ConversionAction) {
        let snapshot = settings.snapshot
        let token = CancellationToken()
        let request = ConversionRequest(
            inputURLs: urls,
            action: action,
            settings: snapshot,
            cancellationToken: token
        )
        let inputDesc = urls.count == 1
            ? urls[0].lastPathComponent
            : L10n.plural(
                urls.count - 1,
                zh: "\(urls[0].lastPathComponent) 等 \(urls.count) 个文件",
                enSingular: "\(urls[0].lastPathComponent) +1 file",
                enPlural: "\(urls[0].lastPathComponent) +\(urls.count - 1) files"
            )

        let taskID = UUID()
        hudController.beginTask(
            taskID: taskID,
            title: action.displayTitle,
            queuedCount: max(1, registry.pendingOrRunningCount + 1)
        )

        registry.execute(
            taskID: taskID,
            request: request,
            progress: { [weak self] value, detail in
                guard let self = self else { return }
                self.hudController.updateProgress(
                    taskID: taskID,
                    title: action.displayTitle,
                    detail: detail,
                    progress: value,
                    queuedCount: max(1, self.registry.pendingOrRunningCount)
                )
            },
            completion: { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let res):
                    if let report = res.checksumReport {
                        self.hudController.completeSilently(taskID: taskID)
                        self.checksumController.show(report: report)
                    } else {
                        self.hudController.showSuccess(
                            taskID: taskID,
                            title: L10n.t("\(action.displayTitle) 完成", "\(action.displayTitle) Done"),
                            detail: res.summary,
                            engine: res.engineUsed,
                            revealURL: res.primaryRevealURL
                        )
                    }
                    self.settings.appendHistory(
                        ConversionHistoryItem(
                            title: action.displayTitle,
                            inputDescription: inputDesc,
                            outputPath: res.primaryRevealURL.path,
                            engineUsed: res.engineUsed
                        )
                    )
                case .failure(let error):
                    if let convErr = error as? ConversionError, convErr == .cancelled {
                        self.hudController.showCancelled(taskID: taskID, title: action.displayTitle)
                    } else {
                        self.hudController.showFailure(
                            taskID: taskID,
                            title: L10n.t("\(action.displayTitle) 失败", "\(action.displayTitle) Failed"),
                            reason: error.localizedDescription
                        )
                    }
                }
            }
        )
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var preferencesWindow: NSWindow?
    private let coordinator = AppCoordinator()
    private let instanceLock: SingleInstanceLock
    private var didCleanUp = false
    private var languageCancellable: AnyCancellable?

    init(instanceLock: SingleInstanceLock) {
        self.instanceLock = instanceLock
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let icon = NSImage(systemSymbolName: "circle.hexagongrid.circle", accessibilityDescription: "HaloConvert") {
                icon.isTemplate = true
                button.image = icon
            } else {
                button.title = "◎"
            }
            button.action = #selector(togglePopover(_:))
            button.target = self

            // 叠加透明文件拖放视图：支持直接将 Finder 文件拖至菜单栏图标松手即呼出光环（免辅助功能权限也可用）
            let dropView = StatusBarFileDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onDragHighlight = { [weak button] highlighted in
                button?.highlight(highlighted)
            }
            dropView.onClick = { [weak self] in
                self?.togglePopover(nil)
            }
            dropView.onDropFiles = { [weak self, weak button] urls in
                guard let self = self else { return }
                self.closePopover()
                let anchor: NSPoint
                if let winFrame = button?.window?.frame {
                    anchor = NSPoint(x: winFrame.midX, y: winFrame.minY - 140)
                } else if let screen = NSScreen.main {
                    anchor = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY)
                } else {
                    anchor = NSEvent.mouseLocation
                }
                self.coordinator.presentRadialMenu(for: urls, at: anchor)
            }
            button.addSubview(dropView)
        }

        let contentView = MenuBarPopoverView(
            coordinator: coordinator,
            settings: coordinator.settings,
            onOpenPreferences: { [weak self] in
                self?.closePopover()
                self?.openPreferencesWindow()
            },
            onRequestAccessibility: { [weak self] in
                self?.closePopover()
                self?.coordinator.requestAccessibility()
            },
            onOpenAccessibilitySettings: { [weak self] in
                self?.closePopover()
                self?.coordinator.openAccessibilitySettingsDirectly()
            }
        )

        popover = NSPopover()
        popover.contentSize = NSSize(width: 356, height: 410)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: contentView)

        installMainMenu()

        // 语言实时切换时同步重建顶部主菜单并刷新已打开的设置窗口标题
        languageCancellable = coordinator.settings.$appLanguage
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.installMainMenu()
                self?.preferencesWindow?.title = L10n.t("HaloConvert 设置", "HaloConvert Settings")
            }

        // 首次启动且未授权时，自动弹出菜单栏引导面板
        if !coordinator.isAccessibilityGranted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.showPopoverIfNeeded()
            }
        }
    }

    /// 配置标准 macOS 菜单栏（使校验值输入框的 ⌘V/⌘C/⌘A/⌘X/⌘Z 及全局 ⌘,/⌘W/⌘Q 完整生效）
    private func installMainMenu() {
        let mainMenu = NSMenu()

        // App 菜单
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "HaloConvert")
        let prefsItem = NSMenuItem(
            title: L10n.t("设置…", "Settings…"),
            action: #selector(openPreferencesMenuAction(_:)),
            keyEquivalent: ","
        )
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(
            title: L10n.t("退出 HaloConvert", "Quit HaloConvert"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit 菜单（支持 TextField ⌘Z / ⌘X / ⌘C / ⌘V / ⌘A）
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: L10n.t("编辑", "Edit"))
        editMenu.addItem(NSMenuItem(title: L10n.t("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: L10n.t("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: L10n.t("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: L10n.t("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: L10n.t("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: L10n.t("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window 菜单
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: L10n.t("窗口", "Window"))
        windowMenu.addItem(NSMenuItem(title: L10n.t("关闭窗口", "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: L10n.t("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openPreferencesMenuAction(_ sender: Any?) {
        closePopover()
        openPreferencesWindow()
    }

    private func showPopoverIfNeeded() {
        guard !popover.isShown else { return }
        togglePopover(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        performGracefulCleanup()
    }

    func performGracefulCleanup() {
        guard !didCleanUp else { return }
        didCleanUp = true
        coordinator.shutdown()
        instanceLock.release()
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            coordinator.refreshPermissionsAndStartMonitor()
            coordinator.refreshDetectedEngines()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    private func openPreferencesWindow() {
        if let existing = preferencesWindow {
            existing.title = L10n.t("HaloConvert 设置", "HaloConvert Settings")
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let prefView = PreferencesView(coordinator: coordinator, settings: coordinator.settings)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 530),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.t("HaloConvert 设置", "HaloConvert Settings")
        window.toolbarStyle = .preference
        window.collectionBehavior = [.moveToActiveSpace]
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: prefView)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        preferencesWindow = window
    }
}

/// 覆盖在菜单栏图标上的轻量文件拖放接收器（支持拖放单/多文件即刻呼出光环，同时完整保留左键点击弹窗）
private final class StatusBarFileDropView: NSView {
    var onClick: (() -> Void)?
    var onDragHighlight: ((Bool) -> Void)?
    var onDropFiles: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        // 放行 ⌘+拖拽，保留 macOS 原生菜单栏图标重排交互
        if event.modifierFlags.contains(.command) {
            super.mouseDown(with: event)
            return
        }
        onClick?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return [] }
        onDragHighlight?(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragHighlight?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onDragHighlight?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDragHighlight?(false)
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        DispatchQueue.main.async { [weak self] in
            self?.onDropFiles?(urls)
        }
        return true
    }

    private func extractFileURLs(from info: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let items = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return items
    }
}
