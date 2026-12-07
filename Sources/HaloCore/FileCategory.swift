import Foundation

/// 选中文件的高阶分类，用于驱动径向菜单第一环选项与中心圆孔徽章
public enum InputSelectionKind: Equatable {
    case singleImage
    case multipleImages
    case singlePDF
    case multiplePDFs
    case wordDocument
    case markdownDocument
    case videoMedia
    case otherSingleFile
    case unsupported
}

public struct FileClassifier {
    public static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "tif", "tiff", "gif", "ico"
    ]
    public static let pdfExtensions: Set<String> = ["pdf"]
    public static let wordExtensions: Set<String> = ["docx", "doc", "rtf"]
    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown"]
    /// macOS 原生 AVFoundation 可直接处理的视频容器
    public static let nativeVideoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    /// 需借助本机 FFmpeg 处理的扩展视频容器（MKV / TS / M2TS / FLV / AVI / WebM / WMV）
    public static let extendedVideoExtensions: Set<String> = ["mkv", "ts", "m2ts", "flv", "avi", "webm", "wmv"]
    public static let videoExtensions: Set<String> = nativeVideoExtensions.union(extendedVideoExtensions)

    /// 过滤目录、失效路径、非普通文件（FIFO/设备/Socket）与不可读文件，保留有效的普通文件 URL
    public static func validRegularFiles(from urls: [URL]) -> [URL] {
        let fm = FileManager.default
        return urls.compactMap { rawURL -> URL? in
            guard rawURL.isFileURL else { return nil }
            let url = rawURL.standardizedFileURL
            let resolved = url.resolvingSymlinksInPath()
            guard let vals = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
                  vals.isRegularFile == true,
                  fm.isReadableFile(atPath: resolved.path) else {
                return nil
            }
            return url
        }
    }

    public static func classify(urls: [URL]) -> InputSelectionKind {
        let files = urls.filter { !$0.hasDirectoryPath }
        guard !files.isEmpty else { return .unsupported }

        let exts = files.map { $0.pathExtension.lowercased() }

        if files.count == 1, let ext = exts.first {
            if imageExtensions.contains(ext) { return .singleImage }
            if pdfExtensions.contains(ext) { return .singlePDF }
            if wordExtensions.contains(ext) { return .wordDocument }
            if markdownExtensions.contains(ext) { return .markdownDocument }
            if videoExtensions.contains(ext) { return .videoMedia }
            return .otherSingleFile
        }

        if exts.allSatisfy({ imageExtensions.contains($0) }) {
            return .multipleImages
        }
        if exts.allSatisfy({ pdfExtensions.contains($0) }) {
            return .multiplePDFs
        }
        return .unsupported
    }

    /// 生成中心圆孔徽章展示信息（徽标短码、主标题、副标题、主题色十六进制；超大批量可传 includeSize=false 先秒出占位再后台统计大小）
    public static func hubSummary(for urls: [URL], includeSize: Bool = true) -> (badge: String, title: String, subtitle: String, accentHex: String) {
        let files = urls.filter { !$0.hasDirectoryPath }
        let kind = classify(urls: files)
        guard let first = files.first else {
            return ("FILE", L10n.t("未选文件", "No File"), "", "#64748b")
        }

        if files.count > 1 {
            let totalSize = includeSize ? formattedTotalSize(urls: files) : ""
            switch kind {
            case .multipleImages:
                return (
                    "×\(files.count)",
                    L10n.plural(files.count, zh: "\(files.count) 张图片", enSingular: "1 Image", enPlural: "\(files.count) Images"),
                    totalSize.isEmpty ? L10n.t("批量 / 合并", "Batch / Merge") : totalSize,
                    "#0ea5e9"
                )
            case .multiplePDFs:
                return (
                    "×\(files.count)",
                    L10n.plural(files.count, zh: "\(files.count) 份 PDF", enSingular: "1 PDF", enPlural: "\(files.count) PDFs"),
                    totalSize.isEmpty ? L10n.t("合并文档", "Merge PDFs") : totalSize,
                    "#ef4444"
                )
            default:
                return (
                    "×\(files.count)",
                    L10n.plural(files.count, zh: "\(files.count) 个文件", enSingular: "1 File", enPlural: "\(files.count) Files"),
                    totalSize.isEmpty
                        ? (includeSize ? L10n.t("暂不支持混选", "Mixed Selection") : L10n.t("计算大小中…", "Calculating…"))
                        : totalSize,
                    "#64748b"
                )
            }
        }

        let name = first.lastPathComponent
        let ext = first.pathExtension.uppercased()
        let sizeText = includeSize ? formattedFileSize(url: first) : ""

        switch kind {
        case .singleImage:
            return (ext.isEmpty ? "IMG" : ext, name, sizeText, "#0ea5e9")
        case .singlePDF:
            return ("PDF", name, sizeText, "#ef4444")
        case .wordDocument:
            return (ext.isEmpty ? "DOC" : ext, name, sizeText, "#2563eb")
        case .markdownDocument:
            return ("MD", name, sizeText, "#10b981")
        case .videoMedia:
            return (ext.isEmpty ? "MOV" : ext, name, sizeText, "#8b5cf6")
        case .otherSingleFile:
            return (ext.isEmpty ? "FILE" : ext, name, sizeText.isEmpty ? L10n.t("校验文件", "Checksum") : sizeText, "#64748b")
        default:
            return (ext.isEmpty ? "FILE" : ext, name, L10n.t("暂不支持", "Unsupported"), "#64748b")
        }
    }

    public static func formattedFileSize(url: URL) -> String {
        let resolved = url.resolvingSymlinksInPath()
        if let vals = try? resolved.resourceValues(forKeys: [.fileSizeKey]),
           let bytes = vals.fileSize {
            return formatByteCount(Int64(bytes))
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              let bytes = attrs[.size] as? NSNumber else {
            return ""
        }
        return formatByteCount(bytes.int64Value)
    }

    public static func formattedTotalSize(urls: [URL]) -> String {
        var total: Int64 = 0
        var foundAny = false
        for url in urls where !url.hasDirectoryPath {
            let resolved = url.resolvingSymlinksInPath()
            if let vals = try? resolved.resourceValues(forKeys: [.fileSizeKey]),
               let bytes = vals.fileSize {
                total += Int64(bytes)
                foundAny = true
            } else if let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
                      let bytes = attrs[.size] as? NSNumber {
                total += bytes.int64Value
                foundAny = true
            }
        }
        guard foundAny else { return "" }
        return formatByteCount(total)
    }

    public static func formatByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
