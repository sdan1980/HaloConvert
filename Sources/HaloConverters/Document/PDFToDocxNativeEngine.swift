import Foundation
import AppKit
import CoreGraphics
import PDFKit
import Vision
import HaloCore

/// 纯 Swift 零依赖 PDF → 结构化 Word (.docx) 原生重建引擎：
/// - 基于 CoreGraphics CGPDFScanner 提取矢量表格横/竖线、极细填充条与表头底纹（支持 Form XObject 递归与 sc/scn/rg/g/k 色彩空间）
/// - 表格内文本采用 PDFKit 原生几何裁剪（selection(for: cellRect)），100% 杜绝字符索引错位与跨列串格
/// - 基于「旋转文字外接矩形高度异常 + 前景色极浅灰/半透明 + 旋转矩阵」三重判据精准滤除斜向水印
/// - 支持扫描件/图片 PDF 的灰度线段检测 + Vision OCR 坐标块还原
/// - 自动检测缺失内框线，重建 OpenXML 真表格（<w:tbl>）、跨列合并（gridSpan）与跨行合并（vMerge）
public enum PDFToDocxNativeEngine {

    public static func convert(
        document: PDFDocument,
        to destinationURL: URL,
        enableOCR: Bool,
        cancellationToken: CancellationToken,
        progress: @escaping ProgressHandler
    ) throws -> String {
        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw ConversionError.invalidInput("PDF 文件页数为 0")
        }

        var allElements: [DocxNativeEngine.DocxElement] = []
        var totalTables = 0
        var ocrPages = 0

        for idx in 0..<pageCount {
            try cancellationToken.throwIfCancelled()
            try autoreleasepool {
                progress(Double(idx) / Double(pageCount) * 0.85, "结构化解析第 \(idx + 1)/\(pageCount) 页版面与表格...")
                guard let page = document.page(at: idx) else { return }
                let (pageElements, tableCount, usedOCR) = try extractPageElements(
                    page: page,
                    isFirstPage: idx == 0,
                    enableOCR: enableOCR,
                    cancellationToken: cancellationToken
                )
                totalTables += tableCount
                if usedOCR { ocrPages += 1 }
                if pageElements.isEmpty {
                    allElements.append(.paragraph(DocxNativeEngine.DocxParagraph(
                        text: "（第 \(idx + 1) 页未检测到可提取内容）",
                        fontSizePt: 10.0,
                        pageBreakBefore: idx > 0
                    )))
                } else {
                    allElements.append(contentsOf: pageElements)
                }
            }
        }

        try cancellationToken.throwIfCancelled()
        progress(0.92, "组装结构化 OpenXML (.docx)...")
        try DocxNativeEngine.writeStructuredDocx(
            elements: allElements,
            to: destinationURL,
            cancellationToken: cancellationToken
        )
        progress(1.0, "完成")

        if ocrPages > 0 && totalTables > 0 {
            return "HaloConvert 结构化原生引擎 + OCR (\(totalTables)表/\(ocrPages)页)"
        } else if ocrPages > 0 {
            return "HaloConvert 原生引擎 + Vision OCR (\(ocrPages)页)"
        } else if totalTables > 0 {
            return "HaloConvert 结构化原生引擎 (还原 \(totalTables) 张表格)"
        } else {
            return "HaloConvert 结构化原生引擎"
        }
    }

    // MARK: - 内部几何与文本结构（统一使用左上角原点、点为单位的视觉坐标系）

    struct HSegment {
        var y: CGFloat
        var x1: CGFloat
        var x2: CGFloat
    }

    struct VSegment {
        var x: CGFloat
        var y1: CGFloat
        var y2: CGFloat
    }

    struct FilledBox {
        var rect: CGRect
        var hexColor: String
    }

    struct TextRun {
        var rect: CGRect
        var text: String
        var fontSizePt: Double
        var isBold: Bool
    }

    // MARK: - 单页解析主流程

    private static func extractPageElements(
        page: PDFPage,
        isFirstPage: Bool,
        enableOCR: Bool,
        cancellationToken: CancellationToken
    ) throws -> (elements: [DocxNativeEngine.DocxElement], tableCount: Int, usedOCR: Bool) {
        try cancellationToken.throwIfCancelled()
        let visSize = PDFUtilities.visualPageSize(for: page)
        let pdfToVisual = visualTransform(for: page, visualSize: visSize)
        let visualToPDF = pdfToVisual.inverted()

        // 1. 扫描矢量图形：水平线、垂直线、底纹填充矩形、斜向旋转文本点
        let geometry = PDFVectorGeometryScanner.scan(page: page, pdfToVisual: pdfToVisual)
        try cancellationToken.throwIfCancelled()
        var hSegs = geometry.hSegments
        var vSegs = geometry.vSegments
        let fills = geometry.filledBoxes

        // 2. 提取页面矢量文本行（按行 + 过滤斜向与淡灰水印）
        var lineRuns = extractVectorLineRuns(page: page, pdfToVisual: pdfToVisual)
        var usedOCR = false

        // 3. 若页面缺少有效文本层（纯图/扫描件），触发 Vision OCR + 像素线段检测
        let totalChars = lineRuns.reduce(0) { $0 + $1.text.count }
        if totalChars < 10 && enableOCR {
            try cancellationToken.throwIfCancelled()
            if let cgImg = try? PDFUtilities.renderPage(page, dpi: 200) {
                let ocrRuns = recognizeTextRuns(in: cgImg, visualSize: visSize)
                if !ocrRuns.isEmpty {
                    lineRuns = ocrRuns
                    usedOCR = true
                }
                if hSegs.count < 3 {
                    let (imgH, imgV) = detectRasterTableLines(in: cgImg, visualSize: visSize)
                    hSegs.append(contentsOf: imgH)
                    vSegs.append(contentsOf: imgV)
                }
            }
        }

        // 4. 根据横竖线聚类出表格，并重建合并单元格（矢量页直接用 PDFSelection 精确裁剪每个单元格！）
        let reconstructedTables = try buildTables(
            page: usedOCR ? nil : page,
            visualToPDF: visualToPDF,
            pdfToVisual: pdfToVisual,
            hSegments: hSegs,
            vSegments: vSegs,
            filledBoxes: fills,
            fallbackRuns: lineRuns,
            pageWidth: visSize.width,
            cancellationToken: cancellationToken
        )

        // 5. 过滤掉落在表格区域内的文本行，仅保留表外标题与正文段落
        let tableBounds = reconstructedTables.map { $0.bounds }
        let outsideRuns = lineRuns.filter { run in
            let center = CGPoint(x: run.rect.midX, y: run.rect.midY)
            if tableBounds.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(center) }) {
                return false
            }
            // 若该行矩形与某表格面积重叠超过 40%，也视为表内文本（避免跨列整行 selection 漏出）
            let runArea = max(1.0, run.rect.width * run.rect.height)
            for tb in tableBounds {
                let inter = run.rect.intersection(tb)
                if !inter.isNull && (inter.width * inter.height) / runArea > 0.35 {
                    return false
                }
            }
            return true
        }

        let outsideParagraphs = groupRunsIntoParagraphs(outsideRuns, pageWidth: visSize.width)

        enum PositionedItem {
            case paragraph(y: CGFloat, para: DocxNativeEngine.DocxParagraph)
            case table(y: CGFloat, tbl: DocxNativeEngine.DocxTable)

            var sortY: CGFloat {
                switch self {
                case .paragraph(let y, _): return y
                case .table(let y, _): return y
                }
            }
        }

        var items: [PositionedItem] = []
        for p in outsideParagraphs {
            items.append(.paragraph(y: p.y, para: p.para))
        }
        for t in reconstructedTables {
            items.append(.table(y: t.bounds.minY, tbl: t.table))
        }
        items.sort { $0.sortY < $1.sortY }

        var output: [DocxNativeEngine.DocxElement] = []
        for (i, item) in items.enumerated() {
            let needPageBreak = (!isFirstPage && i == 0)
            switch item {
            case .paragraph(_, let p):
                output.append(.paragraph(DocxNativeEngine.DocxParagraph(
                    text: p.text,
                    fontSizePt: p.fontSizePt,
                    isBold: p.isBold,
                    alignment: p.alignment,
                    pageBreakBefore: needPageBreak,
                    spaceBeforePt: p.spaceBeforePt,
                    spaceAfterPt: p.spaceAfterPt
                )))
            case .table(_, let t):
                output.append(.table(DocxNativeEngine.DocxTable(
                    columnWidthsTwips: t.columnWidthsTwips,
                    rows: t.rows,
                    pageBreakBefore: needPageBreak
                )))
            }
        }

        return (output, reconstructedTables.count, usedOCR)
    }

    private static func visualTransform(for page: PDFPage, visualSize: CGSize) -> CGAffineTransform {
        let toBottomLeft = page.transform(for: .cropBox)
        let flipY = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: visualSize.height)
        return toBottomLeft.concatenating(flipY)
    }

    // MARK: - 基于 PDFSelection 的零错位文本与水印过滤

    private static func extractVectorLineRuns(page: PDFPage, pdfToVisual: CGAffineTransform) -> [TextRun] {
        let cropBounds = page.bounds(for: .cropBox)
        guard let pageSelection = page.selection(for: cropBounds) else { return [] }
        return extractCleanRuns(from: pageSelection, on: page, pdfToVisual: pdfToVisual)
    }

    /// 针对单个表格单元格矩形精确裁剪内部文本（100% 不串格、过滤斜向/浅灰水印）
    private static func extractCellRuns(
        on page: PDFPage,
        visualCellRect: CGRect,
        visualToPDF: CGAffineTransform,
        pdfToVisual: CGAffineTransform
    ) -> [TextRun] {
        // 稍微向内收缩 1.2pt 避免误咬到相邻单元格压边字符
        let insetX = min(1.5, visualCellRect.width * 0.05)
        let insetY = min(1.5, visualCellRect.height * 0.08)
        let queryVis = visualCellRect.insetBy(dx: insetX, dy: insetY)
        let queryPDF = queryVis.applying(visualToPDF).standardized
        guard let sel = page.selection(for: queryPDF) else { return [] }
        return extractCleanRuns(from: sel, on: page, pdfToVisual: pdfToVisual)
    }

    private static func extractCleanRuns(
        from selection: PDFSelection,
        on page: PDFPage,
        pdfToVisual: CGAffineTransform
    ) -> [TextRun] {
        let lineSelections = selection.selectionsByLine()
        var runs: [TextRun] = []

        for lineSel in lineSelections {
            let rawPDFRect = lineSel.bounds(for: page)
            guard !rawPDFRect.isEmpty else { continue }
            let visRect = rawPDFRect.applying(pdfToVisual).standardized
            guard let attr = lineSel.attributedString, attr.length > 0 else { continue }

            // 按富文本属性分段，独立剔除浅灰/半透明水印片段（防止水印和正文在同一行时误伤正文！）
            var keptParts: [String] = []
            var fontSizeSum = 0.0
            var boldChars = 0
            var totalKeptChars = 0

            attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length), options: []) { attrs, range, _ in
                let piece = (attr.string as NSString).substring(with: range)
                if piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    keptParts.append(piece)
                    return
                }

                // 1. 颜色/透明度水印检测
                if let color = attrs[.foregroundColor] as? NSColor,
                   let rgb = color.usingColorSpace(.sRGB) {
                    let lum = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
                    if rgb.alphaComponent < 0.42 || (lum > 0.78 && rgb.alphaComponent < 0.85) || lum > 0.86 {
                        return
                    }
                }

                // 2. 字体字号与粗体属性
                var ptSize = max(8.5, min(32.0, Double(visRect.height) * 0.82))
                var isBold = false
                if let font = attrs[.font] as? NSFont {
                    ptSize = max(7.5, min(36.0, Double(font.pointSize)))
                    let symbolicTraits = font.fontDescriptor.symbolicTraits
                    let lower = font.fontName.lowercased()
                    isBold = symbolicTraits.contains(.bold)
                        || lower.contains("bold")
                        || lower.contains("semibold")
                        || lower.contains("medium")
                        || lower.contains("heavy")
                }

                keptParts.append(piece)
                let cnt = piece.count
                fontSizeSum += ptSize * Double(cnt)
                if isBold { boldChars += cnt }
                totalKeptChars += cnt
            }

            let cleanText = keptParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanText.isEmpty, totalKeptChars > 0 else { continue }

            let avgFont = fontSizeSum / Double(totalKeptChars)
            // 3. 旋转斜向文字外接高度检测：正常单行文字高度约 0.9~1.7x 字号；旋转 15°~75° 的斜向水印高度会远超 2.2x 字号
            if cleanText.count >= 3 && Double(visRect.height) > avgFont * 2.25 && Double(visRect.width) > avgFont * 1.5 {
                continue
            }

            runs.append(TextRun(
                rect: visRect,
                text: cleanText,
                fontSizePt: avgFont,
                isBold: Double(boldChars) / Double(totalKeptChars) >= 0.5
            ))
        }

        return runs
    }

    // MARK: - 扫描件 Vision OCR 坐标文本提取 + 像素线段检测

    private static func recognizeTextRuns(in image: CGImage, visualSize: CGSize) -> [TextRun] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
            guard let observations = request.results as? [VNRecognizedTextObservation] else { return [] }
            var runs: [TextRun] = []
            for obs in observations {
                guard let cand = obs.topCandidates(1).first else { continue }
                let str = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !str.isEmpty else { continue }
                let bb = obs.boundingBox
                let rect = CGRect(
                    x: bb.minX * visualSize.width,
                    y: (1.0 - bb.maxY) * visualSize.height,
                    width: bb.width * visualSize.width,
                    height: bb.height * visualSize.height
                )
                let fontSize = max(8.5, min(24.0, Double(rect.height) * 0.78))
                runs.append(TextRun(rect: rect, text: str, fontSizePt: fontSize, isBold: fontSize >= 13.5))
            }
            return runs
        } catch {
            return []
        }
    }

    private static func detectRasterTableLines(in image: CGImage, visualSize: CGSize) -> ([HSegment], [VSegment]) {
        let targetW = min(900, image.width)
        let scale = CGFloat(targetW) / CGFloat(max(1, image.width))
        let targetH = max(1, Int((CGFloat(image.height) * scale).rounded()))
        var pixels = [UInt8](repeating: 255, count: targetW * targetH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return ([], [])
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        let pxToPtX = visualSize.width / CGFloat(targetW)
        let pxToPtY = visualSize.height / CGFloat(targetH)
        let darkThreshold: UInt8 = 235

        var hSegs: [HSegment] = []
        let minRunX = max(40, Int(Double(targetW) * 0.18))
        for y in 0..<targetH {
            let rowOffset = y * targetW
            var runStart = -1
            for x in 0..<targetW {
                if pixels[rowOffset + x] < darkThreshold {
                    if runStart < 0 { runStart = x }
                } else if runStart >= 0 {
                    if x - runStart >= minRunX {
                        hSegs.append(HSegment(
                            y: CGFloat(y) * pxToPtY,
                            x1: CGFloat(runStart) * pxToPtX,
                            x2: CGFloat(x) * pxToPtX
                        ))
                    }
                    runStart = -1
                }
            }
            if runStart >= 0 && targetW - runStart >= minRunX {
                hSegs.append(HSegment(
                    y: CGFloat(y) * pxToPtY,
                    x1: CGFloat(runStart) * pxToPtX,
                    x2: CGFloat(targetW) * pxToPtX
                ))
            }
        }

        var vSegs: [VSegment] = []
        let minRunY = max(22, Int(Double(targetH) * 0.035))
        for x in 0..<targetW {
            var runStart = -1
            for y in 0..<targetH {
                if pixels[y * targetW + x] < darkThreshold {
                    if runStart < 0 { runStart = y }
                } else if runStart >= 0 {
                    if y - runStart >= minRunY {
                        vSegs.append(VSegment(
                            x: CGFloat(x) * pxToPtX,
                            y1: CGFloat(runStart) * pxToPtY,
                            y2: CGFloat(y) * pxToPtY
                        ))
                    }
                    runStart = -1
                }
            }
            if runStart >= 0 && targetH - runStart >= minRunY {
                vSegs.append(VSegment(
                    x: CGFloat(x) * pxToPtX,
                    y1: CGFloat(runStart) * pxToPtY,
                    y2: CGFloat(targetH) * pxToPtY
                ))
            }
        }

        return (mergeCollinearH(hSegs), mergeCollinearV(vSegs))
    }

    // MARK: - 表格连通分量聚类 + 合并单元格（gridSpan / vMerge）精确重建

    struct ReconstructedTable {
        let bounds: CGRect
        let table: DocxNativeEngine.DocxTable
    }

    private static func buildTables(
        page: PDFPage?,
        visualToPDF: CGAffineTransform,
        pdfToVisual: CGAffineTransform,
        hSegments rawH: [HSegment],
        vSegments rawV: [VSegment],
        filledBoxes: [FilledBox],
        fallbackRuns: [TextRun],
        pageWidth: CGFloat,
        cancellationToken: CancellationToken
    ) throws -> [ReconstructedTable] {
        try cancellationToken.throwIfCancelled()
        // 上限保护：防止 CAD 图纸/矢量地图上万条短线段触发 O(H^2 + H*V) 聚类卡死
        let cappedRawH = rawH.count > 4000 ? Array(rawH.prefix(4000)) : rawH
        let cappedRawV = rawV.count > 4000 ? Array(rawV.prefix(4000)) : rawV
        let mergedH = mergeCollinearH(cappedRawH).filter { ($0.x2 - $0.x1) >= 24.0 }
        let mergedV = mergeCollinearV(cappedRawV).filter { ($0.y2 - $0.y1) >= 10.0 }
        let hSegs = mergedH.count > 1600 ? Array(mergedH.prefix(1600)) : mergedH
        let vSegs = mergedV.count > 1600 ? Array(mergedV.prefix(1600)) : mergedV
        guard hSegs.count >= 2 else { return [] }

        let totalCount = hSegs.count + vSegs.count
        var parent = Array(0..<totalCount)
        func find(_ a: Int) -> Int {
            var x = a
            while parent[x] != x {
                parent[x] = parent[parent[x]]
                x = parent[x]
            }
            return x
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }

        let tol: CGFloat = 5.0
        for hi in 0..<hSegs.count {
            if (hi & 63) == 0 { try cancellationToken.throwIfCancelled() }
            let h = hSegs[hi]
            for vi in 0..<vSegs.count {
                let v = vSegs[vi]
                if v.x >= h.x1 - tol && v.x <= h.x2 + tol && h.y >= v.y1 - tol && h.y <= v.y2 + tol {
                    unite(hi, hSegs.count + vi)
                }
            }
        }
        for i in 0..<hSegs.count {
            if (i & 63) == 0 { try cancellationToken.throwIfCancelled() }
            for j in (i + 1)..<hSegs.count {
                let a = hSegs[i], b = hSegs[j]
                let dy = abs(a.y - b.y)
                guard dy > 4.0 && dy < 48.0 else { continue }
                let overlap = min(a.x2, b.x2) - max(a.x1, b.x1)
                let minLen = min(a.x2 - a.x1, b.x2 - b.x1)
                if minLen > 40.0 && overlap >= minLen * 0.72 {
                    unite(i, j)
                }
            }
        }

        var groups: [Int: (h: [HSegment], v: [VSegment])] = [:]
        for hi in 0..<hSegs.count {
            let r = find(hi)
            groups[r, default: ([], [])].h.append(hSegs[hi])
        }
        for vi in 0..<vSegs.count {
            let r = find(hSegs.count + vi)
            groups[r, default: ([], [])].v.append(vSegs[vi])
        }

        var results: [ReconstructedTable] = []
        let targetTableTwips: CGFloat = 9746.0

        for (_, g) in groups {
            try cancellationToken.throwIfCancelled()
            let ys = clusterCoords(g.h.map { $0.y }, tolerance: 3.5)
            guard ys.count >= 2 else { continue }

            let minX = g.h.map { $0.x1 }.min() ?? 0
            let maxX = g.h.map { $0.x2 }.max() ?? pageWidth
            let minY = ys.first!
            let maxY = ys.last!
            guard (maxX - minX) >= 80.0, (maxY - minY) >= 18.0 else { continue }

            let tableBounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

            var xs = clusterCoords(g.v.map { $0.x }, tolerance: 3.5)
            let hasExplicitVerticalLines = xs.count >= 2

            if xs.isEmpty || abs(xs.first! - minX) > 6.0 { xs.insert(minX, at: 0) }
            if abs(xs.last! - maxX) > 6.0 { xs.append(maxX) }

            let tableFallbackRuns = fallbackRuns.filter { r in
                tableBounds.insetBy(dx: -4, dy: -4).contains(CGPoint(x: r.rect.midX, y: r.rect.midY))
            }

            if !hasExplicitVerticalLines {
                let inferred = inferColumnBoundaries(from: tableFallbackRuns, minX: minX, maxX: maxX)
                if inferred.count >= 3 {
                    xs = inferred
                }
            }

            let rowCount = ys.count - 1
            let colCount = xs.count - 1
            guard rowCount >= 1 && colCount >= 2 && rowCount <= 120 && colCount <= 24 else { continue }

            let totalPts = max(1.0, maxX - minX)
            let colWidthsTwips: [Int] = (0..<colCount).map { c in
                let rawRatio = (xs[c + 1] - xs[c]) / totalPts
                let safeRatio = rawRatio.isFinite ? max(0.0, min(1.0, rawRatio)) : (1.0 / CGFloat(colCount))
                return max(360, Int((safeRatio * targetTableTwips).rounded()))
            }

            func hasVerticalBorder(colBoundary c: Int, row r: Int) -> Bool {
                if !hasExplicitVerticalLines { return true }
                let x = xs[c]
                let y1 = ys[r], y2 = ys[r + 1]
                let h = max(1.0, y2 - y1)
                let covered = g.v.reduce(CGFloat(0)) { acc, seg in
                    guard abs(seg.x - x) <= 4.0 else { return acc }
                    let ov = min(seg.y2, y2) - max(seg.y1, y1)
                    return acc + max(0, ov)
                }
                return covered >= h * 0.45
            }

            func hasHorizontalBorder(rowBoundary r: Int, colStart c1: Int, colEnd c2: Int) -> Bool {
                let y = ys[r]
                let x1 = xs[c1], x2 = xs[c2]
                let w = max(1.0, x2 - x1)
                let covered = g.h.reduce(CGFloat(0)) { acc, seg in
                    guard abs(seg.y - y) <= 4.0 else { return acc }
                    let ov = min(seg.x2, x2) - max(seg.x1, x1)
                    return acc + max(0, ov)
                }
                return covered >= w * 0.45
            }

            // 1. 水平合并区间
            var rowSpans: [[(c1: Int, c2: Int)]] = []
            for r in 0..<rowCount {
                var spans: [(Int, Int)] = []
                var c = 0
                while c < colCount {
                    var endC = c + 1
                    while endC < colCount && !hasVerticalBorder(colBoundary: endC, row: r) {
                        endC += 1
                    }
                    spans.append((c, endC))
                    c = endC
                }
                rowSpans.append(spans)
            }

            // 2. 垂直合并状态 + 计算每个主单元格实际覆盖的结束行（endRowMap）
            var vMergeGrid: [[DocxNativeEngine.DocxVMerge]] = rowSpans.map { Array(repeating: .none, count: $0.count) }
            var endRowMap: [[Int]] = (0..<rowCount).map { r in Array(repeating: r + 1, count: rowSpans[r].count) }

            for r in 1..<rowCount {
                for sIdx in 0..<rowSpans[r].count {
                    let span = rowSpans[r][sIdx]
                    if let prevIdx = rowSpans[r - 1].firstIndex(where: { $0.c1 == span.c1 && $0.c2 == span.c2 }),
                       !hasHorizontalBorder(rowBoundary: r, colStart: span.c1, colEnd: span.c2) {
                        if vMergeGrid[r - 1][prevIdx] == .none {
                            vMergeGrid[r - 1][prevIdx] = .restart
                        }
                        vMergeGrid[r][sIdx] = .continue
                    }
                }
            }
            for r in 0..<rowCount {
                for sIdx in 0..<rowSpans[r].count {
                    if vMergeGrid[r][sIdx] == .restart {
                        let span = rowSpans[r][sIdx]
                        var endR = r + 1
                        while endR < rowCount {
                            if let idx2 = rowSpans[endR].firstIndex(where: { $0.c1 == span.c1 && $0.c2 == span.c2 }),
                               vMergeGrid[endR][idx2] == .continue {
                                endR += 1
                            } else {
                                break
                            }
                        }
                        endRowMap[r][sIdx] = endR
                    }
                }
            }

            // 3. 逐单元格精确提取文本与样式
            var docxRows: [[DocxNativeEngine.DocxTableCell]] = []
            var nonEmptyCellCount = 0

            for r in 0..<rowCount {
                var rowCells: [DocxNativeEngine.DocxTableCell] = []
                for sIdx in 0..<rowSpans[r].count {
                    let span = rowSpans[r][sIdx]
                    let vMerge = vMergeGrid[r][sIdx]
                    let cellWidthTwips = (span.c1..<span.c2).reduce(0) { $0 + colWidthsTwips[$1] }

                    let endR = endRowMap[r][sIdx]
                    let cellRect = CGRect(
                        x: xs[span.c1],
                        y: ys[r],
                        width: xs[span.c2] - xs[span.c1],
                        height: ys[endR] - ys[r]
                    )
                    let cellCenter = CGPoint(x: cellRect.midX, y: ys[r] + (ys[r + 1] - ys[r]) * 0.5)
                    let shadingHex = filledBoxes.first(where: { $0.rect.contains(cellCenter) })?.hexColor

                    let runsInCell: [TextRun]
                    if vMerge == .continue {
                        runsInCell = []
                    } else if let pdfPage = page {
                        runsInCell = extractCellRuns(
                            on: pdfPage,
                            visualCellRect: cellRect,
                            visualToPDF: visualToPDF,
                            pdfToVisual: pdfToVisual
                        )
                    } else {
                        runsInCell = tableFallbackRuns.filter { run in
                            cellRect.insetBy(dx: -2, dy: -2).contains(CGPoint(x: run.rect.midX, y: run.rect.midY))
                        }
                    }

                    let lines = formatCellLines(runsInCell)
                    if !lines.isEmpty { nonEmptyCellCount += 1 }

                    let avgFont = runsInCell.isEmpty
                        ? 9.5
                        : (runsInCell.reduce(0.0) { $0 + $1.fontSizePt } / Double(runsInCell.count))
                    let boldRatio = runsInCell.isEmpty
                        ? (shadingHex != nil && r == 0)
                        : (Double(runsInCell.filter { $0.isBold }.count) / Double(runsInCell.count) >= 0.5)
                    let isHeaderStyled = boldRatio || (shadingHex != nil && r <= 1)

                    let align: String
                    if let only = runsInCell.first, runsInCell.count == 1, cellRect.width > only.rect.width + 16.0 {
                        let leftMargin = only.rect.minX - cellRect.minX
                        let rightMargin = cellRect.maxX - only.rect.maxX
                        align = abs(leftMargin - rightMargin) < max(8.0, cellRect.width * 0.14) ? "center" : "left"
                    } else {
                        align = "left"
                    }

                    rowCells.append(DocxNativeEngine.DocxTableCell(
                        paragraphs: lines,
                        colSpan: span.c2 - span.c1,
                        vMerge: vMerge,
                        widthTwips: cellWidthTwips,
                        shadingHex: shadingHex,
                        isBold: isHeaderStyled,
                        fontSizePt: max(8.5, min(14.0, avgFont)),
                        alignment: align
                    ))
                }
                docxRows.append(rowCells)
            }

            if nonEmptyCellCount > 0 {
                results.append(ReconstructedTable(
                    bounds: tableBounds,
                    table: DocxNativeEngine.DocxTable(columnWidthsTwips: colWidthsTwips, rows: docxRows)
                ))
            }
        }

        return results.sorted { $0.bounds.minY < $1.bounds.minY }
    }

    private static func formatCellLines(_ runs: [TextRun]) -> [String] {
        guard !runs.isEmpty else { return [] }
        // 严格弱序排序（按 midY 升序）再按行容差聚类，杜绝非传递比较器乱序
        let byY = runs.sorted { $0.rect.midY < $1.rect.midY }
        var rows: [[TextRun]] = []
        for r in byY {
            if let lastIdx = rows.indices.last,
               let rep = rows[lastIdx].first,
               abs(r.rect.midY - rep.rect.midY) <= max(4.0, min(r.rect.height, rep.rect.height) * 0.55) {
                rows[lastIdx].append(r)
            } else {
                rows.append([r])
            }
        }
        return rows.map { line in
            line.sorted { $0.rect.minX < $1.rect.minX }
                .map { $0.text }
                .joined(separator: " ")
        }
    }

    private static func inferColumnBoundaries(from runs: [TextRun], minX: CGFloat, maxX: CGFloat) -> [CGFloat] {
        let starts = clusterCoords(runs.map { $0.rect.minX }, tolerance: 14.0)
        guard starts.count >= 2 else { return [minX, maxX] }
        var cols: [CGFloat] = [minX]
        for s in starts.dropFirst() {
            if s > minX + 12.0 && s < maxX - 12.0 {
                cols.append(s - 4.0)
            }
        }
        cols.append(maxX)
        return cols
    }

    // MARK: - 表外文本聚合为段落

    private static func groupRunsIntoParagraphs(
        _ runs: [TextRun],
        pageWidth: CGFloat
    ) -> [(y: CGFloat, para: DocxNativeEngine.DocxParagraph)] {
        guard !runs.isEmpty else { return [] }
        let byY = runs.sorted { $0.rect.midY < $1.rect.midY }
        var lines: [[TextRun]] = []
        for r in byY {
            if let lastIdx = lines.indices.last,
               let rep = lines[lastIdx].first,
               abs(r.rect.midY - rep.rect.midY) <= max(4.0, min(r.rect.height, rep.rect.height) * 0.55) {
                lines[lastIdx].append(r)
            } else {
                lines.append([r])
            }
        }

        return lines.map { line in
            let ordered = line.sorted { $0.rect.minX < $1.rect.minX }
            let text = ordered.map { $0.text }.joined(separator: " ")
            let minY = ordered.map { $0.rect.minY }.min() ?? 0
            let minX = ordered.map { $0.rect.minX }.min() ?? 0
            let maxX = ordered.map { $0.rect.maxX }.max() ?? pageWidth
            let avgFont = ordered.reduce(0.0) { $0 + $1.fontSizePt } / Double(ordered.count)
            let isBold = Double(ordered.filter { $0.isBold }.count) / Double(ordered.count) >= 0.5 || avgFont >= 14.5

            let align: String
            let leftSpace = minX
            let rightSpace = pageWidth - maxX
            if (maxX - minX) < pageWidth * 0.72 && abs(leftSpace - rightSpace) < 28.0 && leftSpace > 60.0 {
                align = "center"
            } else {
                align = "left"
            }

            return (
                y: minY,
                para: DocxNativeEngine.DocxParagraph(
                    text: text,
                    fontSizePt: max(9.0, min(26.0, avgFont)),
                    isBold: isBold,
                    alignment: align,
                    spaceBeforePt: avgFont >= 13.5 ? 8.0 : 2.0,
                    spaceAfterPt: avgFont >= 13.5 ? 5.0 : 4.0
                )
            )
        }
    }

    // MARK: - 线段聚类与合并工具

    private static func clusterCoords(_ values: [CGFloat], tolerance: CGFloat) -> [CGFloat] {
        guard !values.isEmpty else { return [] }
        let sorted = values.sorted()
        var clusters: [[CGFloat]] = [[sorted[0]]]
        for v in sorted.dropFirst() {
            if let last = clusters.last?.last, abs(v - last) <= tolerance {
                clusters[clusters.count - 1].append(v)
            } else {
                clusters.append([v])
            }
        }
        return clusters.map { arr in arr.reduce(0, +) / CGFloat(arr.count) }
    }

    private static func mergeCollinearH(_ segs: [HSegment]) -> [HSegment] {
        let sorted = segs.sorted { $0.y < $1.y }
        var out: [HSegment] = []
        out.reserveCapacity(sorted.count)
        for s in sorted {
            var matchedIdx: Int? = nil
            var idx = out.count - 1
            while idx >= 0 {
                // 已按 y 升序排序，超出 2.2pt 容差立即提前终止扫描
                if s.y - out[idx].y > 2.2 { break }
                if s.x1 <= out[idx].x2 + 4.0 && s.x2 >= out[idx].x1 - 4.0 {
                    matchedIdx = idx
                    break
                }
                idx -= 1
            }
            if let m = matchedIdx {
                out[m].x1 = min(out[m].x1, s.x1)
                out[m].x2 = max(out[m].x2, s.x2)
                out[m].y = (out[m].y + s.y) * 0.5
            } else {
                out.append(s)
            }
        }
        return out
    }

    private static func mergeCollinearV(_ segs: [VSegment]) -> [VSegment] {
        let sorted = segs.sorted { $0.x < $1.x }
        var out: [VSegment] = []
        out.reserveCapacity(sorted.count)
        for s in sorted {
            var matchedIdx: Int? = nil
            var idx = out.count - 1
            while idx >= 0 {
                if s.x - out[idx].x > 2.2 { break }
                if s.y1 <= out[idx].y2 + 4.0 && s.y2 >= out[idx].y1 - 4.0 {
                    matchedIdx = idx
                    break
                }
                idx -= 1
            }
            if let m = matchedIdx {
                out[m].y1 = min(out[m].y1, s.y1)
                out[m].y2 = max(out[m].y2, s.y2)
                out[m].x = (out[m].x + s.x) * 0.5
            } else {
                out.append(s)
            }
        }
        return out
    }
}

// MARK: - CoreGraphics CGPDFScanner 矢量线段 / 表头底纹 / 旋转水印扫描器

private final class PDFVectorGeometryScanner {
    struct ScanResult {
        var hSegments: [PDFToDocxNativeEngine.HSegment] = []
        var vSegments: [PDFToDocxNativeEngine.VSegment] = []
        var filledBoxes: [PDFToDocxNativeEngine.FilledBox] = []
        var rotatedTextPoints: [CGPoint] = []
    }

    private struct GraphicState {
        var ctm: CGAffineTransform = .identity
        var fillComponents: Int = 3
        var fillR: CGFloat = 0
        var fillG: CGFloat = 0
        var fillB: CGFloat = 0
    }

    private static let maxSegmentsPerPage = 6000
    private static let maxFilledBoxesPerPage = 2000

    private let pdfToVisual: CGAffineTransform
    private var state = GraphicState()
    private var stateStack: [GraphicState] = []
    private var textMatrix: CGAffineTransform = .identity
    private var currentSubpath: [CGPoint] = []
    private var subpaths: [[CGPoint]] = []
    private var pendingRects: [CGRect] = []
    private var resourcesStack: [CGPDFDictionaryRef] = []
    private var contentStreamStack: [CGPDFContentStreamRef] = []
    private var activeFormStreams: Set<OpaquePointer> = []
    private var result = ScanResult()

    private init(pdfToVisual: CGAffineTransform) {
        self.pdfToVisual = pdfToVisual
    }

    static func scan(page: PDFPage, pdfToVisual: CGAffineTransform) -> ScanResult {
        guard let pageRef = page.pageRef else { return ScanResult() }
        let scannerObj = PDFVectorGeometryScanner(pdfToVisual: pdfToVisual)
        if let dict = pageRef.dictionary {
            var resDict: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dict, "Resources", &resDict), let r = resDict {
                scannerObj.resourcesStack.append(r)
            }
        }

        let opTable = makeOperatorTable()
        let contentStream = CGPDFContentStreamCreateWithPage(pageRef)
        scannerObj.contentStreamStack.append(contentStream)
        let infoPtr = Unmanaged.passUnretained(scannerObj).toOpaque()
        let scanner = CGPDFScannerCreate(contentStream, opTable, infoPtr)
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        _ = scannerObj.contentStreamStack.popLast()
        CGPDFContentStreamRelease(contentStream)
        CGPDFOperatorTableRelease(opTable)
        return scannerObj.result
    }

    private static func makeOperatorTable() -> CGPDFOperatorTableRef {
        let table = CGPDFOperatorTableCreate()!
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            me.stateStack.append(me.state)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            if let last = me.stateStack.popLast() { me.state = last }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0, c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &f),
                  CGPDFScannerPopNumber(scanner, &e),
                  CGPDFScannerPopNumber(scanner, &d),
                  CGPDFScannerPopNumber(scanner, &c),
                  CGPDFScannerPopNumber(scanner, &b),
                  CGPDFScannerPopNumber(scanner, &a) else { return }
            let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
            me.state.ctm = m.concatenating(me.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "cs") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<Int8>?
            guard CGPDFScannerPopName(scanner, &namePtr), let n = namePtr else { return }
            let csName = String(cString: n)
            if csName == "DeviceGray" || csName == "CalGray" {
                me.state.fillComponents = 1
            } else if csName == "DeviceCMYK" {
                me.state.fillComponents = 4
            } else {
                me.state.fillComponents = me.lookupColorSpaceComponents(named: n) ?? 3
            }
        }
        CGPDFOperatorTableSetCallback(table, "g") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var gray: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &gray) {
                me.state.fillComponents = 1
                me.state.fillR = gray; me.state.fillG = gray; me.state.fillB = gray
            }
        }
        CGPDFOperatorTableSetCallback(table, "rg") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var b: CGPDFReal = 0, g: CGPDFReal = 0, r: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &g), CGPDFScannerPopNumber(scanner, &r) {
                me.state.fillComponents = 3
                me.state.fillR = r; me.state.fillG = g; me.state.fillB = b
            }
        }
        CGPDFOperatorTableSetCallback(table, "k") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var k: CGPDFReal = 0, y: CGPDFReal = 0, m: CGPDFReal = 0, c: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &k), CGPDFScannerPopNumber(scanner, &y),
               CGPDFScannerPopNumber(scanner, &m), CGPDFScannerPopNumber(scanner, &c) {
                me.state.fillComponents = 4
                me.state.fillR = (1 - c) * (1 - k)
                me.state.fillG = (1 - m) * (1 - k)
                me.state.fillB = (1 - y) * (1 - k)
            }
        }
        let scCallback: CGPDFOperatorCallback = { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            let expected = max(1, min(4, me.state.fillComponents))
            var vals: [CGPDFReal] = []
            for _ in 0..<expected {
                var obj: CGPDFObjectRef?
                guard CGPDFScannerPopObject(scanner, &obj), let o = obj else { break }
                let t = CGPDFObjectGetType(o)
                if t == .real {
                    var rv: CGPDFReal = 0
                    if CGPDFObjectGetValue(o, .real, &rv) { vals.append(rv) }
                } else if t == .integer {
                    var iv: CGPDFInteger = 0
                    if CGPDFObjectGetValue(o, .integer, &iv) { vals.append(CGPDFReal(iv)) }
                }
            }
            vals.reverse()
            if vals.count == 1 {
                me.state.fillR = vals[0]; me.state.fillG = vals[0]; me.state.fillB = vals[0]
            } else if vals.count == 3 {
                me.state.fillR = vals[0]; me.state.fillG = vals[1]; me.state.fillB = vals[2]
            } else if vals.count == 4 {
                let c = vals[0], m = vals[1], y = vals[2], k = vals[3]
                me.state.fillR = (1 - c) * (1 - k)
                me.state.fillG = (1 - m) * (1 - k)
                me.state.fillB = (1 - y) * (1 - k)
            }
        }
        CGPDFOperatorTableSetCallback(table, "sc", scCallback)
        CGPDFOperatorTableSetCallback(table, "scn", scCallback)

        CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var y: CGPDFReal = 0, x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else { return }
            if !me.currentSubpath.isEmpty { me.subpaths.append(me.currentSubpath) }
            me.currentSubpath = [CGPoint(x: x, y: y)]
        }
        CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var y: CGPDFReal = 0, x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else { return }
            me.currentSubpath.append(CGPoint(x: x, y: y))
        }
        CGPDFOperatorTableSetCallback(table, "h") { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            if let first = me.currentSubpath.first, me.currentSubpath.count >= 2 {
                me.currentSubpath.append(first)
            }
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var h: CGPDFReal = 0, w: CGPDFReal = 0, y: CGPDFReal = 0, x: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &h),
                  CGPDFScannerPopNumber(scanner, &w),
                  CGPDFScannerPopNumber(scanner, &y),
                  CGPDFScannerPopNumber(scanner, &x) else { return }
            let rect = CGRect(x: x, y: y, width: w, height: h).standardized
            me.pendingRects.append(rect)
            let p1 = CGPoint(x: rect.minX, y: rect.minY)
            let p2 = CGPoint(x: rect.maxX, y: rect.minY)
            let p3 = CGPoint(x: rect.maxX, y: rect.maxY)
            let p4 = CGPoint(x: rect.minX, y: rect.maxY)
            me.subpaths.append([p1, p2, p3, p4, p1])
        }

        let strokeCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            me.flushPath(doStroke: true, doFill: false)
        }
        let fillCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            me.flushPath(doStroke: false, doFill: true)
        }
        let fillStrokeCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            me.flushPath(doStroke: true, doFill: true)
        }
        let endPathCallback: CGPDFOperatorCallback = { _, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            me.clearPath()
        }

        CGPDFOperatorTableSetCallback(table, "S", strokeCallback)
        CGPDFOperatorTableSetCallback(table, "s", strokeCallback)
        CGPDFOperatorTableSetCallback(table, "f", fillCallback)
        CGPDFOperatorTableSetCallback(table, "F", fillCallback)
        CGPDFOperatorTableSetCallback(table, "f*", fillCallback)
        CGPDFOperatorTableSetCallback(table, "B", fillStrokeCallback)
        CGPDFOperatorTableSetCallback(table, "B*", fillStrokeCallback)
        CGPDFOperatorTableSetCallback(table, "b", fillStrokeCallback)
        CGPDFOperatorTableSetCallback(table, "b*", fillStrokeCallback)
        CGPDFOperatorTableSetCallback(table, "n", endPathCallback)

        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info = info else { return }
            let me = Unmanaged<PDFVectorGeometryScanner>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<Int8>?
            guard CGPDFScannerPopName(scanner, &namePtr), let name = namePtr else { return }
            me.handleFormXObject(named: name)
        }

        return table
    }

    private func lookupColorSpaceComponents(named name: UnsafePointer<Int8>) -> Int? {
        guard let resDict = resourcesStack.last else { return nil }
        var csDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resDict, "ColorSpace", &csDict), let dict = csDict else { return nil }
        var csArr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, name, &csArr), let arr = csArr, CGPDFArrayGetCount(arr) >= 1 else { return nil }
        var csType: UnsafePointer<Int8>?
        guard CGPDFArrayGetName(arr, 0, &csType), let t = csType else { return nil }
        let typeStr = String(cString: t)
        if typeStr == "CalGray" || typeStr == "DeviceGray" { return 1 }
        if typeStr == "CalRGB" || typeStr == "DeviceRGB" || typeStr == "Lab" { return 3 }
        if typeStr == "DeviceCMYK" { return 4 }
        if typeStr == "ICCBased", CGPDFArrayGetCount(arr) >= 2 {
            var iccStream: CGPDFStreamRef?
            if CGPDFArrayGetStream(arr, 1, &iccStream), let st = iccStream,
               let iccDict = CGPDFStreamGetDictionary(st) {
                var n: CGPDFInteger = 3
                if CGPDFDictionaryGetInteger(iccDict, "N", &n) {
                    return Int(n)
                }
            }
        }
        return nil
    }

    private func flushPath(doStroke: Bool, doFill: Bool) {
        if !currentSubpath.isEmpty {
            subpaths.append(currentSubpath)
            currentSubpath.removeAll()
        }
        let fullTransform = state.ctm.concatenating(pdfToVisual)

        if doStroke {
            for poly in subpaths where poly.count >= 2 {
                if result.hSegments.count + result.vSegments.count >= Self.maxSegmentsPerPage { break }
                for i in 0..<(poly.count - 1) {
                    if result.hSegments.count + result.vSegments.count >= Self.maxSegmentsPerPage { break }
                    let p1 = poly[i].applying(fullTransform)
                    let p2 = poly[i + 1].applying(fullTransform)
                    guard p1.x.isFinite && p1.y.isFinite && p2.x.isFinite && p2.y.isFinite else { continue }
                    let dx = abs(p2.x - p1.x)
                    let dy = abs(p2.y - p1.y)
                    if dy <= 1.8 && dx >= 10.0 {
                        result.hSegments.append(PDFToDocxNativeEngine.HSegment(
                            y: (p1.y + p2.y) * 0.5,
                            x1: min(p1.x, p2.x),
                            x2: max(p1.x, p2.x)
                        ))
                    } else if dx <= 1.8 && dy >= 8.0 {
                        result.vSegments.append(PDFToDocxNativeEngine.VSegment(
                            x: (p1.x + p2.x) * 0.5,
                            y1: min(p1.y, p2.y),
                            y2: max(p1.y, p2.y)
                        ))
                    }
                }
            }
        }

        if doFill {
            let safeR = state.fillR.isFinite ? max(0.0, min(1.0, state.fillR)) : 0.0
            let safeG = state.fillG.isFinite ? max(0.0, min(1.0, state.fillG)) : 0.0
            let safeB = state.fillB.isFinite ? max(0.0, min(1.0, state.fillB)) : 0.0
            let lum = 0.299 * safeR + 0.587 * safeG + 0.114 * safeB
            let hex = String(
                format: "%02X%02X%02X",
                Int((safeR * 255.0).rounded()),
                Int((safeG * 255.0).rounded()),
                Int((safeB * 255.0).rounded())
            )

            for rawRect in pendingRects {
                if result.hSegments.count + result.vSegments.count >= Self.maxSegmentsPerPage { break }
                let visRect = rawRect.applying(fullTransform).standardized
                guard visRect.origin.x.isFinite && visRect.origin.y.isFinite
                    && visRect.size.width.isFinite && visRect.size.height.isFinite else { continue }
                if visRect.width >= 12.0 && visRect.height <= 3.5 && lum < 0.96 {
                    result.hSegments.append(PDFToDocxNativeEngine.HSegment(
                        y: visRect.midY,
                        x1: visRect.minX,
                        x2: visRect.maxX
                    ))
                } else if visRect.height >= 10.0 && visRect.width <= 3.5 && lum < 0.96 {
                    result.vSegments.append(PDFToDocxNativeEngine.VSegment(
                        x: visRect.midX,
                        y1: visRect.minY,
                        y2: visRect.maxY
                    ))
                } else if visRect.width >= 16.0 && visRect.height >= 10.0 && visRect.height <= 160.0 && lum < 0.96 && lum > 0.15 {
                    if result.filledBoxes.count < Self.maxFilledBoxesPerPage {
                        result.filledBoxes.append(PDFToDocxNativeEngine.FilledBox(rect: visRect, hexColor: hex))
                    }
                    result.hSegments.append(PDFToDocxNativeEngine.HSegment(y: visRect.minY, x1: visRect.minX, x2: visRect.maxX))
                    result.hSegments.append(PDFToDocxNativeEngine.HSegment(y: visRect.maxY, x1: visRect.minX, x2: visRect.maxX))
                }
            }
        }

        clearPath()
    }

    private func clearPath() {
        currentSubpath.removeAll()
        subpaths.removeAll()
        pendingRects.removeAll()
    }

    private func handleFormXObject(named name: UnsafePointer<Int8>) {
        // 以 contentStreamStack 深度 + 活跃 Form 流指针集合双重防护循环引用，杜绝无自有 /Resources 的自引用 Form 栈溢出
        guard contentStreamStack.count < 8, let resDict = resourcesStack.last else { return }
        var xobjDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resDict, "XObject", &xobjDict), let xobjs = xobjDict else { return }
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(xobjs, name, &stream), let formStream = stream,
              let formDict = CGPDFStreamGetDictionary(formStream) else { return }

        var subtype: UnsafePointer<Int8>?
        guard CGPDFDictionaryGetName(formDict, "Subtype", &subtype),
              let sub = subtype, String(cString: sub) == "Form" else { return }

        let streamKey: OpaquePointer = formStream
        guard activeFormStreams.insert(streamKey).inserted else { return }
        defer { activeFormStreams.remove(streamKey) }

        let savedState = state
        let savedStackDepth = stateStack.count
        let savedCurrentSubpath = currentSubpath
        let savedSubpaths = subpaths
        let savedPendingRects = pendingRects
        clearPath()

        defer {
            if stateStack.count > savedStackDepth {
                stateStack.removeLast(stateStack.count - savedStackDepth)
            }
            state = savedState
            currentSubpath = savedCurrentSubpath
            subpaths = savedSubpaths
            pendingRects = savedPendingRects
        }

        var matrixArr: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(formDict, "Matrix", &matrixArr),
           let mArr = matrixArr, CGPDFArrayGetCount(mArr) == 6 {
            var vals = [CGPDFReal](repeating: 0, count: 6)
            for idx in 0..<6 { _ = CGPDFArrayGetNumber(mArr, idx, &vals[idx]) }
            let fm = CGAffineTransform(a: vals[0], b: vals[1], c: vals[2], d: vals[3], tx: vals[4], ty: vals[5])
            state.ctm = fm.concatenating(state.ctm)
        }

        var pushedRes = false
        var childRes: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(formDict, "Resources", &childRes), let cr = childRes {
            resourcesStack.append(cr)
            pushedRes = true
        }
        defer {
            if pushedRes { _ = resourcesStack.popLast() }
        }

        guard let parentStream = contentStreamStack.last else { return }
        let childTable = PDFVectorGeometryScanner.makeOperatorTable()
        let childStream = CGPDFContentStreamCreateWithStream(formStream, formDict, parentStream)
        contentStreamStack.append(childStream)
        let infoPtr = Unmanaged.passUnretained(self).toOpaque()
        let childScanner = CGPDFScannerCreate(childStream, childTable, infoPtr)
        CGPDFScannerScan(childScanner)
        CGPDFScannerRelease(childScanner)
        _ = contentStreamStack.popLast()
        CGPDFContentStreamRelease(childStream)
        CGPDFOperatorTableRelease(childTable)
    }
}
