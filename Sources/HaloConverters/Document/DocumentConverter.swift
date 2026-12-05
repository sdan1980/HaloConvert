import Foundation
import AppKit
import CoreGraphics
import PDFKit
import HaloCore

/// 独立文档转换模块：
/// - Word (.docx/.doc/.rtf) → PDF：优先纯后台无头 LibreOffice（20s 超时保护），否则毫秒级纯 Swift 原生 CoreText 引擎（绝不弹出 GUI 办公软件卡死桌面）
/// - PDF → Word (.docx)：纯原生 PDFKit + Apple Vision OCR + OpenXML（零弹窗、后台安全执行）
/// - Word → 图片 / Markdown / TXT
/// - Markdown (.md) → PDF / 长图 / Word / HTML
public final class DocumentConverter: FileConverter {
    public let converterID = "document"
    public let displayName = "文档与办公转换模块"

    public init() {}

    public func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] {
        switch kind {
        case .singlePDF:
            return [
                ConversionNode(
                    id: "doc.pdfToWord",
                    title: L10n.t("转 Word", "To Word"),
                    subtitle: "DOCX",
                    sfSymbol: "doc.text.fill",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "pdfToWord",
                        targetFormat: "docx",
                        displayTitle: L10n.t("PDF 转为 Word (.docx)", "PDF to Word (.docx)")
                    )
                )
            ]

        case .wordDocument:
            return [
                ConversionNode(
                    id: "doc.wordToPDF",
                    title: L10n.t("转 PDF", "To PDF"),
                    subtitle: L10n.t("原生极速", "Fast Export"),
                    sfSymbol: "doc.richtext.fill",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "wordToPDF",
                        targetFormat: "pdf",
                        displayTitle: L10n.t("Word 转为 PDF", "Word to PDF")
                    )
                ),
                ConversionNode(
                    id: "doc.wordToImage",
                    title: L10n.t("转图片", "Images"),
                    sfSymbol: "photo.on.rectangle",
                    children: [
                        ConversionNode(
                            id: "doc.wordToImage.png",
                            title: "PNG",
                            children: ConversionNode.qualityChildren(
                                prefixID: "doc.wordToImage.png",
                                converterID: converterID,
                                operationID: "wordToImages",
                                targetFormat: "png",
                                titlePrefix: L10n.t("Word 转 PNG", "Word to PNG")
                            )
                        ),
                        ConversionNode(
                            id: "doc.wordToImage.jpg",
                            title: "JPG",
                            children: ConversionNode.qualityChildren(
                                prefixID: "doc.wordToImage.jpg",
                                converterID: converterID,
                                operationID: "wordToImages",
                                targetFormat: "jpg",
                                titlePrefix: L10n.t("Word 转 JPG", "Word to JPG")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "doc.wordToText",
                    title: L10n.t("转文本", "Text"),
                    sfSymbol: "text.alignleft",
                    children: [
                        ConversionNode(
                            id: "doc.wordToMD",
                            title: "Markdown",
                            subtitle: L10n.t("保留标题结构", "Headings"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "wordToText",
                                targetFormat: "md",
                                displayTitle: L10n.t("Word 转 Markdown", "Word to Markdown")
                            )
                        ),
                        ConversionNode(
                            id: "doc.wordToTXT",
                            title: "TXT",
                            subtitle: L10n.t("纯文本直出", "Plain Text"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "wordToText",
                                targetFormat: "txt",
                                displayTitle: L10n.t("Word 转 TXT", "Word to TXT")
                            )
                        )
                    ]
                )
            ]

        case .markdownDocument:
            return [
                ConversionNode(
                    id: "doc.mdToPDF",
                    title: L10n.t("转 PDF", "To PDF"),
                    subtitle: L10n.t("矢量排版", "Vector PDF"),
                    sfSymbol: "doc.richtext",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "mdToPDF",
                        targetFormat: "pdf",
                        displayTitle: L10n.t("Markdown 转 PDF", "Markdown to PDF")
                    )
                ),
                ConversionNode(
                    id: "doc.mdToImage",
                    title: L10n.t("转长图", "Long Img"),
                    sfSymbol: "photo",
                    children: ConversionNode.qualityChildren(
                        prefixID: "doc.mdToImage",
                        converterID: converterID,
                        operationID: "mdToImage",
                        targetFormat: "png",
                        titlePrefix: L10n.t("Markdown 转长图", "Markdown to Long Image")
                    )
                ),
                ConversionNode(
                    id: "doc.mdToWord",
                    title: L10n.t("转 Word", "To Word"),
                    subtitle: "DOCX",
                    sfSymbol: "doc.text",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "mdToWord",
                        targetFormat: "docx",
                        displayTitle: L10n.t("Markdown 转 Word", "Markdown to Word")
                    )
                ),
                ConversionNode(
                    id: "doc.mdToHTML",
                    title: L10n.t("转 HTML", "To HTML"),
                    subtitle: L10n.t("网页直出", "Web Page"),
                    sfSymbol: "chevron.left.slash.chevron.right",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "mdToHTML",
                        targetFormat: "html",
                        displayTitle: L10n.t("Markdown 转 HTML", "Markdown to HTML")
                    )
                )
            ]

        default:
            return []
        }
    }

    public func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
        guard let src = request.inputURLs.first else {
            throw ConversionError.invalidInput("未提供文档文件")
        }

        switch request.action.operationID {
        case "wordToPDF":
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: "pdf"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            let engine = try convertWordToPDF(
                sourceURL: src,
                destinationURL: outURL,
                preference: request.settings.officeEnginePreference,
                cancellationToken: request.cancellationToken,
                progress: progress
            )
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: engine,
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "wordToImages":
            let tempPDF = FileManager.default.temporaryDirectory.appendingPathComponent("HaloWord_\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: tempPDF) }

            let engine = try convertWordToPDF(
                sourceURL: src,
                destinationURL: tempPDF,
                preference: request.settings.officeEnginePreference,
                cancellationToken: request.cancellationToken
            ) { p, msg in
                progress(p * 0.45, msg)
            }
            let createdSubfolder = request.settings.createSubfolderForMultiOutput
            let outDir = try OutputPathResolver.multiFileOutputDirectory(
                for: src,
                formatTag: request.action.targetFormat,
                createSubfolder: createdSubfolder
            )
            do {
                let quality = request.action.quality ?? .balanced
                let outputs = try PDFUtilities.exportPDFToImages(
                    pdfURL: tempPDF,
                    outputDirectory: outDir,
                    format: request.action.targetFormat,
                    quality: quality,
                    cancellationToken: request.cancellationToken,
                    rollbackPartialOutputsOnFailure: !createdSubfolder
                ) { p, msg in
                    progress(0.45 + p * 0.55, msg)
                }
                return ConversionResult(
                    outputURLs: outputs,
                    primaryRevealURL: outDir,
                    engineUsed: "\(engine) + PDFKit",
                    summary: "已导出 \(outputs.count) 页图片至 \(outDir.lastPathComponent)/"
                )
            } catch {
                if createdSubfolder {
                    OutputPathResolver.rollbackFailedOutput(createdDirectory: outDir)
                }
                throw error
            }

        case "wordToText":
            try request.cancellationToken.throwIfCancelled()
            progress(0.3, "解析文档段落结构...")
            let paragraphs = try DocxNativeEngine.parseDocx(url: src)
            try request.cancellationToken.throwIfCancelled()
            let isMD = request.action.targetFormat.lowercased() == "md"
            let content = paragraphs.map { p -> String in
                if isMD && p.headingLevel > 0 {
                    return String(repeating: "#", count: min(4, p.headingLevel)) + " " + p.text
                }
                return p.text
            }.joined(separator: "\n\n")

            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: request.action.targetFormat
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            try content.write(to: outURL, atomically: true, encoding: .utf8)
            progress(1.0, "完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "HaloConvert 纯 Swift 原生解析",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "pdfToWord":
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: "docx"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            let engine = try convertPDFToWord(
                sourceURL: src,
                destinationURL: outURL,
                settings: request.settings,
                cancellationToken: request.cancellationToken,
                progress: progress
            )
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: engine,
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "mdToHTML":
            try request.cancellationToken.throwIfCancelled()
            progress(0.3, "渲染 Markdown...")
            let md = try String(contentsOf: src, encoding: .utf8)
            let html = DocxNativeEngine.markdownToHTML(markdown: md, title: src.deletingPathExtension().lastPathComponent)
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: "html"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            try html.write(to: outURL, atomically: true, encoding: .utf8)
            progress(1.0, "完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "HaloConvert 原生 Markdown 引擎",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "mdToPDF":
            try request.cancellationToken.throwIfCancelled()
            progress(0.3, "排版 Markdown 富文本...")
            let md = try String(contentsOf: src, encoding: .utf8)
            let attr = DocxNativeEngine.markdownToAttributedString(md)
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: "pdf"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            progress(0.7, "CoreText 导出矢量 PDF...")
            try DocxNativeEngine.renderAttributedStringToPDF(attr, to: outURL, cancellationToken: request.cancellationToken)
            progress(1.0, "完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 CoreText PDF",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "mdToImage":
            let quality = request.action.quality ?? .balanced
            let tempPDF = FileManager.default.temporaryDirectory.appendingPathComponent("HaloMD_\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: tempPDF) }

            progress(0.2, "排版 Markdown 文档...")
            let md = try String(contentsOf: src, encoding: .utf8)
            let attr = DocxNativeEngine.markdownToAttributedString(md)
            try DocxNativeEngine.renderAttributedStringToPDF(attr, to: tempPDF, cancellationToken: request.cancellationToken)

            guard let doc = PDFDocument(url: tempPDF), doc.pageCount > 0 else {
                throw ConversionError.conversionFailed("无法渲染 Markdown 页面")
            }
            let stitched = try PDFUtilities.renderPDFToLongImageStreaming(
                doc: doc,
                quality: quality,
                cancellationToken: request.cancellationToken
            ) { p, msg in
                progress(0.3 + p * 0.58, msg)
            }
            let ext = quality == .original ? "png" : "jpg"
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                suffix: "长图",
                extension: ext
            )
            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                try ImagePipeline.encode(
                    image: stitched,
                    to: stagedURL,
                    format: ext,
                    quality: quality,
                    dpi: quality.pdfRenderDPI,
                    skipResize: true
                )
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }
            progress(1.0, "完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 CoreText + PDFKit",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "mdToWord":
            try request.cancellationToken.throwIfCancelled()
            progress(0.3, "转换 Markdown 结构为 Word...")
            let md = try String(contentsOf: src, encoding: .utf8)
            let blocks = md.components(separatedBy: .newlines).map { line -> DocxNativeEngine.DocxBlock in
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("#") {
                    let clean = t.drop(while: { $0 == "#" || $0 == " " })
                    return DocxNativeEngine.DocxBlock(isHeading: true, text: String(clean))
                }
                return DocxNativeEngine.DocxBlock(isHeading: false, text: line)
            }
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: "docx"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            try DocxNativeEngine.writeDocx(blocks: blocks, to: outURL, cancellationToken: request.cancellationToken)
            progress(1.0, "完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "HaloConvert 纯 Swift OpenXML",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        default:
            throw ConversionError.unsupportedAction(request.action.operationID)
        }
    }

    // MARK: - Word → PDF 多引擎路由（接入 CPU+IO 双信号静默无进展检测，活跃自动续期、真卡死 45 秒自动中止）

    private func convertWordToPDF(
        sourceURL: URL,
        destinationURL: URL,
        preference: OfficeEnginePreference,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws -> String {
        try cancellationToken.throwIfCancelled()
        let detected = OfficeEngineDetector.detect()

        switch preference {
        case .microsoftWord:
            if detected.hasMicrosoftWord {
                try runMicrosoftWordConversion(
                    sourceURL: sourceURL,
                    destinationURL: destinationURL,
                    targetFileFormat: "format PDF",
                    outputExtension: "pdf",
                    cancellationToken: cancellationToken,
                    progress: progress
                )
                progress(1.0, "完成")
                return "Microsoft Word (原版排版)"
            }

        case .autoBest:
            if let soffice = detected.libreOfficePath {
                do {
                    try runLibreOfficeWordToPDF(
                        sofficePath: soffice,
                        sourceURL: sourceURL,
                        destinationURL: destinationURL,
                        cancellationToken: cancellationToken,
                        progress: progress
                    )
                    progress(1.0, "完成")
                    return "LibreOffice (无头高保真)"
                } catch ConversionError.cancelled {
                    throw ConversionError.cancelled
                } catch {
                    // 无头 LibreOffice 失败时自动回退原生引擎
                }
            }

        case .nativeOnly:
            break
        }

        try cancellationToken.throwIfCancelled()
        progress(0.35, "使用 HaloConvert 原生引擎读取文档与表格...")
        let payload = try DocxNativeEngine.loadRichDocumentFromWord(url: sourceURL)
        try cancellationToken.throwIfCancelled()
        progress(0.70, "AppKit TextKit 排版导出矢量 PDF...")
        try DocxNativeEngine.renderRichDocumentToPDF(payload, to: destinationURL, cancellationToken: cancellationToken)
        progress(1.0, "完成")
        return "HaloConvert 原生 TextKit 引擎"
    }

    private func convertPDFToWord(
        sourceURL: URL,
        destinationURL: URL,
        settings: AppSettingsSnapshot,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws -> String {
        let doc = try PDFUtilities.openUnlockedPDF(at: sourceURL)
        let detected = OfficeEngineDetector.detect()

        switch settings.officeEnginePreference {
        case .microsoftWord:
            if detected.hasMicrosoftWord {
                // 用户明确选择 Microsoft Word 时绝不静默吞错回落纯文本，若失败直接透出清晰诊断原因
                let cleanedWatermarks = try runMicrosoftWordConversion(
                    sourceURL: sourceURL,
                    destinationURL: destinationURL,
                    targetFileFormat: "format document default",
                    outputExtension: "docx",
                    isPDFReflow: true,
                    cancellationToken: cancellationToken,
                    progress: progress
                )
                progress(1.0, "完成")
                return cleanedWatermarks
                    ? "Microsoft Word (原版重排 · 已去水印)"
                    : "Microsoft Word (原版重排)"
            }

        case .autoBest:
            if let soffice = detected.libreOfficePath {
                do {
                    try runLibreOfficePDFToWord(
                        sofficePath: soffice,
                        sourceURL: sourceURL,
                        destinationURL: destinationURL,
                        cancellationToken: cancellationToken,
                        progress: progress
                    )
                    progress(1.0, "完成")
                    return "LibreOffice (无头重排)"
                } catch ConversionError.cancelled {
                    throw ConversionError.cancelled
                } catch {
                    // 无头 LibreOffice 失败时回落至结构化原生引擎
                }
            }

        case .nativeOnly:
            break
        }

        return try PDFToDocxNativeEngine.convert(
            document: doc,
            to: destinationURL,
            enableOCR: settings.enableOCRForScannedPDF,
            cancellationToken: cancellationToken,
            progress: progress
        )
    }

    /// 通过 Microsoft Word 沙盒 Group Container 中转目录 + 双信号 Stall Watchdog 执行高保真转换：
    /// - 每 2 秒实时采样 Microsoft Word CPU 累计时间 + 中转输出目录字节变化
    /// - 只要 Word 仍在活跃转换大文档（CPU 活跃或输出增长）就自动续期、绝不误杀
    /// - Word → PDF 连续 45 秒彻底静止才强杀；PDF → Word 因可能等待微软在线/重排服务，静默容忍窗口放宽至 180 秒
    /// 全局串行锁：Microsoft Word 为单进程 GUI 应用，严禁两个并发任务同时通过 AppleScript 操控 Word
    private static let wordAutomationLock = NSLock()

    private static func acquireWordAutomationLock(cancellationToken: CancellationToken) throws {
        while !wordAutomationLock.try() {
            try cancellationToken.throwIfCancelled()
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    @discardableResult
    private func runMicrosoftWordConversion(
        sourceURL: URL,
        destinationURL: URL,
        targetFileFormat: String,
        outputExtension: String,
        isPDFReflow: Bool = false,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws -> Bool {
        try cancellationToken.throwIfCancelled()
        let fm = FileManager.default
        let stagingParent = OfficeEngineDetector.wordSandboxStagingParentDirectory()
        let jobDir = stagingParent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: jobDir, withIntermediateDirectories: true, attributes: nil)
        defer { try? fm.removeItem(at: jobDir) }

        let sizeText = FileClassifier.formattedFileSize(url: sourceURL)
        progress(0.10, "准备中转文档\(sizeText.isEmpty ? "" : "（\(sizeText)）")...")
        let inputExt = sourceURL.pathExtension.isEmpty ? "docx" : sourceURL.pathExtension.lowercased()
        let uniqueTag = "halo_\(UUID().uuidString.prefix(8))"
        let stagedInput = jobDir.appendingPathComponent("\(uniqueTag).\(inputExt)")
        let stagedOutput = jobDir.appendingPathComponent("output.\(outputExtension)")

        var didCleanWatermarks = false
        if isPDFReflow {
            progress(0.14, "检测并清洗中转 PDF 干扰水印（不改原文件）...")
            let cleanRes = PDFWatermarkCleaner.prepareCleanPDF(
                sourceURL: sourceURL,
                destinationURL: stagedInput,
                cancellationToken: cancellationToken
            )
            didCleanWatermarks = cleanRes.didClean
            if didCleanWatermarks {
                progress(0.18, "已自动清洗 \(cleanRes.totalRemoved) 处干扰水印，交由 Word 原版重排...")
            }
        } else {
            try fm.copyItem(at: sourceURL, to: stagedInput)
        }
        try cancellationToken.throwIfCancelled()
        if !fm.fileExists(atPath: stagedInput.path) {
            try fm.copyItem(at: sourceURL, to: stagedInput)
        }
        try cancellationToken.throwIfCancelled()

        // 严格串行访问 Microsoft Word，防止双并发任务互相抢占文档
        progress(0.20, "等待 Microsoft Word 引擎就绪...")
        try Self.acquireWordAutomationLock(cancellationToken: cancellationToken)
        defer { Self.wordAutomationLock.unlock() }
        try cancellationToken.throwIfCancelled()

        let hardCapSeconds = 1800
        let stallLimitSeconds: TimeInterval = isPDFReflow ? 180.0 : 45.0
        let cpuThresholdMs: Double = isPDFReflow ? 25.0 : 40.0
        progress(
            0.22,
            isPDFReflow
                ? "Microsoft Word 正在原版重排 PDF（保留目录/表格/图片，可随时取消）..."
                : "Microsoft Word 转换中（活跃自动续期，可随时取消）..."
        )

        // 仅在 Word → PDF 路径中，对临时中转副本隐藏并接受修订/批注，导出满页居中无右侧灰栏的干净定稿（绝不改动原文件）
        let cleanMarkupScript: String = (!isPDFReflow && outputExtension.lowercased() == "pdf") ? """
                            try
                                set track revisions of targetDoc to false
                            end try
                            try
                                set show revisions of targetDoc to false
                            end try
                            try
                                accept all revisions targetDoc
                            end try
                            try
                                delete all comments targetDoc
                            end try
                            try
                                set activeWin to active window of targetDoc
                                set docView to view of activeWin
                                set revisions view of docView to revisions view final
                                set show revisions and comments of docView to false
                                set show comments of docView to false
                                set show format changes of docView to false
                                set show insertions and deletions of docView to false
                            end try
        """ : ""

        // 严格仅按唯一中转标识 matchTag 锁定本次任务打开的文档：
        // 绝不使用 active document 或 beforeNames 模糊猜测兜底，100% 杜绝误导出或误关用户自有未保存文档！
        let script = """
        on run argv
            set inPath to item 1 of argv
            set outPath to item 2 of argv
            set matchTag to item 3 of argv
            set inFile to POSIX file inPath
            set outFile to POSIX file outPath
            with timeout of \(hardCapSeconds) seconds
                tell application "Microsoft Word"
                    open inFile confirm conversions false add to recent files false
                    set targetDoc to missing value
                    repeat 80 times
                        try
                            set allDocs to every document
                            repeat with d in allDocs
                                set dName to ""
                                try
                                    set dName to name of d
                                end try
                                if dName contains matchTag then
                                    set targetDoc to d
                                    exit repeat
                                end if
                            end repeat
                        end try
                        if targetDoc is not missing value then exit repeat
                        delay 0.25
                    end repeat
                    if targetDoc is missing value then
                        error "Microsoft Word 未能成功打开指定中转文档（可能被权限或格式转换弹窗拦截），已安全中止以保护现有文档"
                    end if
        \(cleanMarkupScript)
                    try
                        save as targetDoc file name (outFile as text) file format \(targetFileFormat) add to recent files false
                    on error errMsg number errNum
                        try
                            close targetDoc saving no
                        end try
                        error errMsg number errNum
                    end try
                    try
                        close targetDoc saving no
                    end try
                end tell
            end timeout
        end run
        """

        let res = try SafeProcessRunner.runWithWatchdog(
            executablePath: "/usr/bin/osascript",
            arguments: ["-e", script, stagedInput.path, stagedOutput.path, uniqueTag],
            watchDirectory: jobDir,
            extraWatchPIDs: {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.Word")
                    .map { $0.processIdentifier }
            },
            sampleInterval: 2.0,
            stallTimeoutSeconds: stallLimitSeconds,
            hardTimeoutSeconds: TimeInterval(hardCapSeconds),
            activeCPUThresholdMs: cpuThresholdMs,
            cancellationToken: cancellationToken,
            onHeartbeat: { elapsed, isActive, idleSec in
                let fakeProgress = min(0.88, 0.25 + Double(elapsed) / (Double(elapsed) + 40.0) * 0.63)
                if isActive {
                    let actionLabel = isPDFReflow ? "Microsoft Word 重排 PDF 中" : "Microsoft Word 转换中"
                    progress(fakeProgress, "\(actionLabel) · 已耗时 \(elapsed)s（引擎活跃）")
                } else if isPDFReflow && idleSec >= 8 {
                    progress(fakeProgress, "Microsoft Word 重排等待中（若有确认框请点确定）· \(idleSec)s / \(Int(stallLimitSeconds))s")
                } else {
                    progress(fakeProgress, "Microsoft Word 等待响应 · \(idleSec)s / \(Int(stallLimitSeconds))s")
                }
            }
        )

        guard res.exitCode == 0, fm.fileExists(atPath: stagedOutput.path) else {
            let errText = String(data: res.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ConversionError.engineUnavailable(
                "Microsoft Word 转换失败（请确认已授权控制 Word 且未在弹窗中点取消，或可在偏好设置切换为其他引擎）\(errText.isEmpty ? "" : "：\(errText)")"
            )
        }
        progress(0.92, "正在保存输出文件...")
        try OutputPathResolver.commitStagedFile(stagedOutput, to: destinationURL)
        return didCleanWatermarks
    }

    private func runLibreOfficeWordToPDF(
        sofficePath: String,
        sourceURL: URL,
        destinationURL: URL,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloLO_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        let outDir = tempDir.appendingPathComponent("out", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("lo_profile", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true, attributes: nil)
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true, attributes: nil)

        let stallLimitSeconds: TimeInterval = 45.0
        progress(0.20, "LibreOffice 无头高保真转换中（活跃自动续期）...")

        // 注入独立 -env:UserInstallation，彻底隔离并发 soffice 实例与用户桌面版 LibreOffice
        let res = try SafeProcessRunner.runWithWatchdog(
            executablePath: sofficePath,
            arguments: [
                "-env:UserInstallation=\(profileDir.absoluteString)",
                "--headless", "--nologo", "--nofirststartwizard",
                "--convert-to", "pdf",
                "--outdir", outDir.path,
                sourceURL.path
            ],
            watchDirectory: outDir,
            sampleInterval: 2.0,
            stallTimeoutSeconds: stallLimitSeconds,
            hardTimeoutSeconds: 1800.0,
            activeCPUThresholdMs: 40.0,
            cancellationToken: cancellationToken,
            onHeartbeat: { elapsed, isActive, idleSec in
                let fakeProgress = min(0.88, 0.25 + Double(elapsed) / (Double(elapsed) + 30.0) * 0.63)
                if isActive {
                    progress(fakeProgress, "LibreOffice 转换中 · 已耗时 \(elapsed)s（引擎活跃）")
                } else {
                    progress(fakeProgress, "LibreOffice 等待响应 · \(idleSec)s / \(Int(stallLimitSeconds))s")
                }
            }
        )
        let expected = outDir.appendingPathComponent(sourceURL.deletingPathExtension().lastPathComponent + ".pdf")
        guard res.exitCode == 0, fm.fileExists(atPath: expected.path) else {
            throw ConversionError.engineUnavailable("LibreOffice 转换未返回输出")
        }
        try OutputPathResolver.commitStagedFile(expected, to: destinationURL)
    }

    private func runLibreOfficePDFToWord(
        sofficePath: String,
        sourceURL: URL,
        destinationURL: URL,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloLO_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        let outDir = tempDir.appendingPathComponent("out", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("lo_profile", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true, attributes: nil)
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true, attributes: nil)

        let stallLimitSeconds: TimeInterval = 60.0
        progress(0.20, "LibreOffice 无头重排 PDF 中（活跃自动续期）...")

        let res = try SafeProcessRunner.runWithWatchdog(
            executablePath: sofficePath,
            arguments: [
                "-env:UserInstallation=\(profileDir.absoluteString)",
                "--headless", "--nologo", "--nofirststartwizard",
                "--infilter=writer_pdf_import",
                "--convert-to", "docx",
                "--outdir", outDir.path,
                sourceURL.path
            ],
            watchDirectory: outDir,
            sampleInterval: 2.0,
            stallTimeoutSeconds: stallLimitSeconds,
            hardTimeoutSeconds: 1800.0,
            activeCPUThresholdMs: 40.0,
            cancellationToken: cancellationToken,
            onHeartbeat: { elapsed, isActive, idleSec in
                let fakeProgress = min(0.88, 0.25 + Double(elapsed) / (Double(elapsed) + 30.0) * 0.63)
                if isActive {
                    progress(fakeProgress, "LibreOffice 重排 PDF 中 · 已耗时 \(elapsed)s（引擎活跃）")
                } else {
                    progress(fakeProgress, "LibreOffice 等待响应 · \(idleSec)s / \(Int(stallLimitSeconds))s")
                }
            }
        )
        let expected = outDir.appendingPathComponent(sourceURL.deletingPathExtension().lastPathComponent + ".docx")
        guard res.exitCode == 0, fm.fileExists(atPath: expected.path) else {
            throw ConversionError.engineUnavailable("LibreOffice PDF → Word 未返回输出")
        }
        try OutputPathResolver.commitStagedFile(expected, to: destinationURL)
    }
}
