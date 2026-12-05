import Foundation

/// 应用界面语言选项（支持跟随系统、简体中文、English 实时无重启热切换）
public enum AppLanguage: String, CaseIterable, Codable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case en

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system:
            return L10n.t("跟随系统", "Follow System")
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
}

/// 零依赖、线程安全的多语言本地化引擎（兼容 macOS 11+ / Swift 5.3+）
public enum L10n {
    private static let lock = NSLock()
    private static var currentSetting: AppLanguage = .system
    private static var cachedEffective: AppLanguage = resolveEffectiveLanguage(for: .system)

    public static func setLanguage(_ language: AppLanguage) {
        lock.lock()
        currentSetting = language
        cachedEffective = resolveEffectiveLanguage(for: language)
        lock.unlock()
    }

    public static var currentLanguage: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return currentSetting
    }

    public static var effectiveLanguage: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return cachedEffective
    }

    public static var isEnglish: Bool {
        effectiveLanguage == .en
    }

    /// 纯函数语言解析器（便于单元测试）
    public static func resolveEffectiveLanguage(
        for setting: AppLanguage,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> AppLanguage {
        switch setting {
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        case .system:
            let first = (preferredLanguages.first ?? "en").lowercased()
            return first.hasPrefix("zh") ? .zhHans : .en
        }
    }

    /// 零依赖双语文案选择
    public static func t(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }

    /// 处理英文单复数差异
    public static func plural(_ count: Int, zh: String, enSingular: String, enPlural: String) -> String {
        if !isEnglish { return zh }
        return count == 1 ? enSingular : enPlural
    }
}
