import Foundation
import CoreGraphics
import ImageIO
import PDFKit
import Quartz
import Vision
import HaloCore

/// 独立 PDF 工具能力（渲染、文本/Vision OCR 提取、重采样压缩、合并、流式长图）
public enum PDFUtilities {
    /// PDFKit 在 macOS 上非线程安全（耦合 AppKit 图形/字体缓存），统一使用递归锁串行保护跨并发任务的 PDFKit 访问
    public static let pdfKitLock = NSRecursiveLock()

    public static func withPDFKitLock<T>(_ body: () throws -> T) rethrows -> T {
        pdfKitLock.lock()
        defer { pdfKitLock.unlock() }
        return try body()
    }

    /// 打开 PDF 并严格检查密码锁定与空页状态（防止加密 PDF 静默吐出空白图片/空 Word）
    public static func openUnlockedPDF(at url: URL) throws -> PDFDocument {
        return try withPDFKitLock {
            guard let doc = PDFDocument(url: url) else {
                throw ConversionError.invalidInput("无法打开 PDF 文件：\(url.lastPathComponent)")
            }
            if doc.isLocked {
                throw ConversionError.invalidInput("该 PDF 受密码保护，请先解锁后再转换")
            }
            guard doc.pageCount > 0 else {
                throw ConversionError.invalidInput("PDF 文件页数为 0")
            }
            return doc
        }
    }

    /// 计算 PDF 页面在视觉呈现上的真实宽高（综合 cropBox 与 90°/270° 页面旋转）
    public static func visualPageSize(for page: PDFPage) -> CGSize {
        withPDFKitLock {
            let cropBox = page.bounds(for: .cropBox)
            let box = (cropBox.width > 0 && cropBox.height > 0) ? cropBox : page.bounds(for: .mediaBox)
            let normRot = ((page.rotation % 360) + 360) % 360
            if normRot == 90 || normRot == 270 {
                return CGSize(width: box.height, height: box.width)
            }
            return CGSize(width: box.width, height: box.height)
        }
    }

    /// 探测扫描件/图像主导 PDF 页面的真实原生 DPI（通过 CGPDFPage 对象树读取 /Resources -> /XObject -> /Image）
    /// 若页面包含明显矢量文本（非纯扫描件），返回 nil 以使用清晰矢量基准 DPI
    public static func detectSourceImageDPI(for page: PDFPage) -> CGFloat? {
        let directText = withPDFKitLock { (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        if directText.count >= 25 {
            // 包含真实矢量文本，按矢量清晰度优先
            return nil
        }
        guard let cgPage = withPDFKitLock({ page.pageRef }),
              let pageDict = cgPage.dictionary else {
            return nil
        }

        var resourcesDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(pageDict, "Resources", &resourcesDict),
              let resources = resourcesDict else {
            return nil
        }

        var xObjectDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjectDict),
              let xObjects = xObjectDict else {
            return nil
        }

        final class ImageStats {
            var maxWidth: Int = 0
            var maxHeight: Int = 0
        }
        let stats = ImageStats()
        let statsPtr = Unmanaged.passUnretained(stats).toOpaque()

        CGPDFDictionaryApplyFunction(xObjects, { _, obj, info in
            guard let info = info else { return }
            let box = Unmanaged<ImageStats>.fromOpaque(info).takeUnretainedValue()
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(obj, .stream, &stream),
                  let st = stream,
                  let dict = CGPDFStreamGetDictionary(st) else {
                return
            }
            var subtype: UnsafePointer<Int8>?
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtype),
                  let subPtr = subtype,
                  String(cString: subPtr) == "Image" else {
                return
            }
            var w: CGPDFInteger = 0
            var h: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(dict, "Width", &w)
            CGPDFDictionaryGetInteger(dict, "Height", &h)
            guard w > 0 && h > 0 else { return }
            // 使用 Double 比较像素面积，防止畸形 PDF 超大整数触发 Swift 乘法溢出崩溃
            if Double(w) * Double(h) > Double(box.maxWidth) * Double(box.maxHeight) {
                box.maxWidth = Int(w)
                box.maxHeight = Int(h)
            }
        }, statsPtr)

        guard stats.maxWidth > 0, stats.maxHeight > 0 else {
            return nil
        }

        let visual = visualPageSize(for: page)
        guard visual.width > 10, visual.height > 10 else { return nil }
        let widthInches = visual.width / 72.0
        let heightInches = visual.height / 72.0

        // 兼容扫描图像旋转前后的长短边匹配
        let imgLong = CGFloat(max(stats.maxWidth, stats.maxHeight))
        let imgShort = CGFloat(min(stats.maxWidth, stats.maxHeight))
        let pageLongIn = max(widthInches, heightInches)
        let pageShortIn = min(widthInches, heightInches)

        let dpiLong = imgLong / pageLongIn
        let dpiShort = imgShort / pageShortIn
        let estimated = (dpiLong + dpiShort) / 2.0
        // 仅当估算 DPI 处于合理扫描范围 [36, 1200] 时采纳（避免把页面里的小 Logo 图标误当整页扫描图）
        guard estimated >= 36 && estimated <= 1200 else { return nil }
        return estimated.rounded()
    }

    /// 按页面类型（扫描件 vs 矢量页）与三档画质自适应计算最合理的目标 DPI（永不虚胖放大）
    public static func adaptiveDPI(for page: PDFPage, quality: QualityPreset) -> CGFloat {
        if let sourceDPI = detectSourceImageDPI(for: page) {
            switch quality {
            case .original:
                return sourceDPI
            case .balanced:
                return min(200.0, sourceDPI)
            case .compact:
                return min(120.0, max(72.0, (sourceDPI * 0.85).rounded()))
            }
        }
        return quality.pdfRenderDPI
    }

    /// 将 PDF 某一页按指定 DPI 精确渲染为 CGImage（自动适配 cropBox 裁剪与页面旋转，无多余 Alpha 通道）
    public static func renderPageWithMetadata(_ page: PDFPage, dpi: CGFloat) throws -> (image: CGImage, effectiveDPI: CGFloat) {
        let visualSize = visualPageSize(for: page)
        guard visualSize.width > 0 && visualSize.height > 0 else {
            throw ConversionError.invalidInput("PDF 页面尺寸无效")
        }

        // 限制极端超大工程图纸的内存占用，同时严格保持宽高比并同步调整有效 DPI
        let maxSafePixelSide: CGFloat = 10000
        var effectiveDPI = dpi
        let rawMaxPx = max(visualSize.width, visualSize.height) * (dpi / 72.0)
        if rawMaxPx > maxSafePixelSide {
            effectiveDPI = dpi * (maxSafePixelSide / rawMaxPx)
        }

        let scale = effectiveDPI / 72.0
        let width = max(1, Int((visualSize.width * scale).rounded()))
        let height = max(1, Int((visualSize.height * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ConversionError.conversionFailed("无法分配 PDF 渲染画布")
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high

        // 使用统一等比缩放（page.draw 内部已自动应用 cropBox 原点归零与 page.rotation 旋转变换，受 PDFKit 锁保护）
        let uniformScale = min(CGFloat(width) / visualSize.width, CGFloat(height) / visualSize.height)
        ctx.scaleBy(x: uniformScale, y: uniformScale)
        withPDFKitLock {
            page.draw(with: .cropBox, to: ctx)
        }

        guard let image = ctx.makeImage() else {
            throw ConversionError.conversionFailed("PDF 页面渲染失败")
        }
        return (image, effectiveDPI)
    }

    /// 严格检测页面是否 100% 为纯黑白/灰度文档（仅用于 PDF 深度压缩省体积）：
    /// - 直接按原生分辨率无模糊步进扫描像素（杜绝 64×64 缩图冲淡细彩字/红章/图表线）
    /// - 只要存在极少量明显彩色像素（>= 8 个高彩点）或 > 0.1% 浅彩色底纹，立即保留全彩原图
    public static func convertToGrayscaleIfMonochrome(_ image: CGImage) -> CGImage {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return image }
        if image.colorSpace?.model == .monochrome {
            return image
        }

        // 优先零拷贝直读 8-bit RGBX/RGBA 原始像素缓冲；其他色彩格式降级为无插值模糊的 1024px sRGB 采样
        let alphaInfo = image.alphaInfo
        let byteOrder = image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
        let canDirectReadRGBX = image.bitsPerComponent == 8
            && image.bitsPerPixel == 32
            && image.colorSpace?.model == .rgb
            && byteOrder == 0
            && (alphaInfo == .noneSkipLast || alphaInfo == .premultipliedLast || alphaInfo == .last)

        let hasColor: Bool
        if canDirectReadRGBX,
           let cfData = image.dataProvider?.data,
           let ptr = CFDataGetBytePtr(cfData) {
            let bpr = image.bytesPerRow
            let totalLen = CFDataGetLength(cfData)
            let step = (w > 1600 || h > 1600) ? 2 : 1
            let sampledW = (w + step - 1) / step
            let sampledH = (h + step - 1) / step
            let sampledTotal = max(1, sampledW * sampledH)
            let maxTintedAllowed = max(16, Int(Double(sampledTotal) * 0.001))

            var vividCount = 0
            var tintedCount = 0
            var foundColor = false

            var y = 0
            while y < h && !foundColor {
                let rowStart = y * bpr
                if rowStart + w * 4 > totalLen { break }
                var x = 0
                while x < w {
                    let off = rowStart + x * 4
                    let r = Int(ptr[off])
                    let g = Int(ptr[off + 1])
                    let b = Int(ptr[off + 2])
                    let chroma = max(abs(r - g), abs(g - b), abs(r - b))
                    if chroma >= 18 {
                        vividCount += 1
                        if vividCount >= 8 {
                            foundColor = true
                            break
                        }
                    } else if chroma >= 10 {
                        tintedCount += 1
                        if tintedCount > maxTintedAllowed {
                            foundColor = true
                            break
                        }
                    }
                    x += step
                }
                y += step
            }
            hasColor = foundColor
        } else {
            let maxSide = 1024
            let scale = min(1.0, CGFloat(maxSide) / CGFloat(max(w, h)))
            let sampleW = max(1, Int((CGFloat(w) * scale).rounded()))
            let sampleH = max(1, Int((CGFloat(h) * scale).rounded()))
            guard let sCtx = CGContext(
                data: nil, width: sampleW, height: sampleH,
                bitsPerComponent: 8, bytesPerRow: sampleW * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ), let raw = sCtx.data else {
                return image
            }
            sCtx.interpolationQuality = .none
            sCtx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            let pixels = raw.assumingMemoryBound(to: UInt8.self)
            let total = sampleW * sampleH
            let maxTintedAllowed = max(16, Int(Double(total) * 0.001))
            var vividCount = 0
            var tintedCount = 0
            var foundColor = false
            for i in 0..<total {
                let off = i * 4
                let r = Int(pixels[off]), g = Int(pixels[off + 1]), b = Int(pixels[off + 2])
                let chroma = max(abs(r - g), abs(g - b), abs(r - b))
                if chroma >= 18 {
                    vividCount += 1
                    if vividCount >= 8 { foundColor = true; break }
                } else if chroma >= 10 {
                    tintedCount += 1
                    if tintedCount > maxTintedAllowed { foundColor = true; break }
                }
            }
            hasColor = foundColor
        }

        if hasColor {
            return image
        }

        guard let gCtx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return image
        }
        gCtx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return gCtx.makeImage() ?? image
    }

    /// 便捷渲染接口
    public static func renderPage(_ page: PDFPage, dpi: CGFloat) throws -> CGImage {
        try renderPageWithMetadata(page, dpi: dpi).image
    }

    /// 抽取单页文字：优先直接读取 PDF 文本层，若几乎无字且启用 OCR 则自动触发 Apple 原生 Vision OCR（支持中英文）
    public static func extractText(from page: PDFPage, enableOCR: Bool) -> (text: String, usedOCR: Bool) {
        let direct = withPDFKitLock { (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        if direct.count >= 12 || !enableOCR {
            return (direct, false)
        }
        // 疑似扫描件页面，触发原生 Vision OCR
        if let cgImage = try? renderPage(page, dpi: 200),
           let ocrText = recognizeText(in: cgImage),
           !ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (ocrText, true)
        }
        return (direct, false)
    }

    public static func recognizeText(in image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
            guard let observations = request.results as? [VNRecognizedTextObservation] else {
                return nil
            }
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
            return lines.joined(separator: "\n")
        } catch {
            return nil
        }
    }

    /// 两遍流式将多页 PDF 拼接为单张竖向长图（逐页在 autoreleasepool 中渲染绘制并立即释放，彻底杜绝百页 PDF 内存暴涨 OOM）
    public static func renderPDFToLongImageStreaming(
        doc: PDFDocument,
        quality: QualityPreset,
        cancellationToken: CancellationToken? = nil,
        progress: ProgressHandler
    ) throws -> CGImage {
        let pageCount = withPDFKitLock { doc.pageCount }
        guard pageCount > 0 else {
            throw ConversionError.invalidInput("PDF 文件页数为 0")
        }

        // 第一遍：仅统计每页视觉像素宽高（包裹 autoreleasepool 防千页 PDF 内存暴涨）
        var pageSizes: [(width: CGFloat, height: CGFloat, dpi: CGFloat)] = []
        var maxWidth: CGFloat = 1
        for idx in 0..<pageCount {
            try cancellationToken?.throwIfCancelled()
            autoreleasepool {
                guard let page = withPDFKitLock({ doc.page(at: idx) }) else { return }
                let targetDPI = adaptiveDPI(for: page, quality: quality)
                let vis = visualPageSize(for: page)
                let scale = targetDPI / 72.0
                let pw = max(1, vis.width * scale)
                let ph = max(1, vis.height * scale)
                maxWidth = max(maxWidth, pw)
                pageSizes.append((pw, ph, targetDPI))
            }
        }
        guard !pageSizes.isEmpty else {
            throw ConversionError.conversionFailed("没有可拼接的有效 PDF 页面")
        }

        var scaledHeights: [CGFloat] = []
        var totalHeight: CGFloat = 0
        for item in pageSizes {
            let h = max(1, item.height * (maxWidth / max(1, item.width)))
            scaledHeights.append(h)
            totalHeight += h
        }

        let maxCanvasSide: CGFloat = 16000
        let maxTotalPixels: CGFloat = 48_000_000
        let sideScale: CGFloat = max(maxWidth, totalHeight) > maxCanvasSide
            ? (maxCanvasSide / max(maxWidth, totalHeight))
            : 1.0
        let totalArea = max(1, maxWidth * totalHeight)
        let areaScale: CGFloat = totalArea > maxTotalPixels
            ? sqrt(maxTotalPixels / totalArea)
            : 1.0
        let globalScale = min(sideScale, areaScale)

        let finalW = max(1, Int((maxWidth * globalScale).rounded()))
        let finalH = max(1, Int((totalHeight * globalScale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: finalW,
            height: finalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ConversionError.conversionFailed("无法创建长图画布（尺寸过大）")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: finalW, height: finalH))
        ctx.interpolationQuality = .high

        // 第二遍：流式逐页渲染、绘制并立即在 autoreleasepool 内释放当前页像素
        var cursorY = CGFloat(finalH)
        var sizeCursor = 0
        for idx in 0..<pageCount {
            try cancellationToken?.throwIfCancelled()
            try autoreleasepool {
                progress(Double(idx) / Double(pageCount), "流式拼接第 \(idx + 1)/\(pageCount) 页...")
                guard let page = withPDFKitLock({ doc.page(at: idx) }), sizeCursor < pageSizes.count else { return }
                let item = pageSizes[sizeCursor]
                let drawH = scaledHeights[sizeCursor] * globalScale
                sizeCursor += 1
                cursorY -= drawH

                // 按最终实际所需 DPI 渲染，避免渲染远超目标画布的超大临时图
                let neededDPI = max(48, min(item.dpi, item.dpi * globalScale * (maxWidth / max(1, item.width))))
                let img = try renderPage(page, dpi: neededDPI)
                ctx.draw(img, in: CGRect(x: 0, y: cursorY, width: CGFloat(finalW), height: drawH))
            }
        }

        guard let result = ctx.makeImage() else {
            throw ConversionError.conversionFailed("生成 PDF 竖向长图失败")
        }
        return result
    }

    /// 将整份 PDF 导出为多张图片（自动存入目标文件夹，支持中途取消）
    public static func exportPDFToImages(
        pdfURL: URL,
        outputDirectory: URL,
        format: String,
        quality: QualityPreset,
        openedDocument: PDFDocument? = nil,
        cancellationToken: CancellationToken? = nil,
        rollbackPartialOutputsOnFailure: Bool = false,
        progress: ProgressHandler
    ) throws -> [URL] {
        let doc = try openedDocument ?? openUnlockedPDF(at: pdfURL)
        let pageCount = withPDFKitLock { doc.pageCount }
        let padWidth = max(2, String(pageCount).count)
        var outputs: [URL] = []

        do {
            for index in 0..<pageCount {
                try cancellationToken?.throwIfCancelled()
                try autoreleasepool {
                    progress(Double(index) / Double(pageCount), "渲染第 \(index + 1)/\(pageCount) 页...")
                    guard let page = withPDFKitLock({ doc.page(at: index) }) else { return }
                    let targetDPI = adaptiveDPI(for: page, quality: quality)
                    let rendered = try renderPageWithMetadata(page, dpi: targetDPI)
                    // PDF 转图片全画质档位均严格保留原始全彩，避免带红章/彩字/图表线的白底文档被误降为黑白
                    let finalImage = rendered.image
                    let pageTag = String(format: "page_%0\(padWidth)d", index + 1)
                    let dest = OutputPathResolver.uniqueFileURL(
                        in: outputDirectory,
                        baseName: pageTag,
                        extension: format
                    )
                    let staged = OutputPathResolver.stagedFileURL(for: dest)
                    do {
                        try ImagePipeline.encode(
                            image: finalImage,
                            to: staged,
                            format: format,
                            quality: quality,
                            dpi: rendered.effectiveDPI,
                            skipResize: true,
                            cancellationToken: cancellationToken
                        )
                        try cancellationToken?.throwIfCancelled()
                        try OutputPathResolver.commitStagedFile(staged, to: dest)
                        outputs.append(dest)
                    } catch {
                        OutputPathResolver.rollbackFailedOutput(stagedURL: staged, finalURL: dest)
                        throw error
                    }
                }
            }
            guard !outputs.isEmpty else {
                throw ConversionError.conversionFailed("未能导出任何有效 PDF 页面")
            }
        } catch {
            if rollbackPartialOutputsOnFailure {
                for partialURL in outputs {
                    try? FileManager.default.removeItem(at: partialURL)
                }
            }
            throw error
        }
        progress(1.0, "渲染完成")
        return outputs
    }
}

/// 独立 PDF 转换模块（PDF 转图片/长图、PDF 压缩、多 PDF 合并、PDF 提取纯文本/Markdown）
public final class PDFConverter: FileConverter {
    public let converterID = "pdf"

    public init() {}

    public func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] {
        switch kind {
        case .singlePDF:
            return [
                ConversionNode(
                    id: "pdf.toImage",
                    title: L10n.t("转图片", "Images"),
                    sfSymbol: "photo.stack",
                    children: [
                        ConversionNode(
                            id: "pdf.toImage.png",
                            title: "PNG",
                            children: ConversionNode.qualityChildren(
                                prefixID: "pdf.toImage.png",
                                converterID: converterID,
                                operationID: "toImages",
                                targetFormat: "png",
                                titlePrefix: L10n.t("PDF 转 PNG", "PDF to PNG")
                            )
                        ),
                        ConversionNode(
                            id: "pdf.toImage.jpg",
                            title: "JPG",
                            children: ConversionNode.qualityChildren(
                                prefixID: "pdf.toImage.jpg",
                                converterID: converterID,
                                operationID: "toImages",
                                targetFormat: "jpg",
                                titlePrefix: L10n.t("PDF 转 JPG", "PDF to JPG")
                            )
                        ),
                        ImagePipeline.isWebPEncodingSupported
                            ? ConversionNode(
                                id: "pdf.toImage.webp",
                                title: "WebP",
                                children: ConversionNode.qualityChildren(
                                    prefixID: "pdf.toImage.webp",
                                    converterID: converterID,
                                    operationID: "toImages",
                                    targetFormat: "webp",
                                    titlePrefix: L10n.t("PDF 转 WebP", "PDF to WebP")
                                )
                            )
                            : ConversionNode(
                                id: "pdf.toImage.tiff",
                                title: "TIFF",
                                children: ConversionNode.qualityChildren(
                                    prefixID: "pdf.toImage.tiff",
                                    converterID: converterID,
                                    operationID: "toImages",
                                    targetFormat: "tiff",
                                    titlePrefix: L10n.t("PDF 转 TIFF", "PDF to TIFF")
                                )
                            ),
                        ConversionNode(
                            id: "pdf.toImage.bmp",
                            title: "BMP",
                            subtitle: L10n.t("无损直出", "Lossless"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "toImages",
                                targetFormat: "bmp",
                                quality: .original,
                                displayTitle: L10n.t("PDF 转 BMP", "PDF to BMP")
                            )
                        ),
                        ConversionNode(
                            id: "pdf.toImage.long",
                            title: L10n.t("长图", "Long"),
                            subtitle: L10n.t("单张拼接", "Stitched"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "pdf.toImage.long",
                                converterID: converterID,
                                operationID: "toLongImage",
                                targetFormat: "jpg",
                                titlePrefix: L10n.t("PDF 拼成长图", "PDF to Long Image")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "pdf.compress",
                    title: L10n.t("压缩 PDF", "Compress"),
                    sfSymbol: "arrow.down.right.and.arrow.up.left",
                    children: [
                        ConversionNode(
                            id: "pdf.compress.balanced",
                            title: L10n.t("均衡", "Balanced"),
                            subtitle: L10n.t("清晰省空间", "Clear & Small"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "compress",
                                targetFormat: "pdf",
                                quality: .balanced,
                                displayTitle: L10n.t("压缩 PDF · 均衡", "Compress PDF · Balanced")
                            )
                        ),
                        ConversionNode(
                            id: "pdf.compress.compact",
                            title: L10n.t("轻巧", "Compact"),
                            subtitle: L10n.t("最小体积", "Smallest"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "compress",
                                targetFormat: "pdf",
                                quality: .compact,
                                displayTitle: L10n.t("压缩 PDF · 轻巧", "Compress PDF · Compact")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "pdf.extractText",
                    title: L10n.t("提取文本", "Extract"),
                    sfSymbol: "doc.plaintext",
                    children: [
                        ConversionNode(
                            id: "pdf.extractText.md",
                            title: "Markdown",
                            subtitle: L10n.t("支持 OCR", "With OCR"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "toText",
                                targetFormat: "md",
                                displayTitle: L10n.t("PDF 提取为 Markdown", "Extract PDF to Markdown")
                            )
                        ),
                        ConversionNode(
                            id: "pdf.extractText.txt",
                            title: "TXT",
                            subtitle: L10n.t("纯文本直出", "Plain Text"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "toText",
                                targetFormat: "txt",
                                displayTitle: L10n.t("PDF 提取为 TXT", "Extract PDF to TXT")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "pdf.removeWatermark",
                    title: L10n.t("去水印", "Clean"),
                    subtitle: L10n.t("矢量/图像", "Smart"),
                    sfSymbol: "wand.and.stars",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "removeWatermark",
                        targetFormat: "pdf",
                        displayTitle: L10n.t("PDF 智能去水印", "Remove PDF Watermark")
                    )
                )
            ]

        case .multiplePDFs:
            return [
                ConversionNode(
                    id: "multiPDF.merge",
                    title: L10n.t("合并 PDF", "Merge PDF"),
                    subtitle: L10n.t("合为一份", "Combine"),
                    sfSymbol: "doc.on.doc.fill",
                    action: ConversionAction(
                        converterID: converterID,
                        operationID: "mergePDFs",
                        targetFormat: "pdf",
                        displayTitle: L10n.t("合并多份 PDF", "Merge PDFs")
                    )
                )
            ]

        default:
            return []
        }
    }

    public func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
        guard !request.inputURLs.isEmpty else {
            throw ConversionError.invalidInput("未选择 PDF 文件")
        }
        let quality = request.action.quality ?? .balanced

        switch request.action.operationID {
        case "toImages":
            let src = request.inputURLs[0]
            let doc = try PDFUtilities.openUnlockedPDF(at: src)
            let createdSubfolder = request.settings.createSubfolderForMultiOutput
            let outDir = try OutputPathResolver.multiFileOutputDirectory(
                for: src,
                formatTag: request.action.targetFormat,
                createSubfolder: createdSubfolder
            )
            do {
                let outputs = try PDFUtilities.exportPDFToImages(
                    pdfURL: src,
                    outputDirectory: outDir,
                    format: request.action.targetFormat,
                    quality: quality,
                    openedDocument: doc,
                    cancellationToken: request.cancellationToken,
                    rollbackPartialOutputsOnFailure: !createdSubfolder,
                    progress: progress
                )
                if createdSubfolder {
                    OutputPathResolver.confirmOutputDirectory(outDir)
                }
                return ConversionResult(
                    outputURLs: outputs,
                    primaryRevealURL: outDir,
                    engineUsed: "macOS 原生 PDFKit + ImageIO",
                    summary: "已导出 \(outputs.count) 页图片至 \(outDir.lastPathComponent)/"
                )
            } catch {
                if createdSubfolder {
                    OutputPathResolver.rollbackFailedOutput(createdDirectory: outDir)
                }
                throw error
            }

        case "toLongImage":
            let src = request.inputURLs[0]
            let doc = try PDFUtilities.openUnlockedPDF(at: src)
            let stitched = try PDFUtilities.renderPDFToLongImageStreaming(
                doc: doc,
                quality: quality,
                cancellationToken: request.cancellationToken
            ) { p, msg in
                progress(p * 0.85, msg)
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
                progress(0.92, "编码输出长图...")
                try ImagePipeline.encode(
                    image: stitched,
                    to: stagedURL,
                    format: ext,
                    quality: quality,
                    dpi: quality.pdfRenderDPI,
                    skipResize: true,
                    cancellationToken: request.cancellationToken
                )
                try request.cancellationToken.throwIfCancelled()
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }
            progress(1.0, "完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 PDFKit 流式拼接",
                summary: "已生成长图 \(outURL.lastPathComponent)"
            )

        case "compress":
            let src = request.inputURLs[0]
            let doc = try PDFUtilities.openUnlockedPDF(at: src)
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                suffix: "压缩_\(quality.filenameTag)",
                extension: "pdf"
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            let stats = try compressPDF(
                sourceURL: src,
                doc: doc,
                to: outURL,
                quality: quality,
                cancellationToken: request.cancellationToken,
                progress: progress
            )
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: stats.engine,
                summary: stats.summary
            )

        case "toText":
            let src = request.inputURLs[0]
            let doc = try PDFUtilities.openUnlockedPDF(at: src)
            let isMD = request.action.targetFormat.lowercased() == "md"
            var chunks: [String] = []
            var ocrCount = 0
            var extractedPages = 0

            if isMD {
                chunks.append("# \(src.deletingPathExtension().lastPathComponent)\n")
            }

            let totalPages = PDFUtilities.withPDFKitLock { doc.pageCount }
            for idx in 0..<totalPages {
                try request.cancellationToken.throwIfCancelled()
                autoreleasepool {
                    progress(Double(idx) / Double(totalPages), "抽取第 \(idx + 1)/\(totalPages) 页文字...")
                    guard let page = PDFUtilities.withPDFKitLock({ doc.page(at: idx) }) else { return }
                    let (text, usedOCR) = PDFUtilities.extractText(
                        from: page,
                        enableOCR: request.settings.enableOCRForScannedPDF
                    )
                    if usedOCR { ocrCount += 1 }
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        extractedPages += 1
                        if isMD && totalPages > 1 {
                            chunks.append("## 第 \(idx + 1) 页\n\n\(text)")
                        } else {
                            chunks.append(text)
                        }
                    }
                }
            }

            try request.cancellationToken.throwIfCancelled()
            guard extractedPages > 0 else {
                let hint = request.settings.enableOCRForScannedPDF
                    ? "未能在该 PDF 中提取到有效文字（可能为空白页或无法识别的扫描件）"
                    : "未检测到 PDF 文本层（疑似扫描件），建议在设置中开启「扫描件自动 OCR」后重试"
                throw ConversionError.invalidInput(hint)
            }
            let content = chunks.joined(separator: "\n\n")
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                extension: request.action.targetFormat
            )
            defer { OutputPathResolver.releaseReservation(for: outURL) }
            try content.write(to: outURL, atomically: true, encoding: .utf8)
            progress(1.0, "文本提取完成")
            let engine = ocrCount > 0 ? "PDFKit + Apple Vision OCR (\(ocrCount)页)" : "macOS 原生 PDFKit"
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: engine,
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "mergePDFs":
            let sortedURLs = request.inputURLs.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            let merged = PDFUtilities.withPDFKitLock { PDFDocument() }
            var insertIndex = 0
            for (idx, url) in sortedURLs.enumerated() {
                try request.cancellationToken.throwIfCancelled()
                progress(Double(idx) / Double(sortedURLs.count), "合并第 \(idx + 1)/\(sortedURLs.count) 份 PDF...")
                let doc = try PDFUtilities.openUnlockedPDF(at: url)
                try PDFUtilities.withPDFKitLock {
                    for p in 0..<doc.pageCount {
                        try request.cancellationToken.throwIfCancelled()
                        if let page = doc.page(at: p) {
                            merged.insert(page, at: insertIndex)
                            insertIndex += 1
                        }
                    }
                }
            }
            guard insertIndex > 0 else {
                throw ConversionError.conversionFailed("没有可合并的有效 PDF 页面")
            }
            let first = sortedURLs[0]
            let outURL = OutputPathResolver.uniqueFileURL(
                in: first.deletingLastPathComponent(),
                baseName: "\(first.deletingPathExtension().lastPathComponent)_合并",
                extension: "pdf"
            )
            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                try request.cancellationToken.throwIfCancelled()
                let wrote = PDFUtilities.withPDFKitLock { merged.write(to: stagedURL) }
                guard wrote else {
                    throw ConversionError.conversionFailed("写入合并 PDF 失败")
                }
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }
            progress(1.0, "合并完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 PDFKit",
                summary: "已合并 \(sortedURLs.count) 份文档（共 \(insertIndex) 页）"
            )

        case "removeWatermark":
            let src = request.inputURLs[0]
            _ = try PDFUtilities.openUnlockedPDF(at: src)
            let outURL = OutputPathResolver.uniqueFileURL(
                in: src.deletingLastPathComponent(),
                baseName: src.deletingPathExtension().lastPathComponent,
                suffix: "无水印",
                extension: "pdf"
            )
            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                progress(0.20, L10n.t("扫描 PDF 注释、矢量内容流与内嵌图像水印...", "Scanning PDF annotations, vector streams & embedded images..."))
                let cleanRes = PDFWatermarkCleaner.prepareCleanPDF(
                    sourceURL: src,
                    destinationURL: stagedURL,
                    enableRasterImageCleaning: true,
                    cancellationToken: request.cancellationToken
                )
                try request.cancellationToken.throwIfCancelled()
                progress(0.90, L10n.t("原子保存输出文件...", "Saving cleaned PDF..."))
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
                progress(1.0, L10n.t("完成", "Done"))
                let vectorRemoved = cleanRes.removedAnnotations + cleanRes.removedStreamBlocks
                let imageRemoved = cleanRes.removedRasterImages
                let summaryText: String
                if vectorRemoved > 0 && imageRemoved > 0 {
                    summaryText = L10n.t(
                        "已清除 \(vectorRemoved) 处矢量水印与 \(imageRemoved) 张图像浅色水印，保存至 \(outURL.lastPathComponent)",
                        "Removed \(vectorRemoved) vector watermark(s) and cleaned \(imageRemoved) embedded image(s): \(outURL.lastPathComponent)"
                    )
                } else if vectorRemoved > 0 {
                    summaryText = L10n.t(
                        "已无损清除 \(vectorRemoved) 处矢量/注释水印，保存至 \(outURL.lastPathComponent)",
                        "Losslessly removed \(vectorRemoved) vector/annotation watermark(s): \(outURL.lastPathComponent)"
                    )
                } else if imageRemoved > 0 {
                    summaryText = L10n.t(
                        "已智能清除 \(imageRemoved) 张内嵌图像中的浅色水印（保留表格线与底色），保存至 \(outURL.lastPathComponent)",
                        "Cleaned light watermarks from \(imageRemoved) embedded image(s) while preserving tables & text: \(outURL.lastPathComponent)"
                    )
                } else {
                    summaryText = L10n.t(
                        "未检测到可剥离的矢量或浅色图像水印，已保存副本 \(outURL.lastPathComponent)",
                        "No removable vector or light image watermark detected; saved copy \(outURL.lastPathComponent)"
                    )
                }
                return ConversionResult(
                    outputURLs: [outURL],
                    primaryRevealURL: outURL,
                    engineUsed: imageRemoved > 0 && vectorRemoved == 0
                        ? L10n.t("HaloConvert 智能去水印", "HaloConvert Smart Watermark Cleaner")
                        : L10n.t("HaloConvert 矢量+智能去水印", "HaloConvert Hybrid Watermark Cleaner"),
                    summary: summaryText
                )
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }

        default:
            throw ConversionError.unsupportedAction(request.action.operationID)
        }
    }

    private func compressPDF(
        sourceURL: URL,
        doc: PDFDocument,
        to destinationURL: URL,
        quality: QualityPreset,
        cancellationToken: CancellationToken,
        progress: ProgressHandler
    ) throws -> (engine: String, summary: String) {
        try cancellationToken.throwIfCancelled()
        let fm = FileManager.default
        let origBytes = fileSizeBytes(url: sourceURL)
        let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloPDFComp_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
        defer { try? fm.removeItem(at: tempDir) }

        let expectedPageCount = PDFUtilities.withPDFKitLock { doc.pageCount }
        func validatedBytes(at url: URL) -> Int64 {
            let sz = fileSizeBytes(url: url)
            guard sz > 100 else { return Int64.max }
            let ok = PDFUtilities.withPDFKitLock {
                PDFDocument(url: url)?.pageCount == expectedPageCount
            }
            return ok ? sz : Int64.max
        }

        // 通道 1：使用 macOS 原生 QuartzFilter 仅压缩内嵌图片（100% 保留矢量文字、书签、可复制性）
        progress(0.15, "通道 1：原生 QuartzFilter 保留矢量文本压缩...")
        let qfURL = tempDir.appendingPathComponent("qf.pdf")
        let qfSuccess = runQuartzFilterCompression(doc: doc, to: qfURL, quality: quality)
        try cancellationToken.throwIfCancelled()
        let qfBytes = qfSuccess ? validatedBytes(at: qfURL) : Int64.max

        // 目标瘦身阈值：若 QuartzFilter 已压至原体积 75%（均衡）或 55%（轻巧）以下，直接采用（画质与可编辑性最佳）
        let goodEnoughRatio: Double = (quality == .compact) ? 0.55 : 0.75
        if origBytes > 0, qfBytes < Int64(Double(origBytes) * goodEnoughRatio) {
            try OutputPathResolver.commitStagedFile(qfURL, to: destinationURL)
            progress(1.0, "压缩完成")
            return (
                "macOS 原生 QuartzFilter（保留矢量文字）",
                formatCompressionSummary(origBytes: origBytes, newBytes: qfBytes, filename: destinationURL.lastPathComponent)
            )
        }

        // 通道 2：自适应 DCTDecode JPEG 字节流直通重采样（自动检测灰度页、绝不重新解压为 Flate 膨胀）
        progress(0.35, "通道 2：深度重采样压缩...")
        let avgBytesPerPage = origBytes / Int64(max(1, expectedPageCount))
        let targetDPI: CGFloat
        let jpegQ: CGFloat
        if quality == .compact {
            targetDPI = avgBytesPerPage < 120_000 ? 84 : 96
            jpegQ = 0.38
        } else {
            if avgBytesPerPage < 140_000 {
                targetDPI = 108
                jpegQ = 0.48
            } else {
                targetDPI = 132
                jpegQ = 0.56
            }
        }

        let dctURL = tempDir.appendingPathComponent("dct.pdf")
        try runDCTResampleCompression(doc: doc, to: dctURL, dpi: targetDPI, jpegQuality: jpegQ, cancellationToken: cancellationToken) { p, msg in
            progress(0.35 + p * 0.55, msg)
        }
        let dctBytes = validatedBytes(at: dctURL)

        var bestURL = (qfBytes <= dctBytes) ? qfURL : dctURL
        var bestBytes = min(qfBytes, dctBytes)
        var bestEngine = (qfBytes <= dctBytes)
            ? "macOS 原生 QuartzFilter（保留矢量文字）"
            : "macOS 原生 DCTDecode 自适应重采样"

        if origBytes > 0 && bestBytes >= origBytes {
            try cancellationToken.throwIfCancelled()
            progress(0.92, "尝试更高压缩比...")
            let retryURL = tempDir.appendingPathComponent("dct_retry.pdf")
            try runDCTResampleCompression(doc: doc, to: retryURL, dpi: 84, jpegQuality: 0.34, cancellationToken: cancellationToken) { _, _ in }
            let retryBytes = validatedBytes(at: retryURL)
            if retryBytes < bestBytes {
                bestURL = retryURL
                bestBytes = retryBytes
                bestEngine = "macOS 原生 DCTDecode 深度压缩"
            }
        }

        guard bestBytes < Int64.max else {
            throw ConversionError.conversionFailed("压缩生成的 PDF 未通过完整性校验（页数或字节数异常），已中止交付")
        }

        if origBytes > 0 && bestBytes >= origBytes {
            throw ConversionError.conversionFailed(
                "该 PDF 已经高度紧凑（\(FileClassifier.formatByteCount(origBytes))），无需继续压缩（重编码反而变大）"
            )
        }

        try OutputPathResolver.commitStagedFile(bestURL, to: destinationURL)
        progress(1.0, "压缩完成")
        return (
            bestEngine,
            formatCompressionSummary(origBytes: origBytes, newBytes: bestBytes, filename: destinationURL.lastPathComponent)
        )
    }

    private func runQuartzFilterCompression(doc: PDFDocument, to url: URL, quality: QualityPreset) -> Bool {
        let jpegQ: Double = (quality == .compact) ? 0.34 : 0.55
        let dpi: Int = (quality == .compact) ? 96 : 144
        let maxPx: Int = (quality == .compact) ? 1024 : 1600

        let props: [String: Any] = [
            "Domains": [
                "Applications": true,
                "Printing": true
            ],
            "FilterData": [
                "ColorSettings": [
                    "ImageSettings": [
                        "Compression Quality": jpegQ,
                        "ImageCompression": "ImageJPEG",
                        "ImageScaleSettings": [
                            "ImageResolution": dpi,
                            "ImageScaleFactor": 0.0,
                            "ImageScaleInterpolate": true,
                            "ImageSizeMax": maxPx,
                            "ImageSizeMin": 1
                        ]
                    ]
                ]
            ],
            "FilterType": 1,
            "Name": "HaloConvert_\(quality.rawValue)"
        ]
        guard let filter = QuartzFilter(properties: props) else { return false }
        let opts: [PDFDocumentWriteOption: Any] = [
            PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter
        ]
        return PDFUtilities.withPDFKitLock {
            doc.write(to: url, withOptions: opts) && FileManager.default.fileExists(atPath: url.path)
        }
    }

    private func runDCTResampleCompression(
        doc: PDFDocument,
        to destinationURL: URL,
        dpi: CGFloat,
        jpegQuality: CGFloat,
        cancellationToken: CancellationToken,
        progress: ProgressHandler
    ) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(url: destinationURL as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw ConversionError.conversionFailed("无法创建压缩输出 PDF")
        }

        let totalPages = PDFUtilities.withPDFKitLock { doc.pageCount }
        var writtenPages = 0
        for idx in 0..<totalPages {
            try cancellationToken.throwIfCancelled()
            try autoreleasepool {
                progress(Double(idx) / Double(totalPages), "深度压缩第 \(idx + 1)/\(totalPages) 页...")
                guard let page = PDFUtilities.withPDFKitLock({ doc.page(at: idx) }) else {
                    throw ConversionError.conversionFailed("压缩过程中无法读取第 \(idx + 1) 页")
                }
                let visualSize = PDFUtilities.visualPageSize(for: page)
                var pageBounds = CGRect(origin: .zero, size: visualSize)
                let rendered = try PDFUtilities.renderPage(page, dpi: dpi)
                let prepared = PDFUtilities.convertToGrayscaleIfMonochrome(ImagePipeline.flattenedOnWhite(rendered))

                let jpegData = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(jpegData as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
                    throw ConversionError.conversionFailed("第 \(idx + 1) 页初始化 JPEG 编码器失败")
                }
                let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: jpegQuality]
                CGImageDestinationAddImage(dest, prepared, opts as CFDictionary)
                guard CGImageDestinationFinalize(dest),
                      jpegData.length > 0,
                      let provider = CGDataProvider(data: jpegData as CFData),
                      let jpegStreamImage = CGImage(
                        jpegDataProviderSource: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                      ) else {
                    throw ConversionError.conversionFailed("第 \(idx + 1) 页 JPEG 压缩编码失败")
                }

                let info: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &pageBounds, count: MemoryLayout<CGRect>.size)]
                ctx.beginPDFPage(info as CFDictionary)
                ctx.draw(jpegStreamImage, in: pageBounds)
                ctx.endPDFPage()
                writtenPages += 1
            }
        }
        ctx.closePDF()
        guard writtenPages == totalPages else {
            throw ConversionError.conversionFailed("压缩后页数不完整（期望 \(totalPages) 页，实际 \(writtenPages) 页）")
        }
    }

    private func fileSizeBytes(url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.int64Value
    }

    private func formatCompressionSummary(origBytes: Int64, newBytes: Int64, filename: String) -> String {
        let pct = origBytes > 0 ? Int(((Double(origBytes - newBytes) / Double(origBytes)) * 100.0).rounded()) : 0
        return "\(FileClassifier.formatByteCount(origBytes)) → \(FileClassifier.formatByteCount(newBytes)) (-\(pct)%) · \(filename)"
    }
}
