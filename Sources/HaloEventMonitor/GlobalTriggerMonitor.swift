import Foundation
import AppKit
import CoreGraphics
import HaloCore

/// 负责隔离拖拽识别状态机，便于纯单元测试独立验证单击/拖拽阈值与补发决策
public enum ClickDragDecision: Equatable {
    case keepTracking
    case replayDrag(downLocation: CGPoint)
    case triggerClick(clickLocation: CGPoint)
}

public struct ClickDragStateMachine {
    public let dragThreshold: CGFloat
    public private(set) var isTracking: Bool = false
    public private(set) var downLocation: CGPoint = .zero

    public init(dragThreshold: CGFloat = 5.0) {
        self.dragThreshold = dragThreshold
    }

    public mutating func beginTracking(at point: CGPoint) {
        isTracking = true
        downLocation = point
    }

    public mutating func handleDragged(to point: CGPoint) -> ClickDragDecision? {
        guard isTracking else { return nil }
        let dist = hypot(point.x - downLocation.x, point.y - downLocation.y)
        if dist > dragThreshold {
            let origin = downLocation
            isTracking = false
            return .replayDrag(downLocation: origin)
        }
        return .keepTracking
    }

    public mutating func handleMouseUp(at point: CGPoint) -> ClickDragDecision? {
        guard isTracking else { return nil }
        isTracking = false
        return .triggerClick(clickLocation: point)
    }

    public mutating func reset() {
        isTracking = false
    }
}

/// 全局快捷键 + 左键单击拦截器：
/// - 运行在独立后台专用 Thread 的 CFRunLoop 上，彻底与主线程解耦，绝不会卡死系统鼠标
/// - 单次 50ms 超时 AX 查询，绝不阻塞 WindowServer
/// - 拖拽超 5pt 时自动补发带内部魔数的原始 leftMouseDown，真正无损兼容 Finder 原生 Option + 拖拽复制
/// - 严格的会话生命周期同步（stop 等待后台线程退出并 CFMachPortInvalidate），彻底消除 Data Race 与 Use-After-Free
public final class GlobalTriggerMonitor {
    /// 合成补发事件魔数，用于识别自身补发的 leftMouseDown 防止重入死循环
    public static let syntheticEventMagic: Int64 = 0x48414C4F524550 // "HALOREP"

    private let lifecycleLock = NSLock()
    private let stateLock = NSLock()
    private var _triggerModifier: TriggerModifier = .option
    private var _isEnabled: Bool = true
    private var _isRunning: Bool = false
    private var isStopping: Bool = false
    private var cancelledSessions: Set<UUID> = []
    private var triggerGeneration: UInt64 = 0

    private var activeSessionID: UUID?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var tapExitSemaphore: DispatchSemaphore?

    // 以下状态仅在 tapThread 单线程内访问（零跨线程竞争）
    // 12pt 拖拽阈值：兼容快速移动鼠标后按下 Option+左键时的手部惯性微移，同时无损保留 Option+拖拽复制
    private var dragState = ClickDragStateMachine(dragThreshold: 12.0)
    private var pendingDownEvent: CGEvent?
    private var pendingClickedURL: URL?

    // 串行后台解析选区队列，防止快速连点触发并发 Finder 查询冲突
    private let resolveQueue = DispatchQueue(label: "com.haloconvert.selection-resolve", qos: .userInteractive)

    public var triggerModifier: TriggerModifier {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _triggerModifier }
        set { stateLock.lock(); _triggerModifier = newValue; stateLock.unlock() }
    }

    public var isEnabled: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isEnabled }
        set { stateLock.lock(); _isEnabled = newValue; stateLock.unlock() }
    }

    /// 检查本地运行标志且真实校验系统 CGEventTap 端口当前仍处于启用状态（供系统休眠唤醒后自检）
    public var isRunning: Bool {
        stateLock.lock()
        let running = _isRunning
        let tap = eventTap
        stateLock.unlock()
        guard running, let port = tap else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    /// 回调参数：(选中的文件 URL 列表, AppKit 坐标系屏幕点 [左下角原点])
    public var onTrigger: (([URL], NSPoint) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
        guard PermissionManager.isAccessibilityGranted else {
            return false
        }

        final class StartOutcome {
            let lock = NSLock()
            var succeeded = false
        }
        let outcome = StartOutcome()
        let startSem = DispatchSemaphore(value: 0)
        let exitSem = DispatchSemaphore(value: 0)
        let sessionID = UUID()

        stateLock.lock()
        isStopping = false
        stateLock.unlock()

        // 持有强引用直至 tapThread 彻底停止并失效 CFMachPort，彻底根治 Use-After-Free
        let retainedSelf = Unmanaged.passRetained(self).toOpaque()

        let thread = Thread {
            let monitor = Unmanaged<GlobalTriggerMonitor>.fromOpaque(retainedSelf).takeUnretainedValue()
            defer {
                exitSem.signal()
                Unmanaged<GlobalTriggerMonitor>.fromOpaque(retainedSelf).release()
            }

            let mask =
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.leftMouseDragged.rawValue) |
                (1 << CGEventType.leftMouseUp.rawValue)

            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(mask),
                callback: { _, type, event, userInfo in
                    guard let userInfo = userInfo else {
                        return Unmanaged.passUnretained(event)
                    }
                    let m = Unmanaged<GlobalTriggerMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                    return m.handleEvent(type: type, event: event)
                },
                userInfo: retainedSelf
            ) else {
                startSem.signal()
                return
            }

            // 若主线程 start() 已超时放弃本会话或已调用 stop()，立即销毁退出，绝不留下幽灵钩子
            monitor.stateLock.lock()
            let aborted = monitor.isStopping || monitor.cancelledSessions.remove(sessionID) != nil
            if aborted {
                monitor.stateLock.unlock()
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                startSem.signal()
                return
            }
            let rl = CFRunLoopGetCurrent()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            monitor.activeSessionID = sessionID
            monitor.eventTap = tap
            monitor.tapRunLoop = rl
            monitor.tapExitSemaphore = exitSem
            monitor._isRunning = true
            monitor.stateLock.unlock()

            outcome.lock.lock()
            outcome.succeeded = true
            outcome.lock.unlock()
            startSem.signal()

            CFRunLoopRun()

            // 退出前彻底失效端口并清理本线程私有状态（绝不覆写其他新会话的状态）
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            monitor.dragState.reset()
            monitor.pendingDownEvent = nil
            monitor.pendingClickedURL = nil

            monitor.stateLock.lock()
            if monitor.activeSessionID == sessionID {
                monitor.activeSessionID = nil
                monitor.eventTap = nil
                monitor.tapRunLoop = nil
                monitor.tapExitSemaphore = nil
                monitor._isRunning = false
            }
            monitor.stateLock.unlock()
        }

        thread.name = "com.haloconvert.event-tap"
        thread.qualityOfService = .userInteractive
        stateLock.lock()
        self.tapThread = thread
        stateLock.unlock()
        thread.start()

        if startSem.wait(timeout: .now() + 2.0) == .timedOut {
            stateLock.lock()
            cancelledSessions.insert(sessionID)
            stateLock.unlock()
            stopLocked()
            return false
        }
        outcome.lock.lock()
        let ok = outcome.succeeded
        outcome.lock.unlock()
        return ok
    }

    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        stateLock.lock()
        isStopping = true
        triggerGeneration &+= 1
        let rl = tapRunLoop
        let tap = eventTap
        let exitSem = tapExitSemaphore
        let currentTapThread = tapThread
        tapThread = nil
        stateLock.unlock()

        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl = rl {
            CFRunLoopStop(rl)
        }
        // 等待旧 tapThread 彻底退出并失效 CFMachPort，避免快速重启或 deinit 竞态
        if let sem = exitSem, Thread.current != currentTapThread {
            _ = sem.wait(timeout: .now() + 1.5)
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let tap = eventTap
            let stopping = isStopping
            stateLock.unlock()
            let shouldReenable = !stopping && (type == .tapDisabledByTimeout || PermissionManager.isAccessibilityGranted)
            if shouldReenable, let tap = tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            dragState.reset()
            pendingDownEvent = nil
            pendingClickedURL = nil
            return Unmanaged.passUnretained(event)
        }

        // 放行自身补发的合成事件，杜绝重入死循环
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMagic {
            return Unmanaged.passUnretained(event)
        }

        guard isEnabled else {
            dragState.reset()
            pendingDownEvent = nil
            pendingClickedURL = nil
            return Unmanaged.passUnretained(event)
        }

        let location = event.location

        switch type {
        case .leftMouseDown:
            // 先做零耗时整数修饰键过滤，未按目标修饰键立即透传
            if matchesModifier(flags: event.flags) {
                // 单次 20ms AX 超时 + 35ms 硬总预算，绝不阻塞 CGEventTap / WindowServer
                let probe = FinderSelectionReader.probeFinderClick(
                    atCGPoint: location,
                    messagingTimeout: 0.02,
                    totalBudgetSeconds: 0.035
                )
                if probe.shouldIntercept {
                    dragState.beginTracking(at: location)
                    pendingDownEvent = event.copy()
                    pendingClickedURL = probe.clickedURL
                    return nil // 暂存按下事件，避免破坏 Finder 多选；若后续拖动超 12pt 自动补发给 Finder
                }
            }
            dragState.reset()
            pendingDownEvent = nil
            pendingClickedURL = nil
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            if let decision = dragState.handleDragged(to: location) {
                switch decision {
                case .keepTracking:
                    return nil // 仍在 5pt 点击抖动容差内，暂不误触发拖动
                case .replayDrag:
                    // 确认为用户真实拖拽（如 Option + 拖拽复制）：立即补发原始按下事件再放行本次拖拽
                    if let savedDown = pendingDownEvent {
                        savedDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
                        savedDown.post(tap: .cgAnnotatedSessionEventTap)
                    }
                    pendingDownEvent = nil
                    pendingClickedURL = nil
                    return Unmanaged.passUnretained(event)
                case .triggerClick:
                    break
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp:
            if let decision = dragState.handleMouseUp(at: location),
               case .triggerClick(let clickPoint) = decision {
                let clickedURL = pendingClickedURL
                pendingDownEvent = nil
                pendingClickedURL = nil

                stateLock.lock()
                triggerGeneration &+= 1
                let myGen = triggerGeneration
                stateLock.unlock()

                resolveQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.stateLock.lock()
                    let stillFreshBefore = (self.triggerGeneration == myGen) && self._isEnabled && !self.isStopping
                    self.stateLock.unlock()
                    guard stillFreshBefore else { return }

                    let files = FinderSelectionReader.resolveClickedFiles(
                        atCGPoint: clickPoint,
                        precomputedClickedURL: clickedURL
                    )
                    guard !files.isEmpty else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.stateLock.lock()
                        let stillFreshAfter = (self.triggerGeneration == myGen) && self._isEnabled && !self.isStopping
                        self.stateLock.unlock()
                        guard stillFreshAfter else { return }
                        let appKitPoint = self.cgPointToAppKitScreenPoint(clickPoint)
                        self.onTrigger?(files, appKitPoint)
                    }
                }
                return nil
            }
            pendingDownEvent = nil
            pendingClickedURL = nil
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func matchesModifier(flags: CGEventFlags) -> Bool {
        let relevant: CGEventFlags = [.maskAlternate, .maskControl, .maskCommand, .maskShift]
        let current = flags.intersection(relevant)

        switch triggerModifier {
        case .option:
            return current == .maskAlternate
        case .control:
            return current == .maskControl
        case .commandShift:
            return current == [.maskCommand, .maskShift]
        case .controlOption:
            return current == [.maskControl, .maskAlternate]
        }
    }

    private func cgPointToAppKitScreenPoint(_ cgPoint: CGPoint) -> NSPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        return NSPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
    }
}
