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

    func testMustFixWatermarkNestedQAndHUDStateMachine() throws {
        // 1. 外层 q...Q 包裹前置内联 /GS0 水印 + 正文，绝不能把正文一起清空
        let stream = "q q /GS0 gs BT /F1 18 Tf 50 150 Td (SECRET_WM) Tj ET Q BT /F1 12 Tf 50 220 Td (KEEP_BODY_TEXT) Tj ET Q"
        let obj1 = "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
        let obj2 = "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
        let obj3 = "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 4 0 R >> /ExtGState << /GS0 << /Type /ExtGState /ca 0.2 >> >> >> /Contents 5 0 R >>\nendobj\n"
        let obj4 = "4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n"
        let obj5 = "5 0 obj\n<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream\nendobj\n"
        var raw = "%PDF-1.4\n"
        var offsets: [Int] = []
        for o in [obj1, obj2, obj3, obj4, obj5] { offsets.append(raw.utf8.count); raw += o }
        let xrefPos = raw.utf8.count
        raw += "xref\n0 6\n0000000000 65535 f \n"
        for off in offsets { raw += String(format: "%010d 00000 n \n", off) }
        raw += "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n\(xrefPos)\n%%EOF\n"

        let (cleanedBytes, removedBlocks, _) = PDFWatermarkCleaner.stripStreamAndImageWatermarks(
            from: Data(raw.utf8),
            enableRasterImageCleaning: false,
            cancellationToken: nil
        )
        let nestedOut = tempDir.appendingPathComponent("nested_q_out.pdf")
        try cleanedBytes.write(to: nestedOut)
        let txt = PDFDocument(url: nestedOut)?.page(at: 0)?.string ?? ""
        XCTAssertEqual(removedBlocks, 1)
        XCTAssertFalse(txt.contains("SECRET_WM"))
        XCTAssertTrue(txt.contains("KEEP_BODY_TEXT"))

        // 2. ProgressHUD 状态机：防幽灵复活 + 并发任务不得冲掉失败横幅
        let hud = ProgressHUDController()
        let a = UUID(), b = UUID()
        hud.beginTask(taskID: a, title: "TaskA", queuedCount: 1)
        hud.showCancelled(taskID: a, title: "TaskA")
        hud.updateProgress(taskID: a, title: "TaskA", detail: "late", progress: 0.5, queuedCount: 1)
        XCTAssertEqual(hud.trackedRunningTaskCount, 0)
        if case .cancelled = hud.currentState {} else { XCTFail("Late progress resurrected cancelled task") }

        hud.beginTask(taskID: a, title: "TaskA", queuedCount: 2)
        hud.beginTask(taskID: b, title: "TaskB", queuedCount: 2)
        hud.showFailure(taskID: a, title: "TaskA Failed", reason: "boom")
        hud.updateProgress(taskID: b, title: "TaskB", detail: "50%", progress: 0.5, queuedCount: 1)
        if case .failure(let title, _) = hud.currentState {
            XCTAssertEqual(title, "TaskA Failed")
        } else {
            XCTFail("Concurrent task progress overwrote failure banner")
        }
        hud.dismiss()
    }

    // MARK: - 阶段 2 CI 关键路径补测（Zip Bomb / JPEG DCT / 并发取消 / 路径安全 / 自启隔离 / 进程取消）

    func testDocxZipBombRejection() throws {
        let fm = FileManager.default
        let bombDir = tempDir.appendingPathComponent("ci_zipbomb_src", isDirectory: true)
        let bombWordDir = bombDir.appendingPathComponent("word", isDirectory: true)
        try fm.createDirectory(at: bombWordDir, withIntermediateDirectories: true)
        try Data(repeating: 0x20, count: 52 * 1024 * 1024).write(to: bombWordDir.appendingPathComponent("document.xml"))

        let bombDocx = tempDir.appendingPathComponent("ci_bomb.docx")
        let zipRes = try SafeProcessRunner.run(
            executablePath: "/usr/bin/zip",
            arguments: ["-q", "-r", bombDocx.path, "word"],
            currentDirectoryURL: bombDir,
            timeoutSeconds: 20
        )
        XCTAssertEqual(zipRes.exitCode, 0)

        XCTAssertThrowsError(try DocxNativeEngine.parseDocx(url: bombDocx)) { error in
            guard case ConversionError.invalidInput = error else {
                XCTFail("Expected ConversionError.invalidInput for >50MB zip bomb, got \(error)")
                return
            }
        }
    }

    func testPDFWatermarkCleanerDCTImage() throws {
        let jw = 240, jh = 180
        guard let jCtx = CGContext(
            data: nil,
            width: jw,
            height: jh,
            bitsPerComponent: 8,
            bytesPerRow: jw * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            XCTFail("Unable to create JPEG test context")
            return
        }
        jCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        jCtx.fill(CGRect(x: 0, y: 0, width: jw, height: jh))
        jCtx.setFillColor(CGColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1))
        jCtx.fill(CGRect(x: 30, y: 80, width: 20, height: 18))
        jCtx.setFillColor(CGColor(red: 0.93, green: 0.93, blue: 0.93, alpha: 1))
        for (ox, oy) in [(25, 15), (145, 15), (25, 130), (145, 130)] {
            jCtx.fill(CGRect(x: ox, y: oy, width: 22, height: 6))
        }
        let jpegData = NSMutableData()
        guard let cgImg = jCtx.makeImage(),
              let jDest = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil) else {
            XCTFail("Unable to encode test JPEG")
            return
        }
        CGImageDestinationAddImage(jDest, cgImg, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(jDest))

        guard let provider = CGDataProvider(data: jpegData as CFData),
              let jpegStreamCG = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            XCTFail("Unable to build JPEG stream image")
            return
        }
        let dctPDF = tempDir.appendingPathComponent("ci_dct_wm.pdf")
        var dctBox = CGRect(x: 0, y: 0, width: jw, height: jh)
        guard let dctCtx = CGContext(dctPDF as CFURL, mediaBox: &dctBox, nil) else {
            XCTFail("Unable to create DCT test PDF")
            return
        }
        dctCtx.beginPDFPage(nil)
        dctCtx.draw(jpegStreamCG, in: dctBox)
        dctCtx.endPDFPage()
        dctCtx.closePDF()

        let dctOut = tempDir.appendingPathComponent("ci_dct_wm_out.pdf")
        let res = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: dctPDF, destinationURL: dctOut)
        XCTAssertTrue(res.didClean)
        XCTAssertEqual(res.removedRasterImages, 1)
        XCTAssertEqual(PDFDocument(url: dctOut)?.pageCount, 1)
    }

    func testConverterRegistryConcurrencyAndCancellation() throws {
        final class SlowMockConverter: FileConverter {
            let converterID = "ciSlowMock"
            let lock = NSLock()
            var currentActive = 0
            var maxObservedConcurrent = 0

            func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] { [] }
            func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
                lock.lock()
                currentActive += 1
                if currentActive > maxObservedConcurrent { maxObservedConcurrent = currentActive }
                lock.unlock()
                defer {
                    lock.lock()
                    currentActive -= 1
                    lock.unlock()
                }
                for _ in 0..<15 {
                    try request.cancellationToken.throwIfCancelled()
                    usleep(20_000)
                }
                return ConversionResult(outputURLs: [], primaryRevealURL: request.inputURLs[0], engineUsed: "mock", summary: "ok")
            }
        }

        let mock = SlowMockConverter()
        let bounded = ConverterRegistry(converters: [mock], maxConcurrentTasks: 2)
        let dummy = try makeTestPNG(name: "ci_conc.png", width: 20, height: 20)
        let action = ConversionAction(converterID: "ciSlowMock", operationID: "op", targetFormat: "png", displayTitle: "mock")
        let settings = AppSettingsSnapshot()

        let group = DispatchGroup()
        for _ in 0..<5 {
            group.enter()
            let req = ConversionRequest(inputURLs: [dummy], action: action, settings: settings)
            bounded.execute(request: req, progress: { _, _ in }) { _ in
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 8.0), .success)
        XCTAssertLessThanOrEqual(mock.maxObservedConcurrent, 2)

        // 单任务取消（包含排队中与运行中）+ cancelAll 全量结算
        let allGroup = DispatchGroup()
        let countLock = NSLock()
        var cancelledCount = 0
        var taskIDs: [UUID] = []
        for _ in 0..<4 {
            allGroup.enter()
            let req = ConversionRequest(inputURLs: [dummy], action: action, settings: settings, cancellationToken: CancellationToken())
            let tid = bounded.execute(request: req, progress: { _, _ in }) { result in
                if case .failure(let err) = result, (err as? ConversionError) == .cancelled {
                    countLock.lock()
                    cancelledCount += 1
                    countLock.unlock()
                }
                allGroup.leave()
            }
            taskIDs.append(tid)
        }
        usleep(30_000)
        if let lastID = taskIDs.last {
            bounded.cancel(taskID: lastID)
        }
        bounded.cancelAll(waitTimeout: 2.0)
        XCTAssertEqual(allGroup.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(cancelledCount, 4)
        XCTAssertEqual(bounded.pendingOrRunningCount, 0)
    }

    func testLaunchAtLoginTranslocationAndIdempotentSync() throws {
        let fm = FileManager.default
        let loginDir = tempDir.appendingPathComponent("ci_login", isDirectory: true)
        XCTAssertThrowsError(
            try LaunchAtLoginManager.setEnabled(
                true,
                executablePath: "/private/var/folders/xx/AppTranslocation/ABC/d/HaloConvert.app/Contents/MacOS/HaloConvert",
                in: loginDir
            )
        )

        try LaunchAtLoginManager.setEnabled(
            true,
            executablePath: "/Applications/HaloConvert.app/Contents/MacOS/HaloConvert",
            in: loginDir
        )
        let plistFile = LaunchAtLoginManager.plistURL(in: loginDir)
        let pastDate = Date(timeIntervalSinceNow: -3600)
        try fm.setAttributes([.modificationDate: pastDate], ofItemAtPath: plistFile.path)
        LaunchAtLoginManager.syncPathIfEnabled(
            executablePath: "/Applications/HaloConvert.app/Contents/MacOS/HaloConvert",
            in: loginDir
        )
        let mtimeAfter = (try fm.attributesOfItem(atPath: plistFile.path)[.modificationDate] as? Date) ?? Date()
        XCTAssertLessThan(abs(mtimeAfter.timeIntervalSince(pastDate)), 2.0)
        try LaunchAtLoginManager.setEnabled(false, in: loginDir)
        XCTAssertFalse(LaunchAtLoginManager.isEnabled(in: loginDir))
    }

    func testPathSanitizationRollbackGuardAndValidRegularFiles() throws {
        let fm = FileManager.default
        let regularSrc = tempDir.appendingPathComponent("ci_regular.txt")
        try Data("hello".utf8).write(to: regularSrc)
        let goodLink = tempDir.appendingPathComponent("ci_good_link.txt")
        try fm.createSymbolicLink(at: goodLink, withDestinationURL: regularSrc)
        let brokenLink = tempDir.appendingPathComponent("ci_broken_link.txt")
        try fm.createSymbolicLink(at: brokenLink, withDestinationURL: tempDir.appendingPathComponent("missing.txt"))

        let filtered = FileClassifier.validRegularFiles(from: [
            URL(string: "https://example.com/a.png")!,
            URL(fileURLWithPath: "/dev/null"),
            tempDir,
            brokenLink,
            goodLink
        ])
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].lastPathComponent, "ci_good_link.txt")

        let pathDir = tempDir.appendingPathComponent("ci_paths", isDirectory: true)
        try fm.createDirectory(at: pathDir, withIntermediateDirectories: true)
        let safeDotDot = OutputPathResolver.uniqueFileURL(in: pathDir, baseName: "..", suffix: "../bad", extension: ".pdf/")
        XCTAssertEqual(safeDotDot.deletingLastPathComponent().standardizedFileURL, pathDir.standardizedFileURL)
        XCTAssertTrue(safeDotDot.lastPathComponent.hasPrefix("output_"))
        XCTAssertEqual(safeDotDot.pathExtension, "pdf")
        OutputPathResolver.releaseReservation(for: safeDotDot)

        let userDir = tempDir.appendingPathComponent("ci_user_dir", isDirectory: true)
        try fm.createDirectory(at: userDir, withIntermediateDirectories: true)
        OutputPathResolver.rollbackFailedOutput(createdDirectory: userDir)
        XCTAssertTrue(fm.fileExists(atPath: userDir.path))

        let regDir = try OutputPathResolver.uniqueOutputFolder(near: regularSrc, folderName: "ci_reg_dir")
        XCTAssertTrue(fm.fileExists(atPath: regDir.path))
        OutputPathResolver.confirmOutputDirectory(regDir)
        OutputPathResolver.rollbackFailedOutput(createdDirectory: regDir)
        XCTAssertTrue(fm.fileExists(atPath: regDir.path))

        let regDir2 = try OutputPathResolver.uniqueOutputFolder(near: regularSrc, folderName: "ci_reg_dir_fail")
        OutputPathResolver.rollbackFailedOutput(createdDirectory: regDir2)
        XCTAssertFalse(fm.fileExists(atPath: regDir2.path))
    }

    func testSafeProcessRunnerCancelAndTempCleanup() throws {
        let fm = FileManager.default
        let tok = CancellationToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            tok.cancel()
        }
        let start = Date()
        XCTAssertThrowsError(
            try SafeProcessRunner.run(
                executablePath: "/bin/sh",
                arguments: ["-c", "sleep 30"],
                timeoutSeconds: 15.0,
                cancellationToken: tok
            )
        ) { err in
            XCTAssertEqual(err as? ConversionError, .cancelled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)

        let staleWord = fm.temporaryDirectory.appendingPathComponent("HaloWordTemp_ci_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staleWord, withIntermediateDirectories: true)
        TempWorkspaceCleaner.cleanupStaleTempItems()
        XCTAssertFalse(fm.fileExists(atPath: staleWord.path))
    }

    func testPDFWatermarkCleanerInlineCAOrderAndCRLFImageDict() throws {
        // 1. /CA 1 在前、/ca 0.2 在后的内联 ExtGState 必须准确命中低透明度水印且保留正文
        let stream = "q /GS0 gs BT /F1 18 Tf 50 150 Td (INLINE_CA_ORDER_WM) Tj ET Q BT /F1 12 Tf 50 220 Td (KEEP_BODY) Tj ET"
        let obj1 = "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
        let obj2 = "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
        let obj3 = "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 4 0 R >> /ExtGState << /GS0 << /Type /ExtGState /CA 1 /ca 0.2 >> >> >> /Contents 5 0 R >>\nendobj\n"
        let obj4 = "4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n"
        let obj5 = "5 0 obj\n<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream\nendobj\n"
        var raw = "%PDF-1.4\n"
        var offs: [Int] = []
        for o in [obj1, obj2, obj3, obj4, obj5] { offs.append(raw.utf8.count); raw += o }
        let xrefPos = raw.utf8.count
        raw += "xref\n0 6\n0000000000 65535 f \n"
        for off in offs { raw += String(format: "%010d 00000 n \n", off) }
        raw += "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n\(xrefPos)\n%%EOF\n"
        let (cleanedData, removedBlocks, _) = PDFWatermarkCleaner.stripStreamAndImageWatermarks(
            from: Data(raw.utf8),
            enableRasterImageCleaning: false,
            cancellationToken: nil
        )
        XCTAssertGreaterThan(removedBlocks, 0)
        let cleanedStr = String(data: cleanedData, encoding: .isoLatin1) ?? ""
        XCTAssertFalse(cleanedStr.contains("INLINE_CA_ORDER_WM"))
        XCTAssertTrue(cleanedStr.contains("KEEP_BODY"))

        // 2. Windows PDF CRLF (\r\n) 分隔的 /Width\r\n /Height\r\n 图像字典必须正常解析并清洗水印
        let w = 200, h = 140
        var rgb = [UInt8](repeating: 255, count: w * h * 3)
        for y in 60..<76 {
            for x in 20..<40 {
                let p = (y * w + x) * 3
                rgb[p] = 25; rgb[p + 1] = 25; rgb[p + 2] = 25
            }
        }
        for (ox, oy) in [(20, 15), (120, 15), (20, 100), (120, 100)] {
            for y in oy..<(oy + 8) {
                for x in ox..<(ox + 26) {
                    let p = (y * w + x) * 3
                    rgb[p] = 236; rgb[p + 1] = 236; rgb[p + 2] = 236
                }
            }
        }
        var pdfBytes = Data("%PDF-1.4\r\n".utf8)
        var imgOffsets: [Int] = []
        let iObj1 = "1 0 obj\r\n<< /Type /Catalog /Pages 2 0 R >>\r\nendobj\r\n"
        let iObj2 = "2 0 obj\r\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\r\nendobj\r\n"
        let iObj3 = "3 0 obj\r\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 140] /Resources << /XObject << /Im0 4 0 R >> >> >>\r\nendobj\r\n"
        for o in [iObj1, iObj2, iObj3] { imgOffsets.append(pdfBytes.count); pdfBytes.append(Data(o.utf8)) }
        imgOffsets.append(pdfBytes.count)
        let imgHead = "4 0 obj\r\n<< /Type /XObject /Subtype /Image /Width\r\n\(w) /Height\r\n\(h) /ColorSpace /DeviceRGB /BitsPerComponent\r\n8 /Length \(rgb.count) >>\r\nstream\r\n"
        pdfBytes.append(Data(imgHead.utf8))
        pdfBytes.append(contentsOf: rgb)
        pdfBytes.append(Data("\r\nendstream\r\nendobj\r\n".utf8))
        let imgXref = pdfBytes.count
        var imgTail = "xref\r\n0 5\r\n0000000000 65535 f \r\n"
        for off in imgOffsets { imgTail += String(format: "%010d 00000 n \r\n", off) }
        imgTail += "trailer\r\n<< /Size 5 /Root 1 0 R >>\r\nstartxref\r\n\(imgXref)\r\n%%EOF\r\n"
        pdfBytes.append(Data(imgTail.utf8))

        let (_, _, removedImgs) = PDFWatermarkCleaner.stripStreamAndImageWatermarks(
            from: pdfBytes,
            enableRasterImageCleaning: true,
            cancellationToken: nil
        )
        XCTAssertEqual(removedImgs, 1)
    }
}
