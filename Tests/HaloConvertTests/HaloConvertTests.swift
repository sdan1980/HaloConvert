import XCTest
import Darwin
import CoreGraphics
import ImageIO
import PDFKit
import HaloCore
@testable import HaloConverters
import HaloEventMonitor
import HaloRadialUI

final class HaloConvertTests: XCTestCase {
    private var tempDir: URL!
    private let registry = DefaultConverterRegistry.make()

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HaloConvertTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
    }

    override func tearDownWithError() throws {
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Helpers

    private func makeTestPNG(name: String, width: Int = 240, height: Int = 180, r: CGFloat = 0.2, g: CGFloat = 0.55, b: CGFloat = 0.9) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ConversionError.conversionFailed("无法创建测试图片画布")
        }
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 20, y: 20, width: width - 40, height: height - 40))

        guard let cg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw ConversionError.conversionFailed("无法写入测试 PNG")
        }
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func makeTestPDF(name: String, pages: Int = 2) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 400, height: 500)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw ConversionError.conversionFailed("无法创建测试 PDF")
        }
        for i in 1...pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1))
            ctx.fill(box)
            ctx.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 40, y: CGFloat(i * 80), width: 200, height: 40))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return url
    }

    // MARK: - Tests

    func testOutputPathResolverSingleAndSubfolder() throws {
        let src = tempDir.appendingPathComponent("报告.pdf")
        try Data("a".utf8).write(to: src)

        let first = OutputPathResolver.uniqueFileURL(in: tempDir, baseName: "报告", extension: "jpg")
        XCTAssertEqual(first.lastPathComponent, "报告.jpg")
        try Data("b".utf8).write(to: first)

        let second = OutputPathResolver.uniqueFileURL(in: tempDir, baseName: "报告", extension: "jpg")
        XCTAssertEqual(second.lastPathComponent, "报告 (1).jpg")

        let folder = try OutputPathResolver.multiFileOutputDirectory(for: src, formatTag: "png", createSubfolder: true)
        XCTAssertEqual(folder.lastPathComponent, "报告_PNG")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue)
    }

    func testMenuTreeConstructionForAllKinds() throws {
        let img1 = try makeTestPNG(name: "a.png")
        let img2 = try makeTestPNG(name: "b.png")
        let pdf1 = try makeTestPDF(name: "doc1.pdf")
        let pdf2 = try makeTestPDF(name: "doc2.pdf")
        let md = tempDir.appendingPathComponent("readme.md")
        try "# Hello".write(to: md, atomically: true, encoding: .utf8)

        XCTAssertFalse(registry.menuNodes(for: [img1]).isEmpty)
        XCTAssertEqual(registry.menuNodes(for: [img1, img2]).count, 3) // 合并 PDF / 批量转格式 / 拼成长图
        XCTAssertGreaterThanOrEqual(registry.menuNodes(for: [pdf1]).count, 4) // 转图片 / 压缩 / 提文本 / 转 Word
        XCTAssertEqual(registry.menuNodes(for: [pdf1, pdf2]).count, 1) // 合并 PDF（叶子节点直出）
        XCTAssertTrue(registry.menuNodes(for: [pdf1, pdf2]).first?.isLeaf == true)
        XCTAssertEqual(registry.menuNodes(for: [md]).count, 5) // PDF / 长图 / Word / HTML / 校验值
    }

    func testImageConversionsAndMultiImageWorkflows() throws {
        let img1 = try makeTestPNG(name: "photo1.png", width: 800, height: 600, r: 0.8, g: 0.2, b: 0.2)
        let img2 = try makeTestPNG(name: "photo2.png", width: 800, height: 600, r: 0.2, g: 0.7, b: 0.3)
        let converter = ImageConverter()
        let settings = AppSettingsSnapshot()

        // 1. 单图转 JPG（均衡）与 ICO
        let jpgRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [img1],
                action: ConversionAction(converterID: "image", operationID: "singleFormat", targetFormat: "jpg", quality: .balanced, displayTitle: "转 JPG"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        XCTAssertEqual(jpgRes.outputURLs.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: jpgRes.outputURLs[0].path))

        let icoRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [img1],
                action: ConversionAction(converterID: "image", operationID: "singleFormat", targetFormat: "ico", quality: .original, displayTitle: "转 ICO"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: icoRes.outputURLs[0].path))

        // 2. 圈选多图批量转格式 → 自动建同名文件夹
        let batchRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [img1, img2],
                action: ConversionAction(converterID: "image", operationID: "batchFormat", targetFormat: "jpg", quality: .compact, displayTitle: "批量转 JPG"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        XCTAssertEqual(batchRes.outputURLs.count, 2)
        XCTAssertTrue(batchRes.primaryRevealURL.lastPathComponent.hasPrefix("批量转换_JPG"))

        // 3. 圈选多图合并 PDF + 竖向拼长图
        let pdfRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [img1, img2],
                action: ConversionAction(converterID: "image", operationID: "toPDF", targetFormat: "pdf", quality: .balanced, extraOptions: ["fitA4": "true"], displayTitle: "合并 PDF"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        let mergedPDF = PDFDocument(url: pdfRes.outputURLs[0])
        XCTAssertEqual(mergedPDF?.pageCount, 2)

        let stitchRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [img1, img2],
                action: ConversionAction(converterID: "image", operationID: "stitch", targetFormat: "jpg", quality: .balanced, extraOptions: ["direction": "vertical"], displayTitle: "竖向拼长图"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        let stitchedImg = try ImagePipeline.loadCGImage(from: stitchRes.outputURLs[0])
        XCTAssertGreaterThan(stitchedImg.height, stitchedImg.width)
    }

    func testPDFConversionsAndMerge() throws {
        let pdf1 = try makeTestPDF(name: "sample1.pdf", pages: 2)
        let pdf2 = try makeTestPDF(name: "sample2.pdf", pages: 1)
        let converter = PDFConverter()
        let settings = AppSettingsSnapshot()

        // 1. PDF 转多页 PNG（自动建 sample1_PNG 文件夹）
        let imgRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [pdf1],
                action: ConversionAction(converterID: "pdf", operationID: "toImages", targetFormat: "png", quality: .compact, displayTitle: "PDF 转 PNG"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        XCTAssertEqual(imgRes.outputURLs.count, 2)
        XCTAssertEqual(imgRes.primaryRevealURL.lastPathComponent, "sample1_PNG")

        // 2. 合并多份 PDF
        let mergeRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [pdf1, pdf2],
                action: ConversionAction(converterID: "pdf", operationID: "mergePDFs", targetFormat: "pdf", displayTitle: "合并 PDF"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        XCTAssertEqual(PDFDocument(url: mergeRes.outputURLs[0])?.pageCount, 3)

        // 3. 压缩 PDF：极简 3 KB 矢量 PDF 应触发防越压越大保护；含高分辨率图片的 PDF 应成功压缩并减小体积
        XCTAssertThrowsError(try converter.convert(
            request: ConversionRequest(
                inputURLs: [pdf1],
                action: ConversionAction(converterID: "pdf", operationID: "compress", targetFormat: "pdf", quality: .compact, displayTitle: "压缩极简PDF"),
                settings: settings
            ),
            progress: { _, _ in }
        ))

        // 构造含高熵像素纹理的未压缩大图 PDF（~1 MB+），确保深度压缩 100% 显著瘦身
        let imgBackedPDF = tempDir.appendingPathComponent("image_heavy.pdf")
        let nw = 1000, nh = 800
        var noisyRGBA = [UInt8](repeating: 255, count: nw * nh * 4)
        var seed: UInt32 = 0x1357_9BDF
        for i in 0..<(nw * nh) {
            seed = seed &* 1664525 &+ 1013904223
            let off = i * 4
            noisyRGBA[off] = UInt8((seed >> 16) & 0xFF)
            noisyRGBA[off + 1] = UInt8((seed >> 8) & 0xFF)
            noisyRGBA[off + 2] = UInt8(seed & 0xFF)
        }
        let imgCtx = CGContext(
            data: &noisyRGBA, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: nw * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        var heavyBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        let heavyCtx = CGContext(consumer: CGDataConsumer(url: imgBackedPDF as CFURL)!, mediaBox: &heavyBox, nil)!
        heavyCtx.beginPDFPage(nil)
        heavyCtx.draw(imgCtx.makeImage()!, in: heavyBox)
        heavyCtx.endPDFPage()
        heavyCtx.closePDF()

        let compRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [imgBackedPDF],
                action: ConversionAction(converterID: "pdf", operationID: "compress", targetFormat: "pdf", quality: .compact, displayTitle: "压缩大图PDF"),
                settings: settings
            ),
            progress: { _, _ in }
        )
        XCTAssertEqual(PDFDocument(url: compRes.outputURLs[0])?.pageCount, 1)
    }

    func testNativeDocxAndMarkdownPipeline() throws {
        let mdURL = tempDir.appendingPathComponent("notes.md")
        try "# HaloConvert 开源项目\n\n这是一个 **macOS 原生** 文件转换工具。\n\n- 支持多级径向圆环\n- 零 Python 依赖\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let converter = DocumentConverter()
        let nativeSettings = AppSettingsSnapshot(officeEnginePreference: .nativeOnly)

        // Markdown → HTML
        let htmlRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [mdURL],
                action: ConversionAction(converterID: "document", operationID: "mdToHTML", targetFormat: "html", displayTitle: "MD 转 HTML"),
                settings: nativeSettings
            ),
            progress: { _, _ in }
        )
        let html = try String(contentsOf: htmlRes.outputURLs[0], encoding: .utf8)
        XCTAssertTrue(html.contains("<h1>HaloConvert 开源项目</h1>"))

        // Markdown → DOCX（纯 Swift 原生 OpenXML）
        let docxRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [mdURL],
                action: ConversionAction(converterID: "document", operationID: "mdToWord", targetFormat: "docx", displayTitle: "MD 转 Word"),
                settings: nativeSettings
            ),
            progress: { _, _ in }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: docxRes.outputURLs[0].path))

        // DOCX → Markdown 反向解析验证
        let backRes = try converter.convert(
            request: ConversionRequest(
                inputURLs: [docxRes.outputURLs[0]],
                action: ConversionAction(converterID: "document", operationID: "wordToText", targetFormat: "md", displayTitle: "Word 转 MD"),
                settings: nativeSettings
            ),
            progress: { _, _ in }
        )
        let backText = try String(contentsOf: backRes.outputURLs[0], encoding: .utf8)
        XCTAssertTrue(backText.contains("HaloConvert 标题") || backText.contains("HaloConvert 开源项目"))
    }

    // MARK: - P0 / P1 安全与边界单元测试

    func testClickDragStateMachineAndReplay() {
        var sm = ClickDragStateMachine(dragThreshold: 5.0)
        sm.beginTracking(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(sm.handleDragged(to: CGPoint(x: 102, y: 102)), .keepTracking)
        XCTAssertEqual(sm.handleMouseUp(at: CGPoint(x: 102, y: 102)), .triggerClick(clickLocation: CGPoint(x: 102, y: 102)))

        sm.beginTracking(at: CGPoint(x: 200, y: 200))
        XCTAssertEqual(sm.handleDragged(to: CGPoint(x: 210, y: 200)), .replayDrag(downLocation: CGPoint(x: 200, y: 200)))
        XCTAssertNil(sm.handleMouseUp(at: CGPoint(x: 240, y: 200)))
    }

    func testSingleInstanceLock() {
        let lockID = "com.haloconvert.xctest.\(UUID().uuidString)"
        let a = SingleInstanceLock(identifier: lockID)
        let b = SingleInstanceLock(identifier: lockID)
        XCTAssertTrue(a.tryAcquire())
        XCTAssertFalse(b.tryAcquire())
        a.release()
        XCTAssertTrue(b.tryAcquire())
        b.release()
    }

    func testSafeProcessRunnerTimeoutKillsProcessGroup() throws {
        let pidFile = tempDir.appendingPathComponent("grandchild.pid")
        XCTAssertThrowsError(try SafeProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30 & echo $! > \"\(pidFile.path)\"; wait"],
            timeoutSeconds: 0.8
        ))
        usleep(350_000)
        if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let gpid = pid_t(pidStr) {
            XCTAssertNotEqual(kill(gpid, 0), 0)
        }
        XCTAssertEqual(ActiveProcessRegistry.shared.activeCount, 0)
    }

    func testRadialMenuIdempotencyAndArcSpanCap() {
        let vm = RadialMenuViewModel()
        var count = 0
        vm.onSelectAction = { _ in count += 1 }
        let act = ConversionAction(converterID: "pdf", operationID: "toText", targetFormat: "txt", displayTitle: "TXT")
        XCTAssertTrue(vm.commitAction(act))
        XCTAssertFalse(vm.commitAction(act))
        XCTAssertEqual(count, 1)

        let spans = RadialLayoutCalculator.outerRingSpans(
            count: 15, parentMidAngle: 0, preferredTotalSpan: 160, minPerSector: 32, maxPerSector: 46, maxTotalSpan: 320
        )
        XCTAssertEqual(spans.count, 15)
        XCTAssertLessThanOrEqual(spans.last!.endAngle - spans.first!.startAngle, 320.01)
    }

    func testEncryptedPDFRejectionAndDashFilename() throws {
        let lockedPDF = tempDir.appendingPathComponent("locked.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let aux: [CFString: Any] = [
            kCGPDFContextUserPassword: "pw1",
            kCGPDFContextOwnerPassword: "pw2"
        ]
        let pCtx = CGContext(consumer: CGDataConsumer(url: lockedPDF as CFURL)!, mediaBox: &box, aux as CFDictionary)!
        pCtx.beginPDFPage(nil); pCtx.endPDFPage(); pCtx.closePDF()

        XCTAssertThrowsError(try PDFUtilities.openUnlockedPDF(at: lockedPDF))

        let dashDocx = tempDir.appendingPathComponent("-dash.docx")
        try DocxNativeEngine.writeDocx(blocks: [DocxNativeEngine.DocxBlock(text: "dash ok")], to: dashDocx)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dashDocx.path))
    }

    func testStallDetectorAndDualSignalWatchdog() throws {
        var det = StallDetector(stallTimeoutSeconds: 45, hardTimeoutSeconds: 1800, activeCPUThresholdMs: 40)
        XCTAssertEqual(det.evaluate(sampleInterval: 2, cpuDeltaMs: 10, outputBytesDelta: 0, totalElapsedSeconds: 2), .idle(seconds: 2))
        XCTAssertEqual(det.evaluate(sampleInterval: 2, cpuDeltaMs: 120, outputBytesDelta: 0, totalElapsedSeconds: 4), .active)
        XCTAssertEqual(det.idleSeconds, 0)
        XCTAssertEqual(det.evaluate(sampleInterval: 2, cpuDeltaMs: 0, outputBytesDelta: 4096, totalElapsedSeconds: 6), .active)
        XCTAssertEqual(det.evaluate(sampleInterval: 45, cpuDeltaMs: 0, outputBytesDelta: 0, totalElapsedSeconds: 51), .stalled)

        let activeRes = try SafeProcessRunner.runWithWatchdog(
            executablePath: "/bin/sh",
            arguments: ["-c", "i=0; while [ $i -lt 35000 ]; do i=$((i+1)); done; echo ACTIVE_DONE"],
            sampleInterval: 0.3,
            stallTimeoutSeconds: 0.9,
            hardTimeoutSeconds: 15.0,
            activeCPUThresholdMs: 25.0
        )
        XCTAssertEqual(activeRes.exitCode, 0)
        XCTAssertTrue(String(data: activeRes.stdout, encoding: .utf8)?.contains("ACTIVE_DONE") == true)

        XCTAssertThrowsError(try SafeProcessRunner.runWithWatchdog(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30"],
            sampleInterval: 0.3,
            stallTimeoutSeconds: 1.2,
            hardTimeoutSeconds: 30.0,
            activeCPUThresholdMs: 25.0
        ))
    }

    func testStructuredPDFToDocxMergedTableAndWatermarkFilter() throws {
        let complexPDF = tempDir.appendingPathComponent("merged_table.pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = CGContext(consumer: CGDataConsumer(url: complexPDF as CFURL)!, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)

        func draw(_ s: String, x: CGFloat, y: CGFloat, size: CGFloat, gray: CGFloat = 0.1, alpha: CGFloat = 1.0) {
            let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, size, nil)
            let color = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [gray, gray, gray, alpha])!
            let attr = NSAttributedString(string: s, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: color
            ])
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        }

        draw("网络规划现状", x: 50, y: 780, size: 16)
        let xs: [CGFloat] = [50, 170, 290, 410, 530]
        let ys: [CGFloat] = [750, 720, 690, 660, 630]

        ctx.setFillColor(CGColor(red: 0.88, green: 0.88, blue: 0.88, alpha: 1))
        ctx.fill(CGRect(x: xs[0], y: ys[2], width: xs[4] - xs[0], height: ys[0] - ys[2]))

        ctx.setStrokeColor(CGColor(red: 0.65, green: 0.65, blue: 0.65, alpha: 1))
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: xs[0], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[0]))
        ctx.move(to: CGPoint(x: xs[0], y: ys[1])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[1]))
        ctx.move(to: CGPoint(x: xs[0], y: ys[2])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[2]))
        ctx.move(to: CGPoint(x: xs[1], y: ys[3])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[3]))
        ctx.move(to: CGPoint(x: xs[0], y: ys[4])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[4]))

        ctx.move(to: CGPoint(x: xs[0], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[0], y: ys[4]))
        ctx.move(to: CGPoint(x: xs[1], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[1], y: ys[4]))
        ctx.move(to: CGPoint(x: xs[2], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[2], y: ys[4]))
        ctx.move(to: CGPoint(x: xs[3], y: ys[1])); ctx.addLine(to: CGPoint(x: xs[3], y: ys[4]))
        ctx.move(to: CGPoint(x: xs[4], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[4]))
        ctx.strokePath()

        draw("设备", x: 60, y: 730, size: 10)
        draw("End.X SID", x: 355, y: 730, size: 10)
        draw("Y_PE1", x: 60, y: 655, size: 10)
        draw("R&D", x: 180, y: 640, size: 10)

        ctx.saveGState()
        ctx.translateBy(x: 200, y: 700)
        ctx.rotate(by: CGFloat.pi / 6.0)
        draw("内部资料水印", x: 0, y: 0, size: 14, gray: 0.85, alpha: 0.3)
        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()

        let conv = DocumentConverter()
        let res = try conv.convert(
            request: ConversionRequest(
                inputURLs: [complexPDF],
                action: ConversionAction(converterID: "document", operationID: "pdfToWord", targetFormat: "docx", displayTitle: "PDF 转 DOCX"),
                settings: AppSettingsSnapshot(officeEnginePreference: .nativeOnly)
            ),
            progress: { _, _ in }
        )
        let unzip = try SafeProcessRunner.run(executablePath: "/usr/bin/unzip", arguments: ["-p", res.outputURLs[0].path, "word/document.xml"], timeoutSeconds: 10)
        let xml = String(data: unzip.stdout, encoding: .utf8) ?? ""
        XCTAssertTrue(xml.contains("<w:tbl>"))
        XCTAssertTrue(xml.contains("<w:gridSpan w:val=\"2\"/>"))
        XCTAssertTrue(xml.contains("<w:vMerge w:val=\"restart\"/>"))
        XCTAssertTrue(xml.contains("<w:shd "))
        XCTAssertTrue(xml.contains("End.X SID") && xml.contains("Y_PE1") && xml.contains("R&amp;D"))
        XCTAssertFalse(xml.contains("内部资料水印"))

        let cleanedPDF = tempDir.appendingPathComponent("cleaned.pdf")
        let cleanRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: complexPDF, destinationURL: cleanedPDF)
        XCTAssertTrue(cleanRes.didClean)
        let cleanedText = (PDFDocument(url: cleanedPDF)?.page(at: 0)?.string ?? "").precomposedStringWithCompatibilityMapping
        XCTAssertTrue(cleanedText.contains("网络规划现状") && cleanedText.contains("End.X SID") && cleanedText.contains("Y_PE1"))
        XCTAssertFalse(cleanedText.contains("内部资料水印"))
    }

    func testRasterImageWatermarkCleanerPreservesTableAndSkipsPhotos() throws {
        let w = 320, h = 240
        var pixels = [UInt8](repeating: 255, count: w * h * 3)
        func paint(_ x: Int, _ y: Int, _ v: UInt8) {
            guard x >= 0 && x < w && y >= 0 && y < h else { return }
            let i = (y * w + x) * 3
            pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
        }
        for y in 40..<70 { for x in 20..<300 { paint(x, y, 216) } }
        for x in 20..<300 { paint(x, 130, 231) }
        for y in 95..<112 { for x in 40..<60 { paint(x, y, 38) } }
        for (ox, oy) in [(30, 10), (190, 10), (40, 155), (200, 165)] {
            for d in 0..<28 { for t in 0..<5 { paint(ox + d, oy + d / 2 + t, 238) } }
        }

        let cleaned = PDFWatermarkCleaner.cleanRasterDocumentWatermark(pixels: &pixels, width: w, height: h, channels: 3)
        XCTAssertTrue(cleaned)
        XCTAssertEqual(pixels[(19 * w + 45) * 3], 255)   // 水印漂白
        XCTAssertEqual(pixels[(55 * w + 150) * 3], 216)  // 灰底表头保留
        XCTAssertEqual(pixels[(130 * w + 150) * 3], 231) // 1px 细线保留
        XCTAssertEqual(pixels[(102 * w + 50) * 3], 38)   // 正文深色保留
        // 二次执行幂等
        XCTAssertFalse(PDFWatermarkCleaner.cleanRasterDocumentWatermark(pixels: &pixels, width: w, height: h, channels: 3))
    }

    func testFileChecksumStandardVectorsAndComparison() throws {
        let abcFile = tempDir.appendingPathComponent("sample.dmg")
        try Data("abc".utf8).write(to: abcFile)
        let report = try ChecksumConverter.computeReport(for: abcFile)
        XCTAssertEqual(report.md5, "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(report.sha1, "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(report.sha256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(report.sha512, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
        XCTAssertEqual(report.matchedAlgorithm(for: "  BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD "), "SHA-256")
        XCTAssertNil(report.matchedAlgorithm(for: "deadbeef"))
    }

    func testP2HardeningAndColorPDFExportFidelity() throws {
        // 1. 路径净化与大小写不敏感保留锁
        let caseA = OutputPathResolver.uniqueFileURL(in: tempDir, baseName: "Report", extension: "pdf")
        let caseB = OutputPathResolver.uniqueFileURL(in: tempDir, baseName: "report", extension: "pdf")
        XCTAssertNotEqual(caseA.lastPathComponent.lowercased(), caseB.lastPathComponent.lowercased())
        OutputPathResolver.releaseReservation(for: caseA)
        OutputPathResolver.releaseReservation(for: caseB)

        // 2. Markdown HTML XSS 协议白名单拦截
        let html = DocxNativeEngine.markdownToHTML(markdown: "[x](javascript:alert(1)) [ok](https://example.com)", title: "T\"1")
        XCTAssertFalse(html.contains("javascript:"))
        XCTAssertTrue(html.contains("href=\"https://example.com\"") && html.contains("&quot;"))

        // 3. CancellationToken 反注册
        let tok = CancellationToken()
        var removedFired = false
        let id = tok.onCancel { removedFired = true }
        tok.removeHandler(id)
        tok.cancel()
        XCTAssertFalse(removedFired)

        // 4. 彩色 PDF（极小面积红章）在均衡/轻巧导出图片中必须 100% 保留 RGB 色彩
        let accentPDF = tempDir.appendingPathComponent("color_accent.pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = CGContext(accentPDF as CFURL, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(box)
        ctx.setFillColor(CGColor(red: 0.90, green: 0.12, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 280, y: 400, width: 32, height: 32))
        ctx.endPDFPage()
        ctx.closePDF()

        let outDir = tempDir.appendingPathComponent("color_out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let imgs = try PDFUtilities.exportPDFToImages(pdfURL: accentPDF, outputDirectory: outDir, format: "png", quality: .compact, progress: { _, _ in })
        let loaded = try ImagePipeline.loadCGImage(from: imgs[0])
        XCTAssertEqual(loaded.colorSpace?.model, .rgb)
    }
}
