import Foundation
import CryptoKit
import HaloCore

/// 独立文件校验值计算模块（纯 macOS 原生 CryptoKit 单遍分块流式计算：MD5 / SHA-1 / SHA-256 / SHA-512）
/// - 支持任意类型的单个文件（包括 .dmg / .zip / .iso / .pkg 等任意扩展名）
/// - 1 MB 固定内存块流式读取，计算几十 GB 大文件内存依然恒定极低，支持实时进度与毫秒级取消
public final class ChecksumConverter: FileConverter {
    public let converterID = "checksum"
    public let displayName = "文件校验值模块"

    public init() {}

    public func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] {
        switch kind {
        case .singleImage, .singlePDF, .wordDocument, .markdownDocument, .videoMedia, .otherSingleFile:
            return [
                ConversionNode(
                    id: "utility.checksum",
                    title: L10n.t("校验值", "Hash"),
                    subtitle: "MD5/SHA",
                    sfSymbol: "checkmark.shield",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "computeChecksums",
                        targetFormat: "checksum",
                        displayTitle: L10n.t("计算文件校验值", "Compute Checksums")
                    )
                )
            ]
        default:
            return []
        }
    }

    public func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
        guard let src = request.inputURLs.first else {
            throw ConversionError.invalidInput("未提供要计算校验值的文件")
        }
        guard request.action.operationID == "computeChecksums" else {
            throw ConversionError.unsupportedAction(request.action.operationID)
        }

        let report = try ChecksumConverter.computeReport(
            for: src,
            cancellationToken: request.cancellationToken,
            progress: progress
        )

        return ConversionResult(
            outputURLs: [src],
            primaryRevealURL: src,
            engineUsed: "Apple CryptoKit 流式校验",
            summary: "MD5 / SHA-1 / SHA-256 / SHA-512 已计算完成",
            checksumReport: report
        )
    }

    /// 单遍流式计算文件的 MD5、SHA-1、SHA-256、SHA-512
    public static func computeReport(
        for url: URL,
        cancellationToken: CancellationToken? = nil,
        progress: ProgressHandler = { _, _ in }
    ) throws -> FileChecksumReport {
        try cancellationToken?.throwIfCancelled()

        guard url.isFileURL else {
            throw ConversionError.invalidInput("无效的本地文件路径：\(url.lastPathComponent)")
        }

        // 解析符号链接并强制校验目标为普通文件（拦截 FIFO、设备节点、Socket 及文件夹，防止无限流读卡死）
        let resolved = url.resolvingSymlinksInPath()
        let vals = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard vals?.isRegularFile == true else {
            throw ConversionError.invalidInput("无法读取文件或目标不是普通文件：\(url.lastPathComponent)")
        }
        let estimatedTotalBytes = Int64(vals?.fileSize ?? 0)

        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }

        var md5Hasher = Insecure.MD5()
        var sha1Hasher = Insecure.SHA1()
        var sha256Hasher = SHA256()
        var sha512Hasher = SHA512()

        let chunkSize = 1024 * 1024 // 1 MB 固定流式分块
        var readBytes: Int64 = 0
        var lastReportedRatio: Double = -1.0

        progress(0.02, "正在流式计算 MD5 / SHA-1 / SHA-256 / SHA-512...")

        while true {
            try cancellationToken?.throwIfCancelled()
            var chunkLen = 0
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    chunkLen = 0
                    return
                }
                chunkLen = chunk.count
                md5Hasher.update(data: chunk)
                sha1Hasher.update(data: chunk)
                sha256Hasher.update(data: chunk)
                sha512Hasher.update(data: chunk)
                readBytes += Int64(chunkLen)
            }
            if chunkLen == 0 {
                break
            }
            if estimatedTotalBytes > 0 {
                let ratio = min(0.98, Double(readBytes) / Double(estimatedTotalBytes))
                if ratio - lastReportedRatio >= 0.02 {
                    lastReportedRatio = ratio
                    let pct = Int((ratio * 100.0).rounded())
                    progress(ratio, "正在计算校验值 · \(pct)%")
                }
            }
        }

        try cancellationToken?.throwIfCancelled()

        let md5Hex = hexString(md5Hasher.finalize())
        let sha1Hex = hexString(sha1Hasher.finalize())
        let sha256Hex = hexString(sha256Hasher.finalize())
        let sha512Hex = hexString(sha512Hasher.finalize())
        let formattedSize = FileClassifier.formatByteCount(readBytes)

        progress(1.0, "校验值计算完成")

        return FileChecksumReport(
            fileURL: url,
            fileName: url.lastPathComponent,
            fileSizeBytes: readBytes,
            formattedSize: formattedSize.isEmpty ? "0 KB" : formattedSize,
            md5: md5Hex,
            sha1: sha1Hex,
            sha256: sha256Hex,
            sha512: sha512Hex
        )
    }

    private static func hexString<D: Digest>(_ digest: D) -> String {
        var out = ""
        out.reserveCapacity(D.byteCount * 2)
        for byte in digest {
            out += String(format: "%02x", byte)
        }
        return out
    }
}
