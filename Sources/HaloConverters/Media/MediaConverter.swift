import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import HaloCore

/// 独立媒体转换模块：
/// - 原生支持（MOV / MP4 / M4V）：macOS 原生 AVFoundation + ImageIO
/// - 全格式扩展（MKV / TS / M2TS / FLV / AVI / WebM / WMV + MP3 提取）：自动接入本机 FFmpeg，
///   支持原画无损秒转封装（-c copy）、高质量调色板 GIF、双信号 Stall Watchdog 活跃续期与毫秒级进程组取消
public final class MediaConverter: FileConverter {
    public let converterID = "media"
    public let displayName = "视频与音频转换模块"

    public init() {}

    public static var ffmpegExecutablePath: String? {
        OfficeEngineDetector.detect().ffmpegPath
    }

    public static var ffprobeExecutablePath: String? {
        guard let ffmpeg = ffmpegExecutablePath else { return nil }
        let sibling = URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().appendingPathComponent("ffprobe").path
        if FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        let candidates = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] {
        guard kind == .videoMedia else { return [] }
        let hasFFmpeg = MediaConverter.ffmpegExecutablePath != nil
        var audioChildren: [ConversionNode] = [
            ConversionNode(
                id: "media.audio.m4a",
                title: "M4A",
                subtitle: L10n.t("原声 AAC 直出", "Native AAC"),
                action: ConversionAction(
                    converterID: converterID,
                    operationID: "extractAudio",
                    targetFormat: "m4a",
                    displayTitle: L10n.t("提取 M4A 音频", "Extract M4A Audio")
                )
            )
        ]
        if hasFFmpeg {
            audioChildren.append(
                ConversionNode(
                    id: "media.audio.mp3",
                    title: "MP3",
                    subtitle: L10n.t("通用高品质", "High Quality"),
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "extractAudio",
                        targetFormat: "mp3",
                        displayTitle: L10n.t("提取 MP3 音频", "Extract MP3 Audio")
                    )
                )
            )
        }

        return [
            ConversionNode(
                id: "media.toMP4",
                title: L10n.t("转 MP4", "To MP4"),
                sfSymbol: "film",
                children: [
                    ConversionNode(
                        id: "media.toMP4.original",
                        title: L10n.t("原图", "Original"),
                        subtitle: hasFFmpeg ? L10n.t("无损秒转", "Fast Remux") : L10n.t("原画质量", "Best Quality"),
                        action: ConversionAction(
                            converterID: converterID,
                            operationID: "toMP4",
                            targetFormat: "mp4",
                            quality: .original,
                            displayTitle: L10n.t("转为 MP4 · 原画无损", "Convert to MP4 · Original")
                        )
                    ),
                    ConversionNode(
                        id: "media.toMP4.balanced",
                        title: L10n.t("均衡", "Balanced"),
                        subtitle: L10n.t("1080p 通用", "1080p H.264"),
                        action: ConversionAction(
                            converterID: converterID,
                            operationID: "toMP4",
                            targetFormat: "mp4",
                            quality: .balanced,
                            displayTitle: L10n.t("转为 MP4 · 均衡", "Convert to MP4 · Balanced")
                        )
                    ),
                    ConversionNode(
                        id: "media.toMP4.compact",
                        title: L10n.t("轻巧", "Compact"),
                        subtitle: hasFFmpeg ? L10n.t("HEVC 小体积", "720p HEVC") : L10n.t("最小体积", "Smallest"),
                        action: ConversionAction(
                            converterID: converterID,
                            operationID: "toMP4",
                            targetFormat: "mp4",
                            quality: .compact,
                            displayTitle: L10n.t("转为 MP4 · 轻巧", "Convert to MP4 · Compact")
                        )
                    )
                ]
            ),
            ConversionNode(
                id: "media.toGIF",
                title: L10n.t("转 GIF", "To GIF"),
                sfSymbol: "sparkles.tv",
                children: [
                    ConversionNode(
                        id: "media.toGIF.high",
                        title: L10n.t("高帧率", "Smooth"),
                        subtitle: L10n.t("24fps 高清", "24fps HD"),
                        action: ConversionAction(
                            converterID: converterID,
                            operationID: "toGIF",
                            targetFormat: "gif",
                            quality: .original,
                            displayTitle: L10n.t("视频转 GIF · 高帧率", "Video to GIF · Smooth")
                        )
                    ),
                    ConversionNode(
                        id: "media.toGIF.balanced",
                        title: L10n.t("均衡", "Balanced"),
                        subtitle: L10n.t("15fps 推荐", "15fps Ideal"),
                        action: ConversionAction(
                            converterID: converterID,
                            operationID: "toGIF",
                            targetFormat: "gif",
                            quality: .balanced,
                            displayTitle: L10n.t("视频转 GIF · 均衡", "Video to GIF · Balanced")
                        )
                    ),
                    ConversionNode(
                        id: "media.toGIF.compact",
                        title: L10n.t("轻巧", "Compact"),
                        subtitle: L10n.t("10fps 小体积", "10fps Small"),
                        action: ConversionAction(
                            converterID: converterID,
                            operationID: "toGIF",
                            targetFormat: "gif",
                            quality: .compact,
                            displayTitle: L10n.t("视频转 GIF · 轻巧", "Video to GIF · Compact")
                        )
                    )
                ]
            ),
            ConversionNode(
                id: "media.extractAudio",
                title: L10n.t("提取音频", "Audio"),
                sfSymbol: "waveform",
                children: audioChildren
            )
        ]
    }

    public func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
        guard let src = request.inputURLs.first else {
            throw ConversionError.invalidInput("未提供视频文件")
        }
        let quality = request.action.quality ?? .balanced
        let ext = src.pathExtension.lowercased()
        let isExtendedContainer = !FileClassifier.nativeVideoExtensions.contains(ext)
        let targetFmt = request.action.targetFormat.lowercased()

        switch request.action.operationID {
        case "toGIF":
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                suffix: quality == .balanced ? nil : quality.filenameTag,
                extension: "gif"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }

            if isExtendedContainer || MediaConverter.ffmpegExecutablePath != nil {
                if let ffmpeg = MediaConverter.ffmpegExecutablePath {
                    let truncated = try runFFmpegToGIF(
                        ffmpegPath: ffmpeg,
                        sourceURL: src,
                        destinationURL: outURL,
                        quality: quality,
                        cancellationToken: request.cancellationToken,
                        progress: progress
                    )
                    let note = truncated ? "（视频超过 30 秒，已截取前 30 秒）" : ""
                    return ConversionResult(
                        outputURLs: [outURL],
                        primaryRevealURL: outURL,
                        engineUsed: "FFmpeg (调色板高清 GIF)",
                        summary: "已生成动图 \(outURL.lastPathComponent)\(note)"
                    )
                } else if isExtendedContainer {
                    throw missingFFmpegError(ext: ext)
                }
            }

            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                let truncated = try exportGIFNative(
                    from: src,
                    to: stagedURL,
                    quality: quality,
                    cancellationToken: request.cancellationToken,
                    progress: progress
                )
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
                let note = truncated ? "（视频超过 30 秒，已截取前 30 秒）" : ""
                return ConversionResult(
                    outputURLs: [outURL],
                    primaryRevealURL: outURL,
                    engineUsed: "macOS 原生 AVFoundation + ImageIO",
                    summary: "已生成动图 \(outURL.lastPathComponent)\(note)"
                )
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }

        case "toMP4":
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                suffix: ext == "mp4" ? quality.filenameTag : nil,
                extension: "mp4"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }

            if isExtendedContainer {
                guard let ffmpeg = MediaConverter.ffmpegExecutablePath else {
                    throw missingFFmpegError(ext: ext)
                }
                let engineLabel = try runFFmpegToMP4(
                    ffmpegPath: ffmpeg,
                    sourceURL: src,
                    destinationURL: outURL,
                    quality: quality,
                    cancellationToken: request.cancellationToken,
                    progress: progress
                )
                return ConversionResult(
                    outputURLs: [outURL],
                    primaryRevealURL: outURL,
                    engineUsed: engineLabel,
                    summary: "已保存至 \(outURL.lastPathComponent)"
                )
            }

            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                try exportVideoNative(
                    from: src,
                    to: stagedURL,
                    quality: quality,
                    cancellationToken: request.cancellationToken,
                    progress: progress
                )
            } catch ConversionError.cancelled {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw ConversionError.cancelled
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: nil)
                // 原生 AVFoundation 不支持该编码时（如 MP4 内封装 VP9/AV1），自动回落本机 FFmpeg
                if let ffmpeg = MediaConverter.ffmpegExecutablePath {
                    let engineLabel = try runFFmpegToMP4(
                        ffmpegPath: ffmpeg,
                        sourceURL: src,
                        destinationURL: outURL,
                        quality: quality,
                        cancellationToken: request.cancellationToken,
                        progress: progress
                    )
                    return ConversionResult(
                        outputURLs: [outURL],
                        primaryRevealURL: outURL,
                        engineUsed: engineLabel,
                        summary: "已保存至 \(outURL.lastPathComponent)"
                    )
                }
                throw error
            }
            do {
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 AVFoundation",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "extractAudio":
            let outExt = (targetFmt == "mp3") ? "mp3" : "m4a"
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: outExt
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }

            if isExtendedContainer || outExt == "mp3" {
                guard let ffmpeg = MediaConverter.ffmpegExecutablePath else {
                    throw missingFFmpegError(ext: ext)
                }
                try runFFmpegExtractAudio(
                    ffmpegPath: ffmpeg,
                    sourceURL: src,
                    destinationURL: outURL,
                    format: outExt,
                    cancellationToken: request.cancellationToken,
                    progress: progress
                )
                return ConversionResult(
                    outputURLs: [outURL],
                    primaryRevealURL: outURL,
                    engineUsed: "FFmpeg (音频提取)",
                    summary: "已提取音频 \(outURL.lastPathComponent)"
                )
            }

            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                try extractM4ANative(
                    from: src,
                    to: stagedURL,
                    cancellationToken: request.cancellationToken,
                    progress: progress
                )
            } catch ConversionError.cancelled {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw ConversionError.cancelled
            } catch let err as ConversionError {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: nil)
                if case .invalidInput = err {
                    throw err
                }
                if let ffmpeg = MediaConverter.ffmpegExecutablePath {
                    try runFFmpegExtractAudio(
                        ffmpegPath: ffmpeg,
                        sourceURL: src,
                        destinationURL: outURL,
                        format: outExt,
                        cancellationToken: request.cancellationToken,
                        progress: progress
                    )
                    return ConversionResult(
                        outputURLs: [outURL],
                        primaryRevealURL: outURL,
                        engineUsed: "FFmpeg (音频提取)",
                        summary: "已提取音频 \(outURL.lastPathComponent)"
                    )
                }
                throw err
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: nil)
                if let ffmpeg = MediaConverter.ffmpegExecutablePath {
                    try runFFmpegExtractAudio(
                        ffmpegPath: ffmpeg,
                        sourceURL: src,
                        destinationURL: outURL,
                        format: outExt,
                        cancellationToken: request.cancellationToken,
                        progress: progress
                    )
                    return ConversionResult(
                        outputURLs: [outURL],
                        primaryRevealURL: outURL,
                        engineUsed: "FFmpeg (音频提取)",
                        summary: "已提取音频 \(outURL.lastPathComponent)"
                    )
                }
                throw error
            }
            do {
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 AVFoundation",
                summary: "已提取音频 \(outURL.lastPathComponent)"
            )

        default:
            throw ConversionError.unsupportedAction(request.action.operationID)
        }
    }

    private func missingFFmpegError(ext: String) -> ConversionError {
        ConversionError.engineUnavailable(
            "转换 .\(ext.uppercased()) 需要本机安装 FFmpeg（请打开 HaloConvert 偏好设置点击「打开终端一键安装 FFmpeg」）"
        )
    }

    // MARK: - FFmpeg 全格式转换通道（VideoToolbox 硬件加速 + 真实进度 + 双信号看门狗 + 进程组取消）

    private struct MediaProbeInfo {
        let durationSeconds: Double?
        let bitRateBps: Int64?
    }

    /// 安全构造 FFmpeg / FFprobe 本地文件输入（强制 file: 协议前缀，杜绝 `-` 参数注入与伪装 HLS/ffconcat SSRF）
    private func safeLocalFFmpegInput(_ url: URL) throws -> String {
        let path = url.standardizedFileURL.path
        guard !path.isEmpty, !path.contains("\0") else {
            throw ConversionError.invalidInput("无效的本地媒体文件路径")
        }
        return "file:\(path)"
    }

    private func probeMediaInfo(url: URL, cancellationToken: CancellationToken? = nil) -> MediaProbeInfo {
        guard let ffprobe = MediaConverter.ffprobeExecutablePath,
              let safeInput = try? safeLocalFFmpegInput(url) else {
            return MediaProbeInfo(durationSeconds: nil, bitRateBps: nil)
        }
        guard let res = try? SafeProcessRunner.run(
            executablePath: ffprobe,
            arguments: [
                "-v", "error",
                "-protocol_whitelist", "file",
                "-show_entries", "format=duration,bit_rate",
                "-of", "default=noprint_wrappers=1",
                safeInput
            ],
            timeoutSeconds: 6.0,
            cancellationToken: cancellationToken
        ), res.exitCode == 0,
              let text = String(data: res.stdout, encoding: .utf8) else {
            return MediaProbeInfo(durationSeconds: nil, bitRateBps: nil)
        }
        var dur: Double? = nil
        var br: Int64? = nil
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("duration="),
               let v = Double(line.dropFirst("duration=".count).trimmingCharacters(in: .whitespaces)),
               v.isFinite && v > 0 {
                dur = v
            } else if line.hasPrefix("bit_rate="),
                      let v = Int64(line.dropFirst("bit_rate=".count).trimmingCharacters(in: .whitespaces)),
                      v > 0 {
                br = v
            }
        }
        return MediaProbeInfo(durationSeconds: dur, bitRateBps: br)
    }

    private func probeDurationSeconds(url: URL, cancellationToken: CancellationToken? = nil) -> Double? {
        probeMediaInfo(url: url, cancellationToken: cancellationToken).durationSeconds
    }

    /// O(1) 读取 FFmpeg `-progress` 文件末尾（全程使用 throwing Swift FileHandle API，绝不触发不可捕获 ObjC 异常）
    private func readFFmpegProgress(at fileURL: URL) -> (seconds: Double?, speed: String?) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return (nil, nil) }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd() else { return (nil, nil) }
        let readLen: UInt64 = min(fileSize, 1024)
        let offset = fileSize > readLen ? (fileSize - readLen) : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: Int(readLen)),
              let tail = String(data: data, encoding: .utf8) else {
            return (nil, nil)
        }

        var outSec: Double? = nil
        var speedStr: String? = nil
        for line in tail.components(separatedBy: .newlines) {
            if line.hasPrefix("out_time_us="),
               let us = Double(line.dropFirst("out_time_us=".count).trimmingCharacters(in: .whitespaces)),
               us >= 0 {
                outSec = us / 1_000_000.0
            } else if line.hasPrefix("speed=") {
                let s = line.dropFirst("speed=".count).trimmingCharacters(in: .whitespaces)
                if !s.isEmpty && s != "N/A" {
                    speedStr = s
                }
            }
        }
        return (outSec, speedStr)
    }

    private func formatHMS(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func runFFmpegToMP4(
        ffmpegPath: String,
        sourceURL: URL,
        destinationURL: URL,
        quality: QualityPreset,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws -> String {
        let fm = FileManager.default
        // progress.txt 独立存放于 metaDir（与 watchDirectory 彻底隔离，防止 FFmpeg 卡死仍刷 progress=continue 绕过 45s 看门狗）；
        // 实际视频输出暂存于目标同卷隐藏目录（外置 SSD 大视频实现 O(1) 同卷原子重命名，不占系统盘）
        let metaDir = fm.temporaryDirectory.appendingPathComponent("HaloFFMeta_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: metaDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: metaDir) }

        let sameVolWorkDir = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".halo_ff_\(UUID().uuidString)", isDirectory: true)
        let tempDir: URL
        if (try? fm.createDirectory(at: sameVolWorkDir, withIntermediateDirectories: true)) != nil {
            tempDir = sameVolWorkDir
        } else {
            let fallbackDir = fm.temporaryDirectory.appendingPathComponent("HaloFFmpeg_\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
            tempDir = fallbackDir
        }
        defer { try? fm.removeItem(at: tempDir) }

        let stagedOutput = tempDir.appendingPathComponent("output.mp4")
        let progressFile = metaDir.appendingPathComponent("progress.txt")
        let mediaInfo = probeMediaInfo(url: sourceURL, cancellationToken: cancellationToken)
        try cancellationToken.throwIfCancelled()
        let totalDuration = mediaInfo.durationSeconds
        // 长视频（3+ 小时）放宽硬上限至 4 小时，仍由 45 秒双信号看门狗防卡死
        let longVideoHardCap: TimeInterval = 14400.0

        func makeHeartbeat(label: String) -> (Int, Bool, Int) -> Void {
            return { elapsed, isActive, idleSec in
                let fp = self.readFFmpegProgress(at: progressFile)
                if let total = totalDuration, total > 0, let cur = fp.seconds {
                    let ratio = min(0.95, max(0.05, cur / total))
                    let pct = Int((ratio * 100.0).rounded())
                    let speedNote = fp.speed.map { " · \($0)" } ?? ""
                    progress(ratio, "\(label) · \(pct)%（\(self.formatHMS(cur))/\(self.formatHMS(total))\(speedNote)）")
                } else if isActive {
                    let p = min(0.88, 0.20 + Double(elapsed) / (Double(elapsed) + 35.0) * 0.68)
                    progress(p, "\(label) · 已耗时 \(elapsed)s（引擎活跃）")
                } else {
                    let p = min(0.88, 0.20 + Double(elapsed) / (Double(elapsed) + 35.0) * 0.68)
                    progress(p, "\(label) 等待响应 · \(idleSec)s / 45s")
                }
            }
        }

        let safeInput = try safeLocalFFmpegInput(sourceURL)
        // 1. 原画档优先尝试极速无损重封装（-c copy + TS 时间戳修复，几 GB 的 MKV/TS 几秒完成且零画质损失）
        if quality == .original {
            progress(0.10, "尝试无损秒转封装 MP4...")
            let remuxAttempts: [[String]] = [
                // 兼容 TS/M2TS 录屏常见的 DTS 跳变与 AAC ADTS 音频头
                ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                 "-protocol_whitelist", "file",
                 "-fflags", "+genpts", "-i", safeInput,
                 "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", "-bsf:a", "aac_adtstoasc",
                 "-avoid_negative_ts", "make_zero", "-movflags", "+faststart",
                 "-progress", progressFile.path, stagedOutput.path],
                // 标准 MKV/MOV/FLV 流直接无损拷贝
                ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                 "-protocol_whitelist", "file",
                 "-fflags", "+genpts", "-i", safeInput,
                 "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy",
                 "-avoid_negative_ts", "make_zero", "-movflags", "+faststart",
                 "-progress", progressFile.path, stagedOutput.path],
                // 视频无损拷贝 + 仅音频转 AAC（应对 MKV/TS 中常见 AC3/DTS/Opus/MP2 音轨）
                ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                 "-protocol_whitelist", "file",
                 "-fflags", "+genpts", "-i", safeInput,
                 "-map", "0:v:0", "-map", "0:a:0?", "-c:v", "copy", "-c:a", "aac", "-b:a", "192k",
                 "-avoid_negative_ts", "make_zero", "-movflags", "+faststart",
                 "-progress", progressFile.path, stagedOutput.path]
            ]

            for (attemptIdx, args) in remuxAttempts.enumerated() {
                try cancellationToken.throwIfCancelled()
                try? fm.removeItem(at: stagedOutput)
                try? fm.removeItem(at: progressFile)
                let label = attemptIdx < 2 ? "FFmpeg 无损秒转封装" : "FFmpeg 视频无损 + 音频转 AAC"
                let res = try SafeProcessRunner.runWithWatchdog(
                    executablePath: ffmpegPath,
                    arguments: args,
                    watchDirectory: tempDir,
                    sampleInterval: 1.5,
                    stallTimeoutSeconds: 45.0,
                    hardTimeoutSeconds: longVideoHardCap,
                    activeCPUThresholdMs: 20.0,
                    cancellationToken: cancellationToken,
                    onHeartbeat: makeHeartbeat(label: label)
                )
                if res.exitCode == 0,
                   let attrs = try? fm.attributesOfItem(atPath: stagedOutput.path),
                   let sz = attrs[.size] as? NSNumber, sz.int64Value > 1024 {
                    progress(0.96, "保存输出视频...")
                    try OutputPathResolver.commitStagedFile(stagedOutput, to: destinationURL)
                    progress(1.0, "完成")
                    return attemptIdx < 2 ? "FFmpeg (原画无损秒转封装)" : "FFmpeg (视频无损直出 + AAC)"
                }
            }
        }

        // 2. 均衡 / 轻巧压缩 或 不兼容 MP4 封装的旧视频编码：
        //    - 均衡：保留原 1080p 分辨率（仅 4K 降到 1080p），输出 100% 通用 H.264；
        //      高码率原片（>= 1.8 Mbps）走 h264_videotoolbox 硬件加速秒压，低码率原片直接走 libx264 veryfast 保锐利度不发糊
        //    - 轻巧：保留 720p (1280)，优先走 hevc_videotoolbox (H.265 + hvc1 标签) 硬件高压缩比，失败平滑回落 libx264
        try cancellationToken.throwIfCancelled()

        let scaleFilter: String?
        let audioBitrate: String
        let crf: String
        let x264Preset: String
        let tryVideoToolbox: Bool
        let useHEVCForVT: Bool
        let vtTargetKbps: Int

        let srcKbps = Int((mediaInfo.bitRateBps ?? 2_500_000) / 1000)
        switch quality {
        case .original:
            // 确保奇数宽高录屏视频在 yuv420p 重编码时自动对齐偶数，避免 width/height not divisible by 2 报错
            scaleFilter = "scale='trunc(iw/2)*2':'trunc(ih/2)*2'"
            audioBitrate = "192k"; crf = "18"; x264Preset = "veryfast"
            tryVideoToolbox = srcKbps >= 2000
            useHEVCForVT = false
            vtTargetKbps = max(1500, min(8000, Int(Double(srcKbps) * 1.05)))
        case .balanced:
            // 保留 1080p 清晰度并强制宽度偶对齐，绝不把 1080p 强行砍成 720p 导致文字发糊
            scaleFilter = "scale='trunc(min(1920,iw)/2)*2':-2"
            audioBitrate = "128k"; crf = "23"; x264Preset = "veryfast"
            // 低码率原片（< 1.8 Mbps）跳过低码率硬件 H.264，直接用 libx264 CRF 保文字锐利度
            tryVideoToolbox = srcKbps >= 1800
            useHEVCForVT = false
            vtTargetKbps = max(1200, min(3500, Int(Double(srcKbps) * 0.72)))
        case .compact:
            // 轻巧档提至 720p（宽度偶对齐）+ HEVC (H.265) 硬件高压缩比，实现清晰又明显瘦身
            scaleFilter = "scale='trunc(min(1280,iw)/2)*2':-2"
            audioBitrate = "96k"; crf = "27"; x264Preset = "superfast"
            tryVideoToolbox = true
            useHEVCForVT = true
            vtTargetKbps = max(350, min(1400, Int(Double(srcKbps) * 0.55)))
        }

        // 2A. 按策略尝试 macOS VideoToolbox 硬件加速编码（H.264 或 HEVC）
        if tryVideoToolbox {
            try? fm.removeItem(at: stagedOutput)
            try? fm.removeItem(at: progressFile)
            var vtArgs = [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                "-protocol_whitelist", "file",
                "-fflags", "+genpts", "-i", safeInput,
                "-map", "0:v:0", "-map", "0:a:0?"
            ]
            if let vf = scaleFilter {
                vtArgs.append(contentsOf: ["-vf", vf])
            }
            if useHEVCForVT {
                vtArgs.append(contentsOf: [
                    "-c:v", "hevc_videotoolbox",
                    "-tag:v", "hvc1"
                ])
            } else {
                vtArgs.append(contentsOf: [
                    "-c:v", "h264_videotoolbox"
                ])
            }
            vtArgs.append(contentsOf: [
                "-b:v", "\(vtTargetKbps)k",
                "-maxrate", "\(Int(Double(vtTargetKbps) * 1.4))k",
                "-bufsize", "\(vtTargetKbps * 2)k",
                "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", audioBitrate,
                "-avoid_negative_ts", "make_zero",
                "-movflags", "+faststart",
                "-progress", progressFile.path,
                stagedOutput.path
            ])

            let vtLabel = useHEVCForVT ? "FFmpeg HEVC 硬件高压缩" : "FFmpeg H.264 硬件加速"
            progress(0.08, "启动 \(vtLabel)...")
            do {
                let vtRes = try SafeProcessRunner.runWithWatchdog(
                    executablePath: ffmpegPath,
                    arguments: vtArgs,
                    watchDirectory: tempDir,
                    sampleInterval: 2.0,
                    stallTimeoutSeconds: 45.0,
                    hardTimeoutSeconds: longVideoHardCap,
                    activeCPUThresholdMs: 25.0,
                    cancellationToken: cancellationToken,
                    onHeartbeat: makeHeartbeat(label: vtLabel)
                )
                if vtRes.exitCode == 0,
                   let attrs = try? fm.attributesOfItem(atPath: stagedOutput.path),
                   let sz = attrs[.size] as? NSNumber, sz.int64Value > 1024 {
                    progress(0.96, "保存输出视频...")
                    try OutputPathResolver.commitStagedFile(stagedOutput, to: destinationURL)
                    progress(1.0, "完成")
                    return useHEVCForVT ? "FFmpeg (HEVC VideoToolbox 硬件压缩)" : "FFmpeg (H.264 VideoToolbox 硬件加速)"
                }
            } catch let err as ConversionError where err == .cancelled {
                throw err
            } catch {
                // VideoToolbox 硬件会话异常或无响应时，平滑回落至下方 libx264 软件编码
            }
        }

        // 2B. 低码率保清晰路径 或 硬件编码不可用时平滑回落 libx264 veryfast/superfast 快速软件编码
        try cancellationToken.throwIfCancelled()
        try? fm.removeItem(at: stagedOutput)
        try? fm.removeItem(at: progressFile)

        var x264Args = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-protocol_whitelist", "file",
            "-fflags", "+genpts", "-i", safeInput,
            "-map", "0:v:0", "-map", "0:a:0?"
        ]
        if let vf = scaleFilter {
            x264Args.append(contentsOf: ["-vf", vf])
        }
        x264Args.append(contentsOf: [
            "-c:v", "libx264", "-crf", crf, "-preset", x264Preset, "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", audioBitrate,
            "-avoid_negative_ts", "make_zero",
            "-movflags", "+faststart",
            "-progress", progressFile.path,
            stagedOutput.path
        ])

        progress(0.10, "FFmpeg H.264 快速转码中（活跃自动续期，可随时取消）...")
        let res = try SafeProcessRunner.runWithWatchdog(
            executablePath: ffmpegPath,
            arguments: x264Args,
            watchDirectory: tempDir,
            sampleInterval: 2.0,
            stallTimeoutSeconds: 45.0,
            hardTimeoutSeconds: longVideoHardCap,
            activeCPUThresholdMs: 30.0,
            cancellationToken: cancellationToken,
            onHeartbeat: makeHeartbeat(label: "FFmpeg H.264 快速转码")
        )
        guard res.exitCode == 0, fm.fileExists(atPath: stagedOutput.path) else {
            let errText = String(data: res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ConversionError.conversionFailed("FFmpeg 转码 MP4 失败\(errText.isEmpty ? "" : "：\(errText)")")
        }
        progress(0.96, "保存输出视频...")
        try OutputPathResolver.commitStagedFile(stagedOutput, to: destinationURL)
        progress(1.0, "完成")
        return "FFmpeg (H.264 快速转码)"
    }

    private func runFFmpegToGIF(
        ffmpegPath: String,
        sourceURL: URL,
        destinationURL: URL,
        quality: QualityPreset,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws -> Bool {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloFFmpeg_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let stagedOutput = tempDir.appendingPathComponent("output.gif")
        let maxGIFSeconds = 30.0
        let duration = probeDurationSeconds(url: sourceURL, cancellationToken: cancellationToken) ?? 0
        try cancellationToken.throwIfCancelled()
        let wasTruncated = duration > maxGIFSeconds

        let fps = Int(quality.gifFrameRate.rounded())
        let maxW = Int(quality.gifMaxWidth.rounded())
        let filter = "fps=\(fps),scale='min(\(maxW),iw)':-1:flags=lanczos,split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=bayer"

        let safeInput = try safeLocalFFmpegInput(sourceURL)
        progress(0.18, "FFmpeg 调色板高清 GIF 编码中...")
        let res = try SafeProcessRunner.runWithWatchdog(
            executablePath: ffmpegPath,
            arguments: [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                "-protocol_whitelist", "file",
                "-t", "\(Int(maxGIFSeconds))",
                "-i", safeInput,
                "-vf", filter,
                "-loop", "0",
                stagedOutput.path
            ],
            watchDirectory: tempDir,
            sampleInterval: 2.0,
            stallTimeoutSeconds: 45.0,
            hardTimeoutSeconds: 1800.0,
            activeCPUThresholdMs: 30.0,
            cancellationToken: cancellationToken,
            onHeartbeat: { elapsed, isActive, _ in
                let p = min(0.88, 0.22 + Double(elapsed) / (Double(elapsed) + 20.0) * 0.66)
                progress(p, "FFmpeg 生成 GIF 中 · 已耗时 \(elapsed)s\(isActive ? "（引擎活跃）" : "")")
            }
        )
        guard res.exitCode == 0, fm.fileExists(atPath: stagedOutput.path) else {
            let errText = String(data: res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ConversionError.conversionFailed("FFmpeg 生成 GIF 失败\(errText.isEmpty ? "" : "：\(errText)")")
        }
        progress(0.95, "保存动图文件...")
        try OutputPathResolver.commitStagedFile(stagedOutput, to: destinationURL)
        progress(1.0, "完成")
        return wasTruncated
    }

    private func runFFmpegExtractAudio(
        ffmpegPath: String,
        sourceURL: URL,
        destinationURL: URL,
        format: String,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloFFmpeg_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let safeInput = try safeLocalFFmpegInput(sourceURL)
        let stagedOutput = tempDir.appendingPathComponent("output.\(format)")
        // 显式映射首条音轨并禁用视频/字幕/数据轨（-map 0:a:0 -vn -sn -dn），避免含 PGS/VobSub 图形字幕的 MKV 封装 M4A 报错
        var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-protocol_whitelist", "file", "-i", safeInput, "-map", "0:a:0", "-vn", "-sn", "-dn"]
        if format == "mp3" {
            args.append(contentsOf: ["-c:a", "libmp3lame", "-q:a", "2", stagedOutput.path])
        } else {
            args.append(contentsOf: ["-c:a", "aac", "-b:a", "192k", stagedOutput.path])
        }

        progress(0.20, "FFmpeg 提取 \(format.uppercased()) 音频中...")
        let res = try SafeProcessRunner.runWithWatchdog(
            executablePath: ffmpegPath,
            arguments: args,
            watchDirectory: tempDir,
            sampleInterval: 1.5,
            stallTimeoutSeconds: 45.0,
            hardTimeoutSeconds: 1800.0,
            activeCPUThresholdMs: 20.0,
            cancellationToken: cancellationToken,
            onHeartbeat: { elapsed, isActive, _ in
                let p = min(0.88, 0.25 + Double(elapsed) / (Double(elapsed) + 15.0) * 0.63)
                progress(p, "FFmpeg 提取音频中 · 已耗时 \(elapsed)s\(isActive ? "（引擎活跃）" : "")")
            }
        )
        guard res.exitCode == 0,
              let attrs = try? fm.attributesOfItem(atPath: stagedOutput.path),
              let sz = attrs[.size] as? NSNumber, sz.int64Value > 128 else {
            let errText = String(data: res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ConversionError.conversionFailed("提取音频失败（请确认该视频包含音轨）\(errText.isEmpty ? "" : "：\(errText)")")
        }
        progress(0.95, "保存音频文件...")
        try OutputPathResolver.commitStagedFile(stagedOutput, to: destinationURL)
        progress(1.0, "完成")
    }

    // MARK: - macOS 原生 AVFoundation 通道（MOV / MP4 / M4V 零外部依赖）

    private func exportGIFNative(
        from sourceURL: URL,
        to destURL: URL,
        quality: QualityPreset,
        cancellationToken: CancellationToken,
        progress: ProgressHandler
    ) throws -> Bool {
        try cancellationToken.throwIfCancelled()
        let asset = AVURLAsset(url: sourceURL)
        guard !asset.tracks(withMediaType: .video).isEmpty else {
            throw ConversionError.invalidInput("该文件不包含视频轨，无法生成 GIF 动图")
        }
        let durationSec = CMTimeGetSeconds(asset.duration)
        guard durationSec.isFinite && durationSec > 0 else {
            throw ConversionError.invalidInput("无法读取视频时长")
        }

        let maxGIFSeconds = 30.0
        let wasTruncated = durationSec > maxGIFSeconds
        let effectiveDuration = min(durationSec, maxGIFSeconds)
        // 原生 ImageIO 会在内存中缓存全部 GIF 帧直至 Finalize，限制总帧数 <= 240 且边长 <= 720 防止 2.6GB OOM
        let rawFPS = quality.gifFrameRate
        let maxNativeFrames = 240
        let desiredFrames = max(1, Int((effectiveDuration * rawFPS).rounded()))
        let frameCount = min(maxNativeFrames, desiredFrames)
        let frameDelay = effectiveDuration / Double(frameCount)
        let maxDim = min(quality.gifMaxWidth, 720.0)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.03, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.03, preferredTimescale: 600)
        generator.maximumSize = CGSize(width: maxDim, height: maxDim)

        guard let destination = CGImageDestinationCreateWithURL(
            destURL as CFURL,
            "com.compuserve.gif" as CFString,
            frameCount,
            nil
        ) else {
            throw ConversionError.conversionFailed("无法创建 GIF 输出文件")
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ]

        var writtenFrames = 0
        for i in 0..<frameCount {
            try cancellationToken.throwIfCancelled()
            autoreleasepool {
                progress(Double(i) / Double(frameCount) * 0.9, "采样 GIF 第 \(i + 1)/\(frameCount) 帧...")
                let t = CMTime(seconds: Double(i) * frameDelay, preferredTimescale: 600)
                if let cgImage = try? generator.copyCGImage(at: t, actualTime: nil) {
                    CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
                    writtenFrames += 1
                }
            }
        }

        try cancellationToken.throwIfCancelled()
        guard writtenFrames > 0, CGImageDestinationFinalize(destination) else {
            throw ConversionError.conversionFailed("GIF 编码失败")
        }
        progress(1.0, "GIF 导出完成")
        return wasTruncated
    }

    private func exportVideoNative(
        from sourceURL: URL,
        to destURL: URL,
        quality: QualityPreset,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws {
        try cancellationToken.throwIfCancelled()
        let asset = AVURLAsset(url: sourceURL)
        guard asset.isExportable else {
            throw ConversionError.invalidInput("当前视频编码格式不受 macOS 原生 AVFoundation 支持导出")
        }
        let preset: String
        switch quality {
        case .original: preset = AVAssetExportPresetHighestQuality
        case .balanced: preset = AVAssetExportPreset1920x1080
        case .compact: preset = AVAssetExportPreset1280x720
        }

        guard let session = AVAssetExportSession(asset: asset, presetName: preset)
                ?? AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetMediumQuality) else {
            throw ConversionError.conversionFailed("无法初始化视频导出会话")
        }

        session.outputURL = destURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        try runExportSession(session, label: "转码 MP4 中...", cancellationToken: cancellationToken, progress: progress)
    }

    private func extractM4ANative(
        from sourceURL: URL,
        to destURL: URL,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws {
        try cancellationToken.throwIfCancelled()
        let asset = AVURLAsset(url: sourceURL)
        guard !asset.tracks(withMediaType: .audio).isEmpty else {
            throw ConversionError.invalidInput("该视频不包含音轨")
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ConversionError.conversionFailed("无法初始化音频导出会话")
        }
        session.outputURL = destURL
        session.outputFileType = .m4a
        try runExportSession(session, label: "提取音频中...", cancellationToken: cancellationToken, progress: progress)
    }

    private func runExportSession(
        _ session: AVAssetExportSession,
        label: String,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws {
        try cancellationToken.throwIfCancelled()

        final class ExportState {
            let lock = NSLock()
            var started = false
            var cancelled = false
            var finished = false
            var exportError: Error? = nil
        }

        let state = ExportState()
        let semaphore = DispatchSemaphore(value: 0)

        let cancelHandlerID = cancellationToken.onCancel {
            state.lock.lock()
            state.cancelled = true
            let shouldCancelNow = state.started && !state.finished
            state.lock.unlock()
            if shouldCancelNow {
                session.cancelExport()
            }
        }
        defer { cancellationToken.removeHandler(cancelHandlerID) }

        state.lock.lock()
        if state.cancelled || cancellationToken.isCancelled {
            state.lock.unlock()
            throw ConversionError.cancelled
        }
        state.started = true
        state.lock.unlock()

        session.exportAsynchronously {
            let err: Error?
            if session.status == .cancelled || cancellationToken.isCancelled {
                err = ConversionError.cancelled
            } else if session.status != .completed {
                err = session.error ?? ConversionError.conversionFailed("媒体导出未完成（状态：\(session.status.rawValue)）")
            } else {
                err = nil
            }
            state.lock.lock()
            state.exportError = err
            state.finished = true
            state.lock.unlock()
            semaphore.signal()
        }

        // 启动后若在窗口期内恰好取消，补发一次 cancelExport()
        state.lock.lock()
        let lateCancel = (state.cancelled || cancellationToken.isCancelled) && !state.finished
        state.lock.unlock()
        if lateCancel {
            session.cancelExport()
        }

        // 单线程进度的静默看门狗循环（无并发 timer 竞态）：
        // 只要 session.progress 持续推进就自动续期（支持长视频至 4 小时上限），仅连续 45 秒停滞才中止
        let stallTimeoutSeconds: TimeInterval = 45.0
        let hardTimeoutSeconds: TimeInterval = 14400.0
        let startUptime = ProcessInfo.processInfo.systemUptime
        var lastProgress: Float = -1.0
        var lastActiveUptime = startUptime

        while semaphore.wait(timeout: .now() + 0.25) == .timedOut {
            let curProgress = session.progress
            let now = ProcessInfo.processInfo.systemUptime
            if curProgress > lastProgress + 0.0005 {
                lastProgress = curProgress
                lastActiveUptime = now
            }
            progress(min(0.99, max(0.0, Double(curProgress))), label)

            if cancellationToken.isCancelled {
                session.cancelExport()
                _ = semaphore.wait(timeout: .now() + 5.0)
                throw ConversionError.cancelled
            }
            if now - lastActiveUptime >= stallTimeoutSeconds {
                session.cancelExport()
                _ = semaphore.wait(timeout: .now() + 5.0)
                throw ConversionError.conversionFailed("媒体转码已连续 \(Int(stallTimeoutSeconds)) 秒无进度推进，已自动安全中止")
            }
            if now - startUptime >= hardTimeoutSeconds {
                session.cancelExport()
                _ = semaphore.wait(timeout: .now() + 5.0)
                throw ConversionError.conversionFailed("媒体转码总耗时超过最大安全上限（4 小时），已自动安全中止")
            }
        }

        state.lock.lock()
        let finalError = state.exportError
        state.lock.unlock()
        if let err = finalError {
            throw err
        }
        progress(1.0, "完成")
    }
}
