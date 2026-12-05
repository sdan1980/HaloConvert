import Foundation
import AppKit
import Darwin
import HaloCore

public enum OfficeEngineKind: String, CaseIterable, Identifiable {
    case libreOffice = "LibreOffice (无头高保真)"
    case microsoftWord = "Microsoft Word (原版排版)"
    case nativeSwift = "HaloConvert 内置原生引擎"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .libreOffice: return L10n.t("LibreOffice (无头高保真)", "LibreOffice (Headless)")
        case .microsoftWord: return L10n.t("Microsoft Word (原版排版)", "Microsoft Word (Native Layout)")
        case .nativeSwift: return L10n.t("HaloConvert 内置原生引擎", "HaloConvert Built-in Engine")
        }
    }
}

public struct DetectedOfficeEngines: Equatable {
    public let libreOfficePath: String?
    public let homebrewPath: String?
    public let hasMicrosoftWord: Bool
    public let hasPages: Bool
    public let ffmpegPath: String?

    public init(
        libreOfficePath: String?,
        homebrewPath: String?,
        hasMicrosoftWord: Bool,
        hasPages: Bool,
        ffmpegPath: String? = nil
    ) {
        self.libreOfficePath = libreOfficePath
        self.homebrewPath = homebrewPath
        self.hasMicrosoftWord = hasMicrosoftWord
        self.hasPages = hasPages
        self.ffmpegPath = ffmpegPath
    }

    public var hasLibreOffice: Bool { libreOfficePath != nil }
    public var hasHomebrew: Bool { homebrewPath != nil }
    public var hasFFmpeg: Bool { ffmpegPath != nil }

    /// 按用户选择的模式返回 Word → PDF 实际生效引擎顺序
    public func preferredWordToPDFOrder(for preference: OfficeEnginePreference = .autoBest) -> [OfficeEngineKind] {
        switch preference {
        case .autoBest:
            var order: [OfficeEngineKind] = []
            if hasLibreOffice { order.append(.libreOffice) }
            order.append(.nativeSwift)
            return order
        case .microsoftWord:
            return hasMicrosoftWord ? [.microsoftWord] : [.nativeSwift]
        case .nativeOnly:
            return [.nativeSwift]
        }
    }

    /// 按用户选择的模式返回 PDF → Word 实际生效引擎顺序
    public func preferredPDFToWordOrder(for preference: OfficeEnginePreference = .autoBest) -> [OfficeEngineKind] {
        switch preference {
        case .microsoftWord:
            return hasMicrosoftWord ? [.microsoftWord] : [.nativeSwift]
        case .autoBest:
            var order: [OfficeEngineKind] = []
            if hasLibreOffice { order.append(.libreOffice) }
            order.append(.nativeSwift)
            return order
        case .nativeOnly:
            return [.nativeSwift]
        }
    }

    /// 兼容旧无参调用（默认按智能无头模式）
    public var preferredWordToPDFOrder: [OfficeEngineKind] {
        preferredWordToPDFOrder(for: .autoBest)
    }

    public var preferredPDFToWordOrder: [OfficeEngineKind] {
        preferredPDFToWordOrder(for: .autoBest)
    }
}

public enum OfficeEngineDetector {
    public static let libreOfficeDownloadURL = URL(string: "https://www.libreoffice.org/download/download-libreoffice/")!
    public static let ffmpegDownloadURL = URL(string: "https://ffmpeg.org/download.html#build-mac")!

    /// 应用专属用户级工具目录（~/Library/Application Support/HaloConvert/bin，免 sudo 权限）
    public static func managedBinDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("HaloConvert/bin", isDirectory: true)
    }

    public static func managedFFmpegPath() -> URL {
        managedBinDirectory().appendingPathComponent("ffmpeg")
    }

    public static func detect() -> DetectedOfficeEngines {
        let fm = FileManager.default
        let sofficeCandidates = [
            "/Applications/LibreOffice.app/Contents/MacOS/soffice",
            "/opt/homebrew/bin/soffice",
            "/usr/local/bin/soffice"
        ]
        let brewCandidates = [
            "/opt/homebrew/bin/brew",
            "/usr/local/bin/brew"
        ]
        let ffmpegCandidates = [
            managedFFmpegPath().path,
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ]
        let librePath = sofficeCandidates.first { fm.isExecutableFile(atPath: $0) }
        let brewPath = brewCandidates.first { fm.isExecutableFile(atPath: $0) }
        let ffmpegPath = ffmpegCandidates.first { fm.isExecutableFile(atPath: $0) }
        let hasWord = fm.fileExists(atPath: "/Applications/Microsoft Word.app")
        let hasPages = fm.fileExists(atPath: "/Applications/Pages.app")

        return DetectedOfficeEngines(
            libreOfficePath: librePath,
            homebrewPath: brewPath,
            hasMicrosoftWord: hasWord,
            hasPages: hasPages,
            ffmpegPath: ffmpegPath
        )
    }

    /// 打开浏览器前往 FFmpeg macOS 官方下载页
    public static func openFFmpegDownloadPage() {
        NSWorkspace.shared.open(ffmpegDownloadURL)
    }

    /// 将用户下载解压后的本地 ffmpeg 可执行文件导入至应用专属目录（免 sudo、校验普通文件与 Mach-O 魔数、去隔离属性、-version 实测并原子替换）
    @discardableResult
    public static func installImportedFFmpeg(from sourceURL: URL, targetDirectory: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let resolved = sourceURL.resolvingSymlinksInPath()
        let vals = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard vals?.isRegularFile == true else {
            throw ConversionError.invalidInput("所选路径不是有效普通文件，请选择解压后的 ffmpeg 可执行文件")
        }
        let ext = resolved.pathExtension.lowercased()
        if ["zip", "7z", "tar", "gz", "xz", "dmg", "pkg"].contains(ext) {
            throw ConversionError.invalidInput("检测到选择了压缩包（.\(ext)），请先双击解压得到 ffmpeg 文件后再导入")
        }
        let fileSize = vals?.fileSize ?? 0
        guard fileSize > 4, fileSize <= 500 * 1024 * 1024 else {
            throw ConversionError.invalidInput("所选文件体积异常，无法作为合法 ffmpeg 二进制文件导入")
        }
        // 在赋予可执行权限与试跑前先校验前 4 字节为合法 macOS Mach-O / Fat Binary 魔数，防止误执行脚本
        guard isValidMachOBinary(at: resolved) else {
            throw ConversionError.invalidInput("所选文件不是合法的 macOS 可执行二进制（Mach-O）文件")
        }

        let binDir = targetDirectory ?? managedBinDirectory()
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true, attributes: nil)
        let staged = binDir.appendingPathComponent(".ffmpeg_import_\(UUID().uuidString)")
        let dest = binDir.appendingPathComponent("ffmpeg")
        defer { try? fm.removeItem(at: staged) }

        try fm.copyItem(at: resolved, to: staged)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        // 移除浏览器下载附带的 com.apple.quarantine 隔离标记，避免 Gatekeeper 阻止运行
        _ = try? SafeProcessRunner.run(
            executablePath: "/usr/bin/xattr",
            arguments: ["-d", "com.apple.quarantine", staged.path],
            timeoutSeconds: 3.0
        )

        // 真正执行 -version 验证该文件为当前 CPU 架构可运行的合法 ffmpeg
        let check = try SafeProcessRunner.run(
            executablePath: staged.path,
            arguments: ["-version"],
            timeoutSeconds: 5.0
        )
        let outputStr = String(data: check.stdout, encoding: .utf8) ?? ""
        guard check.exitCode == 0, outputStr.lowercased().contains("ffmpeg version") else {
            throw ConversionError.invalidInput("所选文件不是当前 Mac 架构可运行的合法 ffmpeg 二进制文件")
        }

        // POSIX rename 在同目录内原子替换 dest，绝不出现先删后移的空窗期
        guard Darwin.rename(staged.path, dest.path) == 0 else {
            throw ConversionError.conversionFailed("原子安装 ffmpeg 失败（errno=\(errno)）")
        }
        return dest
    }

    private static func isValidMachOBinary(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let magic: UInt32 = (UInt32(header[0]) << 24)
            | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8)
            | UInt32(header[3])
        switch magic {
        case 0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE, // 32/64-bit Mach-O (BE/LE)
             0xCAFEBABE, 0xBEBAFECA, 0xCAFEBABF, 0xBFBAFECA: // Universal Fat Binary
            return true
        default:
            return false
        }
    }

    private static func posixSingleQuoted(_ s: String) -> String {
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runCommandInTerminal(_ shellCmd: String) {
        // 严格通过 osascript argv 传递脚本字符串，彻底杜绝 AppleScript 引号/回车注入
        let appleScript = """
        on run argv
            set cmdText to item 1 of argv
            tell application "Terminal"
                activate
                do script cmdText
            end tell
        end run
        """
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? SafeProcessRunner.run(
                executablePath: "/usr/bin/osascript",
                arguments: ["-e", appleScript, "--", shellCmd],
                timeoutSeconds: 8.0
            )
        }
    }

    /// 打开系统自带 Terminal.app 透明展示 Homebrew 安装 FFmpeg 进度
    public static func openTerminalToInstallFFmpeg(brewPath: String? = nil) {
        let brewCmd = posixSingleQuoted(brewPath ?? detect().homebrewPath ?? "brew")
        let shellCmd = [
            "echo '======================================================'",
            "echo '  HaloConvert: 正在通过 Homebrew 安装 FFmpeg...'",
            "echo '  安装完成后请回到 HaloConvert 偏好设置点击「重新检测」'",
            "echo '======================================================'",
            "\(brewCmd) install ffmpeg"
        ].joined(separator: "; ")
        runCommandInTerminal(shellCmd)
    }

    /// 打开系统自带 Terminal.app 透明展示 Homebrew 安装 LibreOffice 进度（支持代理与密码输入，不暗箱卡死）
    public static func openTerminalToInstallLibreOffice(brewPath: String? = nil) {
        let brewCmd = posixSingleQuoted(brewPath ?? detect().homebrewPath ?? "brew")
        let shellCmd = [
            "echo '======================================================'",
            "echo '  HaloConvert: 正在通过 Homebrew 安装 LibreOffice...'",
            "echo '  安装完成后请回到 HaloConvert 偏好设置点击「重新检测」'",
            "echo '======================================================'",
            "\(brewCmd) install --cask libreoffice"
        ].joined(separator: "; ")
        runCommandInTerminal(shellCmd)
    }

    /// 打开浏览器前往 LibreOffice 官方下载页
    public static func openLibreOfficeDownloadPage() {
        NSWorkspace.shared.open(libreOfficeDownloadURL)
    }

    /// 预检并触发 macOS 对 Microsoft Word 的自动化控制授权（8 秒硬超时保护）
    public static func testMicrosoftWordAutomation(completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let script = """
            tell application "Microsoft Word"
                return version
            end tell
            """
            do {
                let res = try SafeProcessRunner.run(
                    executablePath: "/usr/bin/osascript",
                    arguments: ["-e", script],
                    timeoutSeconds: 12.0
                )
                if res.exitCode == 0 {
                    let ver = String(data: res.stdout, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "已就绪"
                    DispatchQueue.main.async {
                        completion(.success("连接成功（Word 版本 \(ver)）"))
                    }
                } else {
                    let errStr = String(data: res.stderr, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "未获得自动化授权"
                    DispatchQueue.main.async {
                        completion(.failure(ConversionError.engineUnavailable(
                            "无法控制 Microsoft Word：\(errStr)（请在「系统设置 → 隐私与安全性 → 自动化」中允许 HaloConvert 控制 Microsoft Word）"
                        )))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// 获取 Microsoft Word 沙盒 Group Container 临时中转根目录（Word 对此目录自带完整读写权限，可免除“授予文件访问权限”模态弹窗）
    public static func wordSandboxStagingParentDirectory() -> URL {
        let fm = FileManager.default
        let groupContainer = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/UBF8T346G9.Office", isDirectory: true)
        if fm.fileExists(atPath: groupContainer.path) {
            return groupContainer.appendingPathComponent("HaloConvertTemp", isDirectory: true)
        }
        return fm.temporaryDirectory.appendingPathComponent("HaloWordTemp", isDirectory: true)
    }
}
