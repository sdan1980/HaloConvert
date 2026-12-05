import Foundation
import AppKit
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import HaloCore

/// 独立图片处理与编码工具（可被其他模块安全复用）
public enum ImagePipeline {
    public static func loadCGImage(from url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ConversionError.invalidInput("无法读取图片：\(url.lastPathComponent)")
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceCreateThumbnailFromImageAlways: false
        ]
        // 处理 EXIF 方向，确保旋转后的照片不歪倒
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let orientationRaw = properties[kCGImagePropertyOrientation] as? UInt32,
           orientationRaw != 1,
           let baseImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) {
            return applyOrientation(baseImage, orientation: orientationRaw) ?? baseImage
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            throw ConversionError.conversionFailed("无法解码图片：\(url.lastPathComponent)")
        }
        return image
    }

    private static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])

    private static func applyOrientation(_ image: CGImage, orientation: UInt32) -> CGImage? {
        let ciImage = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
        return sharedCIContext.createCGImage(ciImage, from: ciImage.extent)
    }

    /// 仅读取图片元数据宽高（自动考虑 EXIF 旋转，不解码整张位图像素，供流式长图拼接计算画布尺寸）
    public static func readOrientedPixelSize(from url: URL) throws -> CGSize {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0 && h > 0 else {
            let img = try loadCGImage(from: url)
            return CGSize(width: CGFloat(img.width), height: CGFloat(img.height))
        }
        let orientation = (props[kCGImagePropertyOrientation] as? UInt32) ?? 1
        // EXIF 方向 5/6/7/8 表示 90°/270° 旋转，宽高需对调
        if orientation >= 5 && orientation <= 8 {
            return CGSize(width: h, height: w)
        }
        return CGSize(width: w, height: h)
    }

    /// 按质量预设的最大边长限制等比缩放（不放大原图；统一使用标准 sRGB 避免灰度/CMYK 静默失败）
    public static func resizedImage(_ image: CGImage, maxDimension: CGFloat?) -> CGImage {
        guard let limit = maxDimension else { return image }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let maxSide = max(width, height)
        guard maxSide > limit else { return image }

        let scale = limit / maxSide
        let newW = max(1, Int((width * scale).rounded()))
        let newH = max(1, Int((height * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    /// 去除透明通道并铺白底（用于 JPG / BMP 等不支持 Alpha 的格式）
    public static func flattenedOnWhite(_ image: CGImage) -> CGImage {
        let alpha = image.alphaInfo
        let hasAlpha = (alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast)
        guard hasAlpha else { return image }

        let w = image.width
        let h = image.height
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// 探测当前环境是否支持 WebP 编码（系统原生 ImageIO 或本机 cwebp）
    public static var cwebpExecutablePath: String? {
        let candidates = ["/opt/homebrew/bin/cwebp", "/usr/local/bin/cwebp", "/usr/bin/cwebp"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static var isWebPEncodingSupported: Bool {
        let nativeTypes = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        if nativeTypes.contains("org.webmproject.webp") { return true }
        return cwebpExecutablePath != nil
    }

    /// 统一导出图片为目标格式（PNG / JPG / WebP / HEIC / BMP / TIFF / ICO）
    /// - Parameters:
    ///   - dpi: 可选物理分辨率元数据（PDF 导出时写入，确保在预览/打印中物理尺寸与原 PDF 完全一致）
    ///   - skipResize: 为 true 时保留调用方已精确渲染的像素尺寸，不再做二次缩放
    public static func encode(
        image rawImage: CGImage,
        to destinationURL: URL,
        format: String,
        quality: QualityPreset,
        dpi: CGFloat? = nil,
        skipResize: Bool = false,
        cancellationToken: CancellationToken? = nil
    ) throws {
        try cancellationToken?.throwIfCancelled()
        let fmt = format.lowercased()
        let scaled = skipResize ? rawImage : resizedImage(rawImage, maxDimension: quality.maxImagePixelDimension)

        if fmt == "ico" {
            try writeICO(image: scaled, to: destinationURL)
            return
        }

        if fmt == "webp" {
            let nativeTypes = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
            if !nativeTypes.contains("org.webmproject.webp") {
                if let cwebp = cwebpExecutablePath {
                    try encodeWebPViaCLI(
                        image: scaled,
                        cwebpPath: cwebp,
                        to: destinationURL,
                        quality: quality,
                        cancellationToken: cancellationToken
                    )
                    return
                }
                throw ConversionError.engineUnavailable("当前 macOS 未内置 WebP 编码器，可通过 `brew install webp` 开启 WebP 导出（读取 .webp 转 JPG/PNG 已原生支持）")
            }
        }

        let finalImage: CGImage
        let utiString: CFString
        var properties: [CFString: Any] = [:]
        if let dpiValue = dpi, dpiValue > 0 {
            properties[kCGImagePropertyDPIWidth] = dpiValue
            properties[kCGImagePropertyDPIHeight] = dpiValue
        }

        switch fmt {
        case "jpg", "jpeg":
            finalImage = flattenedOnWhite(scaled)
            utiString = "public.jpeg" as CFString
            properties[kCGImageDestinationLossyCompressionQuality] = quality.imageCompressionQuality
        case "png":
            finalImage = scaled
            utiString = "public.png" as CFString
        case "webp":
            finalImage = scaled
            utiString = "org.webmproject.webp" as CFString
            properties[kCGImageDestinationLossyCompressionQuality] = quality.imageCompressionQuality
        case "heic":
            finalImage = scaled
            utiString = "public.heic" as CFString
            properties[kCGImageDestinationLossyCompressionQuality] = quality.imageCompressionQuality
        case "bmp":
            finalImage = flattenedOnWhite(scaled)
            utiString = "com.microsoft.bmp" as CFString
        case "tiff", "tif":
            finalImage = scaled
            utiString = "public.tiff" as CFString
        default:
            throw ConversionError.unsupportedAction("不支持的图片目标格式：\(format)")
        }

        if let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, utiString, 1, nil) {
            CGImageDestinationAddImage(destination, finalImage, properties as CFDictionary)
            if CGImageDestinationFinalize(destination) {
                return
            }
        }

        // HEIC 硬件编码受限时，自动尝试 CoreImage 软件渲染兜底（强制转换为支持输出的 RGB 色彩空间，兼容 CMYK/灰度/索引图）
        if fmt == "heic" {
            let ciContext = CIContext(options: [.useSoftwareRenderer: true])
            let ciImage = CIImage(cgImage: finalImage)
            let colorSpace: CGColorSpace
            if let cs = finalImage.colorSpace, cs.model == .rgb, cs.supportsOutput {
                colorSpace = cs
            } else {
                colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            }
            let opts: [CIImageRepresentationOption: Any] = [
                kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality.imageCompressionQuality
            ]
            if (try? ciContext.writeHEIFRepresentation(of: ciImage, to: destinationURL, format: .RGBA8, colorSpace: colorSpace, options: opts)) != nil {
                return
            }
        }

        throw ConversionError.conversionFailed("写入 \(destinationURL.lastPathComponent) 失败（系统编码器拒绝）")
    }

    private static func encodeWebPViaCLI(
        image: CGImage,
        cwebpPath: String,
        to destinationURL: URL,
        quality: QualityPreset,
        cancellationToken: CancellationToken? = nil
    ) throws {
        try cancellationToken?.throwIfCancelled()
        let tempPNG = FileManager.default.temporaryDirectory.appendingPathComponent("HaloWebP_\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }
        try encode(image: image, to: tempPNG, format: "png", quality: .original, skipResize: true, cancellationToken: cancellationToken)

        let q = Int((quality.imageCompressionQuality * 100).rounded())
        let res = try SafeProcessRunner.run(
            executablePath: cwebpPath,
            arguments: ["-quiet", "-q", "\(q)", tempPNG.path, "-o", destinationURL.path],
            timeoutSeconds: 20,
            cancellationToken: cancellationToken
        )
        guard res.exitCode == 0, FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw ConversionError.conversionFailed("cwebp 编码失败")
        }
    }

    /// 纯 Swift 原生 ICO 编码器（内嵌 256px PNG，现代 Windows / macOS / 浏览器 100% 兼容）
    private static func writeICO(image: CGImage, to url: URL) throws {
        let iconImage = resizedImage(image, maxDimension: 256)
        let pngData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(pngData as CFMutableData, "public.png" as CFString, 1, nil) else {
            throw ConversionError.conversionFailed("无法生成 ICO 内嵌 PNG 数据")
        }
        CGImageDestinationAddImage(dest, iconImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ConversionError.conversionFailed("无法完成 ICO PNG 编码")
        }

        var data = Data()
        // ICONDIR Header (6 bytes): reserved=0, type=1 (ICO), count=1
        data.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01, 0x00])
        // ICONDIRENTRY (16 bytes)
        let wByte: UInt8 = iconImage.width >= 256 ? 0 : UInt8(iconImage.width)
        let hByte: UInt8 = iconImage.height >= 256 ? 0 : UInt8(iconImage.height)
        data.append(wByte)
        data.append(hByte)
        data.append(0) // color palette
        data.append(0) // reserved
        data.append(contentsOf: [0x01, 0x00]) // color planes
        data.append(contentsOf: [0x20, 0x00]) // 32 bpp
        var byteSize = UInt32(pngData.length).littleEndian
        data.append(Data(bytes: &byteSize, count: 4))
        var offset = UInt32(22).littleEndian // 6 + 16
        data.append(Data(bytes: &offset, count: 4))
        data.append(pngData as Data)

        try data.write(to: url, options: .atomic)
    }

    /// 拼接多张图片为竖向或横向长图
    public static func stitch(images: [CGImage], vertical: Bool) throws -> CGImage {
        guard !images.isEmpty else {
            throw ConversionError.invalidInput("没有可拼接的图片")
        }
        let targetWidth: Int
        let targetHeight: Int
        var drawRects: [(CGImage, CGRect)] = []

        if vertical {
            let maxW = images.map { $0.width }.max() ?? 1
            var totalH = 0
            var scaledHeights: [Int] = []
            for img in images {
                let h = max(1, Int((Double(img.height) * Double(maxW) / Double(max(1, img.width))).rounded()))
                scaledHeights.append(h)
                totalH += h
            }
            targetWidth = maxW
            targetHeight = totalH

            // CGContext 坐标系原点在左下角，第一张图放在最顶部
            var cursorY = totalH
            for (img, h) in zip(images, scaledHeights) {
                cursorY -= h
                drawRects.append((img, CGRect(x: 0, y: cursorY, width: maxW, height: h)))
            }
        } else {
            let maxH = images.map { $0.height }.max() ?? 1
            var totalW = 0
            var cursorX = 0
            for img in images {
                let w = max(1, Int((Double(img.width) * Double(maxH) / Double(max(1, img.height))).rounded()))
                drawRects.append((img, CGRect(x: cursorX, y: 0, width: w, height: maxH)))
                cursorX += w
                totalW += w
            }
            targetWidth = totalW
            targetHeight = maxH
        }

        // 防止极端超大画布撑爆内存，限制总像素边长
        let maxCanvasSide = 16000
        let scale: CGFloat
        if max(targetWidth, targetHeight) > maxCanvasSide {
            scale = CGFloat(maxCanvasSide) / CGFloat(max(targetWidth, targetHeight))
        } else {
            scale = 1.0
        }

        let finalW = max(1, Int((CGFloat(targetWidth) * scale).rounded()))
        let finalH = max(1, Int((CGFloat(targetHeight) * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: finalW,
            height: finalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ConversionError.conversionFailed("无法创建长图拼接画布（尺寸过大）")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: finalW, height: finalH))
        ctx.interpolationQuality = .high

        for (img, rect) in drawRects {
            let scaledRect = CGRect(
                x: rect.origin.x * scale,
                y: rect.origin.y * scale,
                width: rect.width * scale,
                height: rect.height * scale
            )
            ctx.draw(img, in: scaledRect)
        }

        guard let result = ctx.makeImage() else {
            throw ConversionError.conversionFailed("生成拼接长图失败")
        }
        return result
    }

    /// 两遍流式拼接多张图片为竖向或横向长图（第一遍仅读尺寸元数据，第二遍逐张在 autoreleasepool 中解码绘制后立即释放，彻底杜绝数十张大图 OOM）
    public static func stitchStreaming(
        urls: [URL],
        vertical: Bool,
        cancellationToken: CancellationToken? = nil,
        progress: ProgressHandler
    ) throws -> CGImage {
        guard !urls.isEmpty else {
            throw ConversionError.invalidInput("没有可拼接的图片")
        }

        // 第一遍：读取每张图片的旋转后尺寸（零全量像素解码）
        var sizes: [CGSize] = []
        for (idx, url) in urls.enumerated() {
            try cancellationToken?.throwIfCancelled()
            progress(Double(idx) / Double(urls.count) * 0.15, "读取第 \(idx + 1)/\(urls.count) 张图片尺寸...")
            sizes.append(try readOrientedPixelSize(from: url))
        }

        let targetWidth: CGFloat
        let targetHeight: CGFloat
        var rects: [CGRect] = []

        if vertical {
            let maxW = sizes.map { $0.width }.max() ?? 1
            var totalH: CGFloat = 0
            var scaledHeights: [CGFloat] = []
            for sz in sizes {
                let h = max(1, sz.height * (maxW / max(1, sz.width)))
                scaledHeights.append(h)
                totalH += h
            }
            targetWidth = maxW
            targetHeight = totalH

            var cursorY = totalH
            for h in scaledHeights {
                cursorY -= h
                rects.append(CGRect(x: 0, y: cursorY, width: maxW, height: h))
            }
        } else {
            let maxH = sizes.map { $0.height }.max() ?? 1
            var totalW: CGFloat = 0
            var cursorX: CGFloat = 0
            for sz in sizes {
                let w = max(1, sz.width * (maxH / max(1, sz.height)))
                rects.append(CGRect(x: cursorX, y: 0, width: w, height: maxH))
                cursorX += w
                totalW += w
            }
            targetWidth = totalW
            targetHeight = maxH
        }

        let maxCanvasSide: CGFloat = 16000
        let maxTotalPixels: CGFloat = 48_000_000 // 单张画布总面积上限 ~48MP（~192MB RGBA），杜绝 16000×16000 引发 2~3GB OOM
        let sideScale: CGFloat = max(targetWidth, targetHeight) > maxCanvasSide
            ? (maxCanvasSide / max(targetWidth, targetHeight))
            : 1.0
        let totalArea = max(1, targetWidth * targetHeight)
        let areaScale: CGFloat = totalArea > maxTotalPixels
            ? sqrt(maxTotalPixels / totalArea)
            : 1.0
        let globalScale = min(sideScale, areaScale)

        let finalW = max(1, Int((targetWidth * globalScale).rounded()))
        let finalH = max(1, Int((targetHeight * globalScale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: finalW,
            height: finalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ConversionError.conversionFailed("无法创建长图拼接画布（尺寸过大）")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: finalW, height: finalH))
        ctx.interpolationQuality = .high

        // 第二遍：按目标绘制尺寸降采样流式加载并在 autoreleasepool 中即时释放
        for (idx, url) in urls.enumerated() {
            try cancellationToken?.throwIfCancelled()
            try autoreleasepool {
                progress(0.15 + Double(idx) / Double(urls.count) * 0.72, "拼接第 \(idx + 1)/\(urls.count) 张图片...")
                let r = rects[idx]
                let scaledRect = CGRect(
                    x: r.origin.x * globalScale,
                    y: r.origin.y * globalScale,
                    width: r.width * globalScale,
                    height: r.height * globalScale
                )
                let neededMaxPx = max(64, Int(ceil(max(scaledRect.width, scaledRect.height))))
                let img = try loadDownsampledCGImage(from: url, maxPixelDimension: neededMaxPx)
                ctx.draw(img, in: scaledRect)
            }
        }

        guard let result = ctx.makeImage() else {
            throw ConversionError.conversionFailed("生成拼接长图失败")
        }
        return result
    }

    private static func loadDownsampledCGImage(from url: URL, maxPixelDimension: Int) throws -> CGImage {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                return cg
            }
        }
        return try loadCGImage(from: url)
    }

    /// 将一张或多张图片生成 PDF（支持适配 A4 或原尺寸 + 质量压缩 + 原子落盘防残留）
    public static func imagesToPDF(
        urls: [URL],
        destinationURL: URL,
        fitA4: Bool,
        quality: QualityPreset,
        cancellationToken: CancellationToken? = nil,
        progress: ProgressHandler
    ) throws {
        let stagedURL = OutputPathResolver.stagedFileURL(for: destinationURL)
        var committed = false
        defer {
            if !committed {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: destinationURL)
            }
        }

        let a4Size = CGSize(width: 595.2, height: 841.8) // 72 DPI A4
        let margin: CGFloat = 24
        var mediaBox = CGRect(origin: .zero, size: a4Size)

        guard let consumer = CGDataConsumer(url: stagedURL as CFURL),
              let pdfCtx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw ConversionError.conversionFailed("无法创建目标 PDF 文件")
        }

        let total = max(1, urls.count)
        for (idx, url) in urls.enumerated() {
            try cancellationToken?.throwIfCancelled()
            try autoreleasepool {
                progress(Double(idx) / Double(total), "正在写入第 \(idx + 1)/\(total) 张图片...")
                let raw = try loadCGImage(from: url)
                let resized = resizedImage(raw, maxDimension: quality.maxImagePixelDimension)
                let streamImage = makeDCTStreamImage(from: resized, quality: quality)

                let imgW = CGFloat(streamImage.width)
                let imgH = CGFloat(streamImage.height)

                let pageSize: CGSize
                let drawRect: CGRect

                if fitA4 {
                    let isLandscape = imgW > imgH
                    pageSize = isLandscape ? CGSize(width: a4Size.height, height: a4Size.width) : a4Size
                    let availW = pageSize.width - margin * 2
                    let availH = pageSize.height - margin * 2
                    let scale = min(availW / max(1, imgW), availH / max(1, imgH))
                    let drawW = imgW * scale
                    let drawH = imgH * scale
                    drawRect = CGRect(
                        x: (pageSize.width - drawW) / 2,
                        y: (pageSize.height - drawH) / 2,
                        width: drawW,
                        height: drawH
                    )
                } else {
                    let imgDPI = readImageDPI(from: url) ?? 144.0
                    let scaleToPt = 72.0 / max(72.0, imgDPI)
                    pageSize = CGSize(width: max(1, imgW * scaleToPt), height: max(1, imgH * scaleToPt))
                    drawRect = CGRect(origin: .zero, size: pageSize)
                }

                var box = CGRect(origin: .zero, size: pageSize)
                let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
                pdfCtx.beginPDFPage(pageInfo as CFDictionary)
                pdfCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                pdfCtx.fill(box)
                pdfCtx.draw(streamImage, in: drawRect)
                pdfCtx.endPDFPage()
            }
        }

        pdfCtx.closePDF()
        try cancellationToken?.throwIfCancelled()
        try OutputPathResolver.commitStagedFile(stagedURL, to: destinationURL)
        committed = true
        progress(1.0, "PDF 生成完成")
    }

    private static func readImageDPI(from url: URL) -> CGFloat? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let dpi = props[kCGImagePropertyDPIWidth] as? CGFloat,
              dpi >= 72 && dpi <= 1200 else {
            return nil
        }
        return dpi
    }

    /// 通过 CGImage(jpegDataProviderSource:) 直通 /DCTDecode JPEG 字节流写入 PDF，彻底杜绝位图重解码导致 PDF 体积暴涨
    private static func makeDCTStreamImage(from image: CGImage, quality: QualityPreset) -> CGImage {
        let flat = flattenedOnWhite(image)
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return flat
        }
        let jpegQ: CGFloat = (quality == .original) ? 0.92 : quality.imageCompressionQuality
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: jpegQ]
        CGImageDestinationAddImage(dest, flat, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest),
              let provider = CGDataProvider(data: data as CFData),
              let jpegStreamCG = CGImage(
                jpegDataProviderSource: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return flat
        }
        return jpegStreamCG
    }
}

/// 独立图片转换器模块（支持单图转换、单图转 PDF、圈选多图合并 PDF、批量转格式、拼长图）
public final class ImageConverter: FileConverter {
    public let converterID = "image"
    public let displayName = "图片转换模块"

    public init() {}

    public func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] {
        switch kind {
        case .singleImage:
            return [
                ConversionNode(
                    id: "img.format",
                    title: L10n.t("转格式", "Format"),
                    sfSymbol: "photo.on.rectangle.angled",
                    children: [
                        formatQualityNode(id: "img.jpg", label: "JPG", format: "jpg", operation: "singleFormat"),
                        formatQualityNode(id: "img.png", label: "PNG", format: "png", operation: "singleFormat"),
                        ImagePipeline.isWebPEncodingSupported
                            ? formatQualityNode(id: "img.webp", label: "WebP", format: "webp", operation: "singleFormat")
                            : formatQualityNode(id: "img.tiff", label: "TIFF", format: "tiff", operation: "singleFormat"),
                        formatQualityNode(id: "img.heic", label: "HEIC", format: "heic", operation: "singleFormat"),
                        ConversionNode(
                            id: "img.bmp",
                            title: "BMP",
                            subtitle: L10n.t("无损直出", "Lossless"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "singleFormat",
                                targetFormat: "bmp",
                                quality: .original,
                                displayTitle: L10n.t("转为 BMP", "Convert to BMP")
                            )
                        ),
                        ConversionNode(
                            id: "img.ico",
                            title: "ICO",
                            subtitle: L10n.t("图标直出", "App Icon"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "singleFormat",
                                targetFormat: "ico",
                                quality: .original,
                                displayTitle: L10n.t("转为 ICO 图标", "Convert to ICO")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "img.toPDF",
                    title: L10n.t("转 PDF", "To PDF"),
                    sfSymbol: "doc.richtext",
                    children: [
                        ConversionNode(
                            id: "img.toPDF.a4",
                            title: L10n.t("适配 A4", "Fit A4"),
                            subtitle: L10n.t("标准版面", "Standard"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "img.toPDF.a4",
                                converterID: converterID,
                                operationID: "toPDF",
                                targetFormat: "pdf",
                                extraOptions: ["fitA4": "true"],
                                titlePrefix: L10n.t("图片转 A4 PDF", "Image to A4 PDF")
                            )
                        ),
                        ConversionNode(
                            id: "img.toPDF.orig",
                            title: L10n.t("原尺寸", "Exact"),
                            subtitle: L10n.t("无边距裁切", "No Margin"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "img.toPDF.orig",
                                converterID: converterID,
                                operationID: "toPDF",
                                targetFormat: "pdf",
                                extraOptions: ["fitA4": "false"],
                                titlePrefix: L10n.t("图片转原尺寸 PDF", "Image to Exact PDF")
                            )
                        )
                    ]
                )
            ]

        case .multipleImages:
            return [
                ConversionNode(
                    id: "multiImg.mergePDF",
                    title: L10n.t("合并 PDF", "Merge PDF"),
                    sfSymbol: "doc.on.doc",
                    children: [
                        ConversionNode(
                            id: "multiImg.mergePDF.a4",
                            title: L10n.t("适配 A4", "Fit A4"),
                            subtitle: L10n.t("统一版面", "Uniform"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "multiImg.mergePDF.a4",
                                converterID: converterID,
                                operationID: "toPDF",
                                targetFormat: "pdf",
                                extraOptions: ["fitA4": "true"],
                                titlePrefix: L10n.t("多图合并 A4 PDF", "Merge Images to A4 PDF")
                            )
                        ),
                        ConversionNode(
                            id: "multiImg.mergePDF.orig",
                            title: L10n.t("原尺寸", "Exact"),
                            subtitle: L10n.t("各自原尺寸", "Original"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "multiImg.mergePDF.orig",
                                converterID: converterID,
                                operationID: "toPDF",
                                targetFormat: "pdf",
                                extraOptions: ["fitA4": "false"],
                                titlePrefix: L10n.t("多图合并原尺寸 PDF", "Merge Images to Exact PDF")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "multiImg.batchFormat",
                    title: L10n.t("批量转格式", "Batch"),
                    sfSymbol: "square.stack.3d.up",
                    children: [
                        formatQualityNode(id: "multiImg.jpg", label: "JPG", format: "jpg", operation: "batchFormat"),
                        formatQualityNode(id: "multiImg.png", label: "PNG", format: "png", operation: "batchFormat"),
                        ImagePipeline.isWebPEncodingSupported
                            ? formatQualityNode(id: "multiImg.webp", label: "WebP", format: "webp", operation: "batchFormat")
                            : formatQualityNode(id: "multiImg.tiff", label: "TIFF", format: "tiff", operation: "batchFormat"),
                        formatQualityNode(id: "multiImg.heic", label: "HEIC", format: "heic", operation: "batchFormat"),
                        ConversionNode(
                            id: "multiImg.bmp",
                            title: "BMP",
                            subtitle: L10n.t("无损直出", "Lossless"),
                            action: ConversionAction(
                                converterID: converterID,
                                operationID: "batchFormat",
                                targetFormat: "bmp",
                                quality: .original,
                                displayTitle: L10n.t("批量转为 BMP", "Batch Convert to BMP")
                            )
                        )
                    ]
                ),
                ConversionNode(
                    id: "multiImg.stitch",
                    title: L10n.t("拼成长图", "Stitch"),
                    sfSymbol: "rectangle.split.1x2",
                    children: [
                        ConversionNode(
                            id: "multiImg.stitch.v",
                            title: L10n.t("竖向拼接", "Vertical"),
                            subtitle: L10n.t("上下长图", "Top-Down"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "multiImg.stitch.v",
                                converterID: converterID,
                                operationID: "stitch",
                                targetFormat: "jpg",
                                extraOptions: ["direction": "vertical"],
                                titlePrefix: L10n.t("竖向拼长图", "Stitch Vertically")
                            )
                        ),
                        ConversionNode(
                            id: "multiImg.stitch.h",
                            title: L10n.t("横向拼接", "Horizontal"),
                            subtitle: L10n.t("左右长图", "Side-by-Side"),
                            children: ConversionNode.qualityChildren(
                                prefixID: "multiImg.stitch.h",
                                converterID: converterID,
                                operationID: "stitch",
                                targetFormat: "jpg",
                                extraOptions: ["direction": "horizontal"],
                                titlePrefix: L10n.t("横向拼长图", "Stitch Horizontally")
                            )
                        )
                    ]
                )
            ]

        default:
            return []
        }
    }

    private func formatQualityNode(id: String, label: String, format: String, operation: String) -> ConversionNode {
        ConversionNode(
            id: id,
            title: label,
            children: ConversionNode.qualityChildren(
                prefixID: id,
                converterID: converterID,
                operationID: operation,
                targetFormat: format,
                titlePrefix: operation == "batchFormat" ? "批量转 \(label)" : "转为 \(label)"
            )
        )
    }

    public func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
        guard !request.inputURLs.isEmpty else {
            throw ConversionError.invalidInput("未选择任何图片")
        }
        let quality = request.action.quality ?? .balanced

        switch request.action.operationID {
        case "singleFormat":
            try request.cancellationToken.throwIfCancelled()
            let src = request.inputURLs[0]
            progress(0.15, "读取图片...")
            let cg = try ImagePipeline.loadCGImage(from: src)
            try request.cancellationToken.throwIfCancelled()
            let parent = src.deletingLastPathComponent()
            let base = src.deletingPathExtension().lastPathComponent
            let suffix = (src.pathExtension.lowercased() == request.action.targetFormat.lowercased()) ? quality.filenameTag : nil
            let outURL = OutputPathResolver.uniqueFileURL(
                in: parent,
                baseName: base,
                suffix: suffix,
                extension: request.action.targetFormat
            )
            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                progress(0.65, "编码为 \(request.action.targetFormat.uppercased())...")
                try ImagePipeline.encode(
                    image: cg,
                    to: stagedURL,
                    format: request.action.targetFormat,
                    quality: quality,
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
                engineUsed: "macOS 原生 ImageIO",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        case "batchFormat":
            let createdSubfolder = request.settings.createSubfolderForMultiOutput
            let outDir = try OutputPathResolver.batchOutputDirectory(
                for: request.inputURLs,
                formatTag: request.action.targetFormat,
                createSubfolder: createdSubfolder
            )
            var outputs: [URL] = []
            let total = request.inputURLs.count
            do {
                for (idx, src) in request.inputURLs.enumerated() {
                    try request.cancellationToken.throwIfCancelled()
                    try autoreleasepool {
                        progress(Double(idx) / Double(total), "转换第 \(idx + 1)/\(total) 张图片...")
                        let cg = try ImagePipeline.loadCGImage(from: src)
                        let base = src.deletingPathExtension().lastPathComponent
                        let outURL = OutputPathResolver.uniqueFileURL(
                            in: outDir,
                            baseName: base,
                            extension: request.action.targetFormat
                        )
                        let staged = OutputPathResolver.stagedFileURL(for: outURL)
                        do {
                            try ImagePipeline.encode(
                                image: cg,
                                to: staged,
                                format: request.action.targetFormat,
                                quality: quality,
                                cancellationToken: request.cancellationToken
                            )
                            try request.cancellationToken.throwIfCancelled()
                            try OutputPathResolver.commitStagedFile(staged, to: outURL)
                            outputs.append(outURL)
                        } catch {
                            OutputPathResolver.rollbackFailedOutput(stagedURL: staged, finalURL: outURL)
                            throw error
                        }
                    }
                }
            } catch {
                if createdSubfolder {
                    OutputPathResolver.rollbackFailedOutput(createdDirectory: outDir)
                } else {
                    // 非子文件夹模式下失败或中途取消，逐一清理本次已写入的半成品避免散落源目录
                    for partialURL in outputs {
                        try? FileManager.default.removeItem(at: partialURL)
                    }
                }
                throw error
            }
            progress(1.0, "全部转换完成")
            return ConversionResult(
                outputURLs: outputs,
                primaryRevealURL: outDir,
                engineUsed: "macOS 原生 ImageIO",
                summary: "共转换 \(outputs.count) 张图片至 \(outDir.lastPathComponent)/"
            )

        case "toPDF":
            let first = request.inputURLs[0]
            let parent = first.deletingLastPathComponent()
            let fitA4 = request.action.extraOptions["fitA4"] != "false"
            let baseName = request.inputURLs.count == 1
                ? first.deletingPathExtension().lastPathComponent
                : "\(first.deletingPathExtension().lastPathComponent)_等\(request.inputURLs.count)图合并"
            let outURL = OutputPathResolver.uniqueFileURL(in: parent, baseName: baseName, extension: "pdf")
            try ImagePipeline.imagesToPDF(
                urls: request.inputURLs,
                destinationURL: outURL,
                fitA4: fitA4,
                quality: quality,
                cancellationToken: request.cancellationToken,
                progress: progress
            )
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 CoreGraphics PDF",
                summary: "已生成 \(outURL.lastPathComponent)"
            )

        case "stitch":
            let vertical = request.action.extraOptions["direction"] != "horizontal"
            let sortedURLs = request.inputURLs.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            let stitched = try ImagePipeline.stitchStreaming(
                urls: sortedURLs,
                vertical: vertical,
                cancellationToken: request.cancellationToken,
                progress: progress
            )
            let parent = sortedURLs[0].deletingLastPathComponent()
            let tag = vertical ? "竖向长图" : "横向长图"
            let ext = quality == .original ? "png" : "jpg"
            let outURL = OutputPathResolver.uniqueFileURL(
                in: parent,
                baseName: "\(sortedURLs[0].deletingPathExtension().lastPathComponent)_\(tag)",
                extension: ext
            )
            let stagedURL = OutputPathResolver.stagedFileURL(for: outURL)
            do {
                progress(0.9, "编码输出长图...")
                try ImagePipeline.encode(
                    image: stitched,
                    to: stagedURL,
                    format: ext,
                    quality: quality,
                    skipResize: true,
                    cancellationToken: request.cancellationToken
                )
                try request.cancellationToken.throwIfCancelled()
                try OutputPathResolver.commitStagedFile(stagedURL, to: outURL)
            } catch {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: outURL)
                throw error
            }
            progress(1.0, "拼接完成")
            return ConversionResult(
                outputURLs: [outURL],
                primaryRevealURL: outURL,
                engineUsed: "macOS 原生 CoreGraphics 流式拼接",
                summary: "已保存至 \(outURL.lastPathComponent)"
            )

        default:
            throw ConversionError.unsupportedAction(request.action.operationID)
        }
    }
}
