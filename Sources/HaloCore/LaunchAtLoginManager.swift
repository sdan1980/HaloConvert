import Foundation

/// 跨版本原生 macOS（macOS 11+ ~ macOS 15+）开机自动启动管理器：
/// - 基于标准用户级 LaunchAgent（~/Library/LaunchAgents/com.haloconvert.macos.plist），无需 sudo、无需 System Events 授权弹窗
/// - 使用 PropertyListSerialization 生成标准 XML plist，安全兼容含中文或空格的应用路径
/// - 应用移动至 /Applications 后再次启动时可自动同步刷新 plist 路径，关闭时彻底移除零残留
public enum LaunchAtLoginManager {
    public static let agentLabel = "com.haloconvert.macos"

    public static func defaultLaunchAgentsDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    public static func plistURL(in directory: URL? = nil) -> URL {
        let dir = directory ?? defaultLaunchAgentsDirectory()
        return dir.appendingPathComponent("\(agentLabel).plist")
    }

    public static func isEnabled(in directory: URL? = nil) -> Bool {
        FileManager.default.fileExists(atPath: plistURL(in: directory).path)
    }

    /// 开启或关闭开机自动启动
    public static func setEnabled(
        _ enabled: Bool,
        executablePath: String? = Bundle.main.executablePath,
        in directory: URL? = nil
    ) throws {
        let fm = FileManager.default
        let targetDir = directory ?? defaultLaunchAgentsDirectory()
        let fileURL = plistURL(in: targetDir)

        if !enabled {
            if fm.fileExists(atPath: fileURL.path) {
                try fm.removeItem(at: fileURL)
            }
            return
        }

        guard let execPath = executablePath, !execPath.isEmpty else {
            throw ConversionError.conversionFailed("无法获取当前应用可执行文件路径，无法设置开机自启")
        }
        if execPath.contains("/AppTranslocation/") {
            throw ConversionError.conversionFailed("当前应用运行在系统临时隔离目录（App Translocation）下，请先将 HaloConvert.app 拖入「应用程序」文件夹后再开启开机自启")
        }

        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true, attributes: nil)

        let plistDict: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua"
        ]

        let xmlData = try PropertyListSerialization.data(
            fromPropertyList: plistDict,
            format: .xml,
            options: 0
        )
        try xmlData.write(to: fileURL, options: .atomic)
    }

    /// 若当前已开启开机自启，仅在 plist 中可执行路径发生变化时才刷新（避免 macOS 13+ 每次启动重复弹出“已添加后台登录项”通知）
    public static func syncPathIfEnabled(
        executablePath: String? = Bundle.main.executablePath,
        in directory: URL? = nil
    ) {
        guard isEnabled(in: directory),
              let execPath = executablePath,
              !execPath.isEmpty,
              !execPath.contains("/AppTranslocation/") else {
            return
        }
        let fileURL = plistURL(in: directory)
        if let data = try? Data(contentsOf: fileURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let existingArgs = plist["ProgramArguments"] as? [String],
           existingArgs == [execPath] {
            return
        }
        try? setEnabled(true, executablePath: execPath, in: directory)
    }
}
