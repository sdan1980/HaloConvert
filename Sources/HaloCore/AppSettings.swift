import Foundation
import Combine

/// 全局触发修饰键预设
public enum TriggerModifier: String, CaseIterable, Codable, Identifiable {
    case option
    case control
    case commandShift
    case controlOption

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .option: return L10n.t("⌥ Option + 左键单击（推荐）", "⌥ Option + Left Click (Recommended)")
        case .control: return L10n.t("⌃ Control + 左键单击", "⌃ Control + Left Click")
        case .commandShift: return L10n.t("⌘ Command + ⇧ Shift + 左键单击", "⌘ Command + ⇧ Shift + Left Click")
        case .controlOption: return L10n.t("⌃ Control + ⌥ Option + 左键单击", "⌃ Control + ⌥ Option + Left Click")
        }
    }

    public var shortHint: String {
        switch self {
        case .option: return L10n.t("⌥ Option + 点击", "⌥ Option + Click")
        case .control: return L10n.t("⌃ Control + 点击", "⌃ Control + Click")
        case .commandShift: return L10n.t("⌘⇧ + 点击", "⌘⇧ + Click")
        case .controlOption: return L10n.t("⌃⌥ + 点击", "⌃⌥ + Click")
        }
    }
}

/// Word ↔ PDF 引擎路由策略（将选择权完全交给用户）
public enum OfficeEnginePreference: String, CaseIterable, Codable, Identifiable {
    /// 默认推荐：优先纯后台无头 LibreOffice，未安装则走内置 AppKit TextKit 原生引擎（零弹窗）
    case autoBest
    /// 用户主动启用本机 Microsoft Word（100% 原版排版，通过 Group Container 免文件弹窗 + 25s 硬超时）
    case microsoftWord
    /// 仅使用内置纯原生引擎（零外部依赖）
    case nativeOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoBest:
            return L10n.t(
                "智能无头模式（推荐：优先 LibreOffice 无头高保真，未安装则用内置原生）",
                "Smart Headless (Recommended: LibreOffice headless first, fallback to native)"
            )
        case .microsoftWord:
            return L10n.t(
                "使用 Microsoft Word（100% 原版排版，支持 Word ↔ PDF 双向转换）",
                "Microsoft Word (100% original layout, supports Word ↔ PDF)"
            )
        case .nativeOnly:
            return L10n.t(
                "仅使用内置纯原生引擎（零外部软件依赖）",
                "Built-in Native Engine Only (zero external dependencies)"
            )
        }
    }
}

public struct AppSettingsSnapshot: Codable, Equatable {
    public var triggerModifier: TriggerModifier
    public var createSubfolderForMultiOutput: Bool
    public var officeEnginePreference: OfficeEnginePreference
    public var enableHaptics: Bool
    public var enableOCRForScannedPDF: Bool
    public var launchAtLogin: Bool
    public var appLanguage: AppLanguage

    public init(
        triggerModifier: TriggerModifier = .option,
        createSubfolderForMultiOutput: Bool = true,
        officeEnginePreference: OfficeEnginePreference = .autoBest,
        enableHaptics: Bool = true,
        enableOCRForScannedPDF: Bool = true,
        launchAtLogin: Bool = false,
        appLanguage: AppLanguage = .system
    ) {
        self.triggerModifier = triggerModifier
        self.createSubfolderForMultiOutput = createSubfolderForMultiOutput
        self.officeEnginePreference = officeEnginePreference
        self.enableHaptics = enableHaptics
        self.enableOCRForScannedPDF = enableOCRForScannedPDF
        self.launchAtLogin = launchAtLogin
        self.appLanguage = appLanguage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.triggerModifier = (try? c.decodeIfPresent(TriggerModifier.self, forKey: .triggerModifier)) ?? .option
        self.createSubfolderForMultiOutput = (try? c.decodeIfPresent(Bool.self, forKey: .createSubfolderForMultiOutput)) ?? true
        self.officeEnginePreference = (try? c.decodeIfPresent(OfficeEnginePreference.self, forKey: .officeEnginePreference)) ?? .autoBest
        self.enableHaptics = (try? c.decodeIfPresent(Bool.self, forKey: .enableHaptics)) ?? true
        self.enableOCRForScannedPDF = (try? c.decodeIfPresent(Bool.self, forKey: .enableOCRForScannedPDF)) ?? true
        self.launchAtLogin = (try? c.decodeIfPresent(Bool.self, forKey: .launchAtLogin)) ?? false
        self.appLanguage = (try? c.decodeIfPresent(AppLanguage.self, forKey: .appLanguage)) ?? .system
    }
}

public final class AppSettingsStore: ObservableObject {
    public static let shared = AppSettingsStore()

    private let defaultsKey = "HaloConvert.AppSettings.v1"
    private let historyKey = "HaloConvert.History.v1"

    @Published public var triggerModifier: TriggerModifier { didSet { save() } }
    @Published public var createSubfolderForMultiOutput: Bool { didSet { save() } }
    @Published public var officeEnginePreference: OfficeEnginePreference { didSet { save() } }
    @Published public var enableHaptics: Bool { didSet { save() } }
    @Published public var enableOCRForScannedPDF: Bool { didSet { save() } }
    @Published public var launchAtLogin: Bool { didSet { save() } }
    @Published public var appLanguage: AppLanguage {
        didSet {
            L10n.setLanguage(appLanguage)
            save()
        }
    }
    @Published public var history: [ConversionHistoryItem] = []

    public init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(AppSettingsSnapshot.self, from: data) {
            self.triggerModifier = decoded.triggerModifier
            self.createSubfolderForMultiOutput = decoded.createSubfolderForMultiOutput
            self.officeEnginePreference = decoded.officeEnginePreference
            self.enableHaptics = decoded.enableHaptics
            self.enableOCRForScannedPDF = decoded.enableOCRForScannedPDF
            self.launchAtLogin = decoded.launchAtLogin
            self.appLanguage = decoded.appLanguage
        } else {
            let fallback = AppSettingsSnapshot()
            self.triggerModifier = fallback.triggerModifier
            self.createSubfolderForMultiOutput = fallback.createSubfolderForMultiOutput
            self.officeEnginePreference = fallback.officeEnginePreference
            self.enableHaptics = fallback.enableHaptics
            self.enableOCRForScannedPDF = fallback.enableOCRForScannedPDF
            self.launchAtLogin = fallback.launchAtLogin
            self.appLanguage = fallback.appLanguage
        }
        L10n.setLanguage(self.appLanguage)

        if let hData = UserDefaults.standard.data(forKey: historyKey),
           let hItems = try? JSONDecoder().decode([ConversionHistoryItem].self, from: hData) {
            self.history = hItems
        }
    }

    public var snapshot: AppSettingsSnapshot {
        AppSettingsSnapshot(
            triggerModifier: triggerModifier,
            createSubfolderForMultiOutput: createSubfolderForMultiOutput,
            officeEnginePreference: officeEnginePreference,
            enableHaptics: enableHaptics,
            enableOCRForScannedPDF: enableOCRForScannedPDF,
            launchAtLogin: launchAtLogin,
            appLanguage: appLanguage
        )
    }

    public func appendHistory(_ item: ConversionHistoryItem) {
        DispatchQueue.main.async {
            self.history.insert(item, at: 0)
            if self.history.count > 20 {
                self.history = Array(self.history.prefix(20))
            }
            if let encoded = try? JSONEncoder().encode(self.history) {
                UserDefaults.standard.set(encoded, forKey: self.historyKey)
            }
        }
    }

    public func clearHistory() {
        DispatchQueue.main.async {
            self.history.removeAll()
            UserDefaults.standard.removeObject(forKey: self.historyKey)
        }
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(encoded, forKey: defaultsKey)
        }
    }
}
