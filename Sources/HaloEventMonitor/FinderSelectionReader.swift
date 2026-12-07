import Foundation
import AppKit
import ApplicationServices
import HaloCore

/// 精准识别光标下方（Finder 窗口或桌面图标）被点击的文件以及圈选的多文件列表
public enum FinderSelectionReader {

    public struct FinderClickProbe {
        public let clickedURL: URL?
        public let shouldIntercept: Bool

        public init(clickedURL: URL?, shouldIntercept: Bool) {
            self.clickedURL = clickedURL
            self.shouldIntercept = shouldIntercept
        }
    }

    private static let chromeRoles: Set<String> = [
        "AXToolbar", "AXButton", "AXMenuBar", "AXTitleBar",
        "AXScrollBar", "AXTabGroup", "AXPopUpButton", "AXMenuButton",
        "AXRadioButton", "AXCheckBox",
        "AXDisclosureTriangle", "AXSplitter", "AXSortButton"
    ]

    private static let fileContainerRoles: Set<String> = [
        "AXOutline", "AXList", "AXBrowser", "AXScrollArea", "AXGroup"
    ]

    private static let rowOrItemRoles: Set<String> = [
        "AXRow", "AXOutlineRow", "AXCell", "AXIcon", "AXImage", "AXTextField", "AXStaticText"
    ]

    /// 综合探测光标下方的 Finder 点击目标（兼容列表视图任意列、分栏视图、图标视图与桌面多选）：
    /// 1. 若命中的是 Finder 窗口工具栏/按钮等 Chrome，立即放行
    /// 2. 向上遍历父节点 + 在 AXRow/AXGroup 内向下检查子节点，提取被点文件 URL
    /// 3. 若处于 Finder 文件区域且当前存在已选中项（含多选后移动鼠标点中某选中行/边框），
    ///    即拦截 Option+左键防止透传给 Finder 导致多选失效
    public static func probeFinderClick(
        atCGPoint cgPoint: CGPoint,
        messagingTimeout: Float = 0.02,
        totalBudgetSeconds: TimeInterval = 0.035
    ) -> FinderClickProbe {
        let deadline = CFAbsoluteTimeGetCurrent() + max(0.015, totalBudgetSeconds)
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)

        var elementRef: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(systemWide, Float(cgPoint.x), Float(cgPoint.y), &elementRef)
        guard status == .success, let hitElement = elementRef else {
            return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(hitElement, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "com.apple.finder" else {
            return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
        }

        var current = hitElement
        var enclosingContainer: AXUIElement? = nil
        var hitRowOrItem = false

        for depth in 0..<10 {
            if CFAbsoluteTimeGetCurrent() >= deadline { break }
            AXUIElementSetMessagingTimeout(current, messagingTimeout)
            let role = elementRole(current)

            // 命中工具栏、标题栏、关闭/最小化按钮或滚动条时绝不拦截
            if let r = role, chromeRoles.contains(r) {
                return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
            }

            if depth <= 2, let r = role, rowOrItemRoles.contains(r) {
                hitRowOrItem = true
            }

            if let url = extractFileURL(from: current) {
                // 目录不拦截：完整放行 Finder 原生 Option+点击文件夹与递归展开行为
                if isDirectoryURL(url) {
                    return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
                }
                return FinderClickProbe(clickedURL: url, shouldIntercept: true)
            }

            // 列表视图点在「大小/修改日期/种类」列或整行高亮蓝条时，AXURL 往往挂在同行的首个单元格子节点上
            if CFAbsoluteTimeGetCurrent() < deadline,
               let r = role, (r == "AXRow" || r == "AXOutlineRow" || (depth <= 2 && r == "AXGroup")) {
                if let childURL = extractFileURLFromChildren(
                    of: current,
                    maxDepth: 2,
                    messagingTimeout: messagingTimeout,
                    deadline: deadline
                ) {
                    if isDirectoryURL(childURL) {
                        return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
                    }
                    return FinderClickProbe(clickedURL: childURL, shouldIntercept: true)
                }
            }

            if enclosingContainer == nil, let r = role, fileContainerRoles.contains(r) {
                enclosingContainer = current
            }

            var parentValue: AnyObject?
            if AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentValue) == .success,
               let parentObj = parentValue,
               CFGetTypeID(parentObj) == AXUIElementGetTypeID() {
                current = (parentObj as! AXUIElement)
            } else {
                break
            }
        }

        // 多选兜底救援：严格受限于总预算 deadline 且最多检查前 10 个已选项，绝不阻塞 CGEventTap / WindowServer
        if CFAbsoluteTimeGetCurrent() < deadline {
            let selectedElements = selectedFinderChildren(
                container: enclosingContainer,
                finderPID: pid,
                messagingTimeout: messagingTimeout
            )
            if !selectedElements.isEmpty {
                for selElem in selectedElements.prefix(10) {
                    if CFAbsoluteTimeGetCurrent() >= deadline { break }
                    AXUIElementSetMessagingTimeout(selElem, messagingTimeout)
                    if let frame = elementFrame(selElem), frame.insetBy(dx: -8, dy: -8).contains(cgPoint) {
                        let url = extractFileURL(from: selElem)
                            ?? extractFileURLFromChildren(
                                of: selElem,
                                maxDepth: 1,
                                messagingTimeout: messagingTimeout,
                                deadline: deadline
                            )
                        if let u = url, isDirectoryURL(u) {
                            return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
                        }
                        return FinderClickProbe(clickedURL: url, shouldIntercept: true)
                    }
                }
                if selectedElements.count >= 2 && hitRowOrItem {
                    return FinderClickProbe(clickedURL: nil, shouldIntercept: true)
                }
            }
        }

        return FinderClickProbe(clickedURL: nil, shouldIntercept: false)
    }

    /// 兼容旧签名：返回光标下方的 Finder 文件 URL（透传超时预算，避免后台 120ms 兜底被默认 35ms 截断）
    public static func finderFileURL(atCGPoint cgPoint: CGPoint, messagingTimeout: Float = 0.08) -> URL? {
        let budget = max(0.035, TimeInterval(messagingTimeout) * 2.5)
        return probeFinderClick(
            atCGPoint: cgPoint,
            messagingTimeout: messagingTimeout,
            totalBudgetSeconds: budget
        ).clickedURL
    }

    private static func elementRole(_ element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func elementFrame(_ element: AXUIElement) -> CGRect? {
        var posVal: AnyObject?
        var sizeVal: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posObj = posVal, let sizeObj = sizeVal,
              CFGetTypeID(posObj) == AXValueGetTypeID(),
              CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posObj as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeObj as! AXValue, .cgSize, &sz),
              sz.width > 0, sz.height > 0 else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func isDirectoryURL(_ url: URL) -> Bool {
        if url.hasDirectoryPath { return true }
        var st = stat()
        guard stat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func extractFileURL(from element: AXUIElement) -> URL? {
        var value: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success {
            if let url = value as? URL, url.isFileURL {
                return url.standardizedFileURL
            }
            if let str = value as? String, let url = URL(string: str), url.isFileURL {
                return url.standardizedFileURL
            }
        }
        return nil
    }

    private static func extractFileURLFromChildren(
        of element: AXUIElement,
        maxDepth: Int,
        messagingTimeout: Float,
        deadline: CFAbsoluteTime
    ) -> URL? {
        guard maxDepth > 0, CFAbsoluteTimeGetCurrent() < deadline else { return nil }
        var childrenVal: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenVal) == .success,
              let children = childrenVal as? [AXUIElement], !children.isEmpty else {
            return nil
        }
        for child in children.prefix(4) {
            if CFAbsoluteTimeGetCurrent() >= deadline { break }
            AXUIElementSetMessagingTimeout(child, messagingTimeout)
            if let url = extractFileURL(from: child) {
                return url
            }
            if maxDepth > 1,
               let nested = extractFileURLFromChildren(
                   of: child,
                   maxDepth: maxDepth - 1,
                   messagingTimeout: messagingTimeout,
                   deadline: deadline
               ) {
                return nested
            }
        }
        return nil
    }

    private static func selectedFinderChildren(
        container: AXUIElement?,
        finderPID: pid_t,
        messagingTimeout: Float
    ) -> [AXUIElement] {
        if let container = container {
            AXUIElementSetMessagingTimeout(container, messagingTimeout)
            var selVal: AnyObject?
            if AXUIElementCopyAttributeValue(container, kAXSelectedChildrenAttribute as CFString, &selVal) == .success,
               let arr = selVal as? [AXUIElement], !arr.isEmpty {
                return arr
            }
            var rowVal: AnyObject?
            if AXUIElementCopyAttributeValue(container, kAXSelectedRowsAttribute as CFString, &rowVal) == .success,
               let arr = rowVal as? [AXUIElement], !arr.isEmpty {
                return arr
            }
        }

        let appElem = AXUIElementCreateApplication(finderPID)
        AXUIElementSetMessagingTimeout(appElem, messagingTimeout)
        var focusedVal: AnyObject?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedVal) == .success,
           let focusedObj = focusedVal,
           CFGetTypeID(focusedObj) == AXUIElementGetTypeID() {
            let focused = focusedObj as! AXUIElement
            AXUIElementSetMessagingTimeout(focused, messagingTimeout)
            var selVal: AnyObject?
            if AXUIElementCopyAttributeValue(focused, kAXSelectedChildrenAttribute as CFString, &selVal) == .success,
               let arr = selVal as? [AXUIElement], !arr.isEmpty {
                return arr
            }
            var rowVal: AnyObject?
            if AXUIElementCopyAttributeValue(focused, kAXSelectedRowsAttribute as CFString, &rowVal) == .success,
               let arr = rowVal as? [AXUIElement], !arr.isEmpty {
                return arr
            }
        }
        return []
    }

    /// 通过进程隔离的 /usr/bin/osascript + 1.5s 硬超时读取 Finder 当前选区（使用 ASCII 0x1E 记录分隔符，完整保留首尾含空格或含换行的合法文件名）
    public static func currentFinderSelection(timeoutSeconds: TimeInterval = 1.5) -> [URL] {
        let scriptSource = """
        tell application "Finder"
            try
                set sel to selection as alias list
                set sep to character id 30
                set outLines to ""
                repeat with itemAlias in sel
                    set p to POSIX path of itemAlias
                    if outLines is "" then
                        set outLines to p
                    else
                        set outLines to outLines & sep & p
                    end if
                end repeat
                return outLines
            on error
                return ""
            end try
        end tell
        """
        guard let res = try? SafeProcessRunner.run(
            executablePath: "/usr/bin/osascript",
            arguments: ["-e", scriptSource],
            timeoutSeconds: timeoutSeconds
        ), res.exitCode == 0,
        var output = String(data: res.stdout, encoding: .utf8) else {
            return []
        }

        // 仅剥离 osascript 自身附加在末尾的单个换行符，绝不对 POSIX 路径做空格 trim
        if output.hasSuffix("\r\n") {
            output.removeLast(2)
        } else if output.hasSuffix("\n") || output.hasSuffix("\r") {
            output.removeLast()
        }
        guard !output.isEmpty else { return [] }

        let rawURLs = output
            .split(separator: "\u{1E}", omittingEmptySubsequences: true)
            .map { URL(fileURLWithPath: String($0)).standardizedFileURL }

        return FileClassifier.validRegularFiles(from: rawURLs)
    }

    /// 融合判断逻辑：
    /// 1. 若明确点击到了某对象但它是目录/不可读文件，直接返回空数组，绝不错误回退到旧选区
    /// 2. 若用户先圈选了多个文件，再按住快捷键点击其中任意一个 -> 返回完整圈选集合（Unicode NFC 与符号链接规范化比对）
    /// 3. 若用户直接按住快捷键点击一个未选中的文件 -> 直接返回该文件
    public static func resolveClickedFiles(atCGPoint cgPoint: CGPoint, precomputedClickedURL: URL? = nil) -> [URL] {
        let clicked = precomputedClickedURL ?? finderFileURL(atCGPoint: cgPoint, messagingTimeout: 0.12)
        let selected = currentFinderSelection(timeoutSeconds: 1.5)

        if let clickedURL = clicked {
            guard let validClicked = FileClassifier.validRegularFiles(from: [clickedURL]).first else {
                return []
            }
            if selected.count > 1 && containsMatchingURL(selected, target: validClicked) {
                return selected
            }
            return [validClicked]
        }

        return selected
    }

    /// 规范化路径比对（解决 macOS 中文文件名 NFD/NFC 差异及 /var 与 /private/var 符号链接差异）
    public static func containsMatchingURL(_ urls: [URL], target: URL) -> Bool {
        let targetKey = canonicalPathKey(target)
        return urls.contains { canonicalPathKey($0) == targetKey }
    }

    private static func canonicalPathKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path.precomposedStringWithCanonicalMapping
    }
}
