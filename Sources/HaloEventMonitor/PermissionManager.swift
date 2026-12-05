import Foundation
import AppKit
import ApplicationServices

/// 负责检测与引导 macOS 辅助功能（Accessibility）权限
public enum PermissionManager {
    public static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// 触发系统弹窗提示授予辅助功能权限
    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 直接打开「系统设置 → 隐私与安全性 → 辅助功能」
    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
