import Foundation
import Compression
import CoreGraphics
import ImageIO
import PDFKit
import HaloCore

/// 纯 Swift 零依赖、三层混合式 PDF 去水印引擎：
/// - 第一层：无损移除 PDF 注释型水印（/Watermark 与水印 /Stamp）
/// - 第二层：无损内容流级矢量水印剥离（斜向旋转文字、低透明度 ExtGState、/Artifact /Watermark、水印 OCG 图层、斜向/半透明 Form XObject、平铺水印 Pattern）
/// - 第三层：智能光栅图像水印清洗（针对截图/扫描型 PDF 内嵌图像，自动保护正文抗锯齿、深色/彩色内容、1px 表格细线与二维底色块，精准漂白浅色水印像素）
/// - 内置严格自检与零风险兜底：无水印或任何异常均原样回退源 PDF，绝不破坏正常文档
public enum PDFWatermarkCleaner {

    public struct CleanResult {
        public let outputURL: URL
        public let removedAnnotations: Int
        public let removedStreamBlocks: Int
        public let removedRasterImages: Int
        public var totalRemoved: Int { removedAnnotations + removedStreamBlocks + removedRasterImages }
        public var didClean: Bool { totalRemoved > 0 }

        public init(
            outputURL: URL,
            removedAnnotations: Int,
            removedStreamBlocks: Int,
            removedRasterImages: Int = 0
        ) {
            self.outputURL = outputURL
            self.removedAnnotations = removedAnnotations
            self.removedStreamBlocks = removedStreamBlocks
            self.removedRasterImages = removedRasterImages
        }
    }

    /// 预处理 PDF 并写入 destinationURL；若无水印或遇到不支持结构，自动安全复制原件返回
    public static func prepareCleanPDF(
        sourceURL: URL,
        destinationURL: URL,
        enableRasterImageCleaning: Bool = true,
        cancellationToken: CancellationToken? = nil
    ) -> CleanResult {
        let fm = FileManager.default
        func fallbackCopy() -> CleanResult {
            try? fm.removeItem(at: destinationURL)
            try? fm.copyItem(at: sourceURL, to: destinationURL)
            return CleanResult(outputURL: destinationURL, removedAnnotations: 0, removedStreamBlocks: 0, removedRasterImages: 0)
        }

        if cancellationToken?.isCancelled == true {
            return CleanResult(outputURL: destinationURL, removedAnnotations: 0, removedStreamBlocks: 0, removedRasterImages: 0)
        }

        // 超大文件（> 80 MB）跳过内存级流扫描，直接原样交付避免双并发下内存峰值过高
        if let attrs = try? fm.attributesOfItem(atPath: sourceURL.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 80 * 1024 * 1024 {
            return fallbackCopy()
        }

        let workDir = fm.temporaryDirectory.appendingPathComponent("HaloWM_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: workDir) }
        guard (try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)) != nil else {
            return fallbackCopy()
        }

        let normalizedURL = workDir.appendingPathComponent("normalized.pdf")
        let prepOutcome: (origPageCount: Int, removedAnnots: Int)? = PDFUtilities.withPDFKitLock {
            guard let doc = PDFDocument(url: sourceURL), !doc.isLocked, doc.pageCount > 0 else {
                return nil
            }
            let pageCount = doc.pageCount
            var annCount = 0
            for idx in 0..<pageCount {
                guard let page = doc.page(at: idx) else { continue }
                let toRemove = page.annotations.filter { isWatermarkAnnotation($0) }
                for ann in toRemove {
                    page.removeAnnotation(ann)
                    annCount += 1
                }
            }
            guard doc.write(to: normalizedURL) else { return nil }
            return (pageCount, annCount)
        }

        guard let prep = prepOutcome,
              let rawData = try? Data(contentsOf: normalizedURL) else {
            return fallbackCopy()
        }
        let origPageCount = prep.origPageCount
        let removedAnnots = prep.removedAnnots

        if cancellationToken?.isCancelled == true {
            return CleanResult(outputURL: destinationURL, removedAnnotations: 0, removedStreamBlocks: 0, removedRasterImages: 0)
        }

        // 第二层 + 第三层：无损内容流矢量剥离 + 内嵌光栅图像浅色水印智能清洗
        let (cleanedData, removedBlocks, removedImages) = stripStreamAndImageWatermarks(
            from: rawData,
            enableRasterImageCleaning: enableRasterImageCleaning,
            cancellationToken: cancellationToken
        )

        if cancellationToken?.isCancelled == true {
            return CleanResult(outputURL: destinationURL, removedAnnotations: 0, removedStreamBlocks: 0, removedRasterImages: 0)
        }

        if removedBlocks == 0 && removedImages == 0 {
            if removedAnnots > 0 {
                try? fm.removeItem(at: destinationURL)
                if (try? fm.copyItem(at: normalizedURL, to: destinationURL)) != nil {
                    return CleanResult(
                        outputURL: destinationURL,
                        removedAnnotations: removedAnnots,
                        removedStreamBlocks: 0,
                        removedRasterImages: 0
                    )
                }
            }
            return fallbackCopy()
        }

        // 写出清洗后的 PDF 并由 Quartz 重新校验与规范化，确保 100% 合规可被 Word / 预览打开
        let rebuiltURL = workDir.appendingPathComponent("rebuilt.pdf")
        guard (try? cleanedData.write(to: rebuiltURL)) != nil else {
            return fallbackCopy()
        }

        let wroteVerified: Bool = PDFUtilities.withPDFKitLock {
            guard let verifiedDoc = PDFDocument(url: rebuiltURL),
                  verifiedDoc.pageCount == origPageCount else {
                return false
            }
            try? fm.removeItem(at: destinationURL)
            return verifiedDoc.write(to: destinationURL) && fm.fileExists(atPath: destinationURL.path)
        }
        if wroteVerified {
            return CleanResult(
                outputURL: destinationURL,
                removedAnnotations: removedAnnots,
                removedStreamBlocks: removedBlocks,
                removedRasterImages: removedImages
            )
        }
        if removedAnnots > 0 {
            try? fm.removeItem(at: destinationURL)
            if (try? fm.copyItem(at: normalizedURL, to: destinationURL)) != nil {
                return CleanResult(
                    outputURL: destinationURL,
                    removedAnnotations: removedAnnots,
                    removedStreamBlocks: 0,
                    removedRasterImages: 0
                )
            }
        }
        return fallbackCopy()
    }

    private static func isWatermarkAnnotation(_ ann: PDFAnnotation) -> Bool {
        let subtype = (ann.type ?? "").lowercased()
        if subtype == "watermark" { return true }
        if subtype == "stamp" {
            let meta = [ann.contents, ann.fieldName, ann.userName]
                .compactMap { $0 }
                .joined(separator: " ")
                .lowercased()
            if meta.contains("watermark") || meta.contains("水印") || meta.contains("confidential") || meta.contains("内部") {
                return true
            }
        }
        return false
    }

    // MARK: - 预编译正则缓存（避免在 PDF 逐对象/逐流循环中重复编译 NSRegularExpression）

    private static let leadingIndirectRefRegex = try? NSRegularExpression(pattern: "^(\\d+)\\s+\\d+\\s+R\\b", options: [])
    private static let indirectRefRegex = try? NSRegularExpression(pattern: "(\\d+)\\s+\\d+\\s+R\\b", options: [])
    private static let directStreamLengthRegex = try? NSRegularExpression(pattern: "/Length\\s+(\\d+)(?!\\s+\\d+\\s+R)", options: [])
    private static let indirectObjectHeaderRegex = try? NSRegularExpression(pattern: "(?m)^(\\d+)\\s+(\\d+)\\s+obj\\b", options: [])
    private static let lowAlphaExtGStateRegex = try? NSRegularExpression(pattern: "(?:/ca|/CA)\\s+([0-9]*\\.?[0-9]+)", options: [])
    private static let resourceRefRegex = try? NSRegularExpression(pattern: "(/[A-Za-z0-9_\\.\\-]+)\\s+(\\d+)\\s+0\\s+R", options: [])
    private static let inlineLowAlphaGSRegex = try? NSRegularExpression(
        pattern: "(/[A-Za-z0-9_\\.\\-]+)\\s*(<<[^<>]*>>)",
        options: [.dotMatchesLineSeparators]
    )
    private static let dictMatrixRegex = try? NSRegularExpression(
        pattern: "/Matrix\\s*\\[\\s*([-+]?[0-9]*\\.?[0-9]+)\\s+([-+]?[0-9]*\\.?[0-9]+)\\s+([-+]?[0-9]*\\.?[0-9]+)\\s+([-+]?[0-9]*\\.?[0-9]+)",
        options: []
    )
    private static let trailerPrevRegex = try? NSRegularExpression(pattern: "/Prev\\s+\\d+", options: [])
    private static let trailerSizeRegex = try? NSRegularExpression(pattern: "/Size\\s+\\d+", options: [])
    private static let streamLengthReplaceRegex = try? NSRegularExpression(pattern: "/Length\\s+(?:\\d+\\s+\\d+\\s+R|\\d+)", options: [])
    private static let emptyActualTextSpanRegex = try? NSRegularExpression(
        pattern: "/Span\\s*<<[^>]*?/ActualText[^>]*?>>\\s*BDC\\s*EMC",
        options: [.dotMatchesLineSeparators]
    )
    private static let inlineImageStartRegex = try? NSRegularExpression(pattern: "(?:^|[\\s\\]])BI[\\s/]", options: [])

    // MARK: - 标准 PDF 对象解析、矢量水印剥离与内嵌图像清洗（保留全部对象、重建精确 xref）

    private struct PDFIndirectObject {
        let objNum: Int
        let genNum: Int
        var rawBody: Data
    }

    internal static func stripStreamAndImageWatermarks(
        from data: Data,
        enableRasterImageCleaning: Bool,
        cancellationToken: CancellationToken?
    ) -> (Data, Int, Int) {
        guard let latin = String(data: data, encoding: .isoLatin1) else {
            return (data, 0, 0)
        }
        // 确认是标准可重写 PDF（含传统 xref 与 trailer；在 trailer 之前找 xref 避免误中末尾 startxref）
        guard let trailerRange = latin.range(of: "trailer", options: .backwards),
              let xrefRange = latin.range(of: "xref", options: .backwards, range: latin.startIndex..<trailerRange.lowerBound),
              xrefRange.lowerBound < trailerRange.lowerBound else {
            return (data, 0, 0)
        }

        let headerEndIdx = latin.range(of: "\n")?.upperBound ?? latin.startIndex
        let headerBytes = Data(latin[..<headerEndIdx].utf8)

        // 解析每个 N G obj ... endobj
        let objects = parseIndirectObjects(from: data, latin: latin, upTo: xrefRange.lowerBound)
        guard !objects.isEmpty else { return (data, 0, 0) }

        // 第一遍：收集低透明度 ExtGState、Form XObject、平铺 Pattern、水印 OCG 图层及合法页面 /Contents 流对象号
        var lowAlphaObjNums = Set<Int>()
        var formXObjNums = Set<Int>()
        var tilingPatternObjNums = Set<Int>()
        var watermarkOCGObjNums = Set<Int>()
        var pageContentObjNums = Set<Int>()
        var indirectArrayCandidates = [Int: String]()
        var objectDictMap = [Int: String]()
        var pageDicts = [(dictStr: String, contentRefs: [Int])]()

        for obj in objects {
            guard let (dictStr, hasStream) = inspectObjectHeader(obj.rawBody) else { continue }
            objectDictMap[obj.objNum] = dictStr
            if !hasStream {
                let trimmed = dictStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("[") {
                    indirectArrayCandidates[obj.objNum] = trimmed
                }
                if isLowAlphaExtGState(dictStr) {
                    lowAlphaObjNums.insert(obj.objNum)
                }
                if isWatermarkOCGDict(dictStr) {
                    watermarkOCGObjNums.insert(obj.objNum)
                }
                if (dictStr.contains("/Type /Page") || dictStr.contains("/Type/Page"))
                    && !dictStr.contains("/Type /Pages") && !dictStr.contains("/Type/Pages") {
                    let refs = extractPageContentsObjNums(from: dictStr)
                    pageDicts.append((dictStr: dictStr, contentRefs: refs))
                    for refNum in refs {
                        pageContentObjNums.insert(refNum)
                    }
                }
            } else {
                if dictStr.contains("/Subtype /Form") || dictStr.contains("/Subtype/Form") {
                    formXObjNums.insert(obj.objNum)
                }
                if dictStr.contains("/PatternType 1") || dictStr.contains("/PatternType\n1") {
                    tilingPatternObjNums.insert(obj.objNum)
                }
            }
        }
        // 展开间接 /Contents 数组对象（如 /Contents 5 0 R -> 5 0 obj [ 3 0 R 4 0 R ]）
        for refNum in Array(pageContentObjNums) {
            if let arrStr = indirectArrayCandidates[refNum] {
                for inner in extractIndirectObjRefs(from: arrStr) {
                    pageContentObjNums.insert(inner)
                }
            }
        }
        let allowedVectorStreamObjNums = pageContentObjNums
            .union(formXObjNums)
            .union(tilingPatternObjNums)

        // 构建全局兜底集合，同时按 Page / Form / Pattern 对象隔离独立 /Resources 作用域，
        // 防止不同页面复用相同资源名（如 /GS0 在第 1 页为半透明、在第 2 页为不透明正文）导致误删
        var globalLowAlphaGSNames = collectGlobalResourceNames(objectDictMap: objectDictMap, sectionKey: "/ExtGState", targetObjNums: lowAlphaObjNums)
        let globalFormXObjNames = collectGlobalResourceNames(objectDictMap: objectDictMap, sectionKey: "/XObject", targetObjNums: formXObjNums)
        let globalWatermarkOCGNames = collectGlobalResourceNames(objectDictMap: objectDictMap, sectionKey: "/Properties", targetObjNums: watermarkOCGObjNums)
        for s in objectDictMap.values where s.contains("/ExtGState") {
            for name in findInlineLowAlphaGSNames(in: s) {
                globalLowAlphaGSNames.insert(name)
            }
        }
        let globalScope = ScopedResources(
            lowAlphaGSNames: globalLowAlphaGSNames,
            formXObjNames: globalFormXObjNames,
            watermarkOCGNames: globalWatermarkOCGNames
        )

        var scopedResourcesByStream = [Int: ScopedResources]()
        for pageInfo in pageDicts {
            if let resDictStr = resolveResourcesDict(from: pageInfo.dictStr, objectDictMap: objectDictMap) {
                let scope = parseScopedResources(
                    from: resDictStr,
                    lowAlphaObjNums: lowAlphaObjNums,
                    formXObjNums: formXObjNums,
                    watermarkOCGObjNums: watermarkOCGObjNums,
                    objectDictMap: objectDictMap
                )
                for ref in pageInfo.contentRefs {
                    if let arrStr = indirectArrayCandidates[ref] {
                        for inner in extractIndirectObjRefs(from: arrStr) {
                            scopedResourcesByStream[inner] = scope
                        }
                    } else {
                        scopedResourcesByStream[ref] = scope
                    }
                }
            }
        }
        for objNum in formXObjNums.union(tilingPatternObjNums) {
            if let dictStr = objectDictMap[objNum],
               let resDictStr = resolveResourcesDict(from: dictStr, objectDictMap: objectDictMap) {
                scopedResourcesByStream[objNum] = parseScopedResources(
                    from: resDictStr,
                    lowAlphaObjNums: lowAlphaObjNums,
                    formXObjNums: formXObjNums,
                    watermarkOCGObjNums: watermarkOCGObjNums,
                    objectDictMap: objectDictMap
                )
            }
        }

        // 第二遍：仅对白名单内的页面内容流、Form XObject 与平铺 Pattern 执行矢量水印剥离（绝不触碰字体/ICC/图片二进制流）
        var updatedObjects = objects
        var totalRemovedBlocks = 0

        for idx in 0..<updatedObjects.count {
            if cancellationToken?.isCancelled == true { break }
            let objNum = updatedObjects[idx].objNum
            guard allowedVectorStreamObjNums.contains(objNum) else { continue }
            let scope = scopedResourcesByStream[objNum] ?? globalScope
            autoreleasepool {
                if let (newBody, removed) = cleanStreamObject(
                    updatedObjects[idx].rawBody,
                    lowAlphaGSNames: scope.lowAlphaGSNames,
                    formXObjectNames: scope.formXObjNames,
                    watermarkOCGNames: scope.watermarkOCGNames
                ), removed > 0 {
                    updatedObjects[idx].rawBody = newBody
                    totalRemovedBlocks += removed
                }
            }
        }

        // 第三遍：对内嵌光栅图像（/Subtype /Image）执行智能浅色水印清洗（仅在检测到明显白底文档浅色水印时介入）
        var totalRemovedImages = 0
        if enableRasterImageCleaning {
            for idx in 0..<updatedObjects.count {
                if cancellationToken?.isCancelled == true { break }
                autoreleasepool {
                    if let newBody = cleanImageStreamObject(updatedObjects[idx].rawBody) {
                        updatedObjects[idx].rawBody = newBody
                        totalRemovedImages += 1
                    }
                }
            }
        }

        guard cancellationToken?.isCancelled != true,
              totalRemovedBlocks > 0 || totalRemovedImages > 0 else { return (data, 0, 0) }

        // 提取原始 trailer 字典
        let trailerTail = String(latin[trailerRange.lowerBound...])
        guard let dictStart = trailerTail.range(of: "<<"),
              let dictEnd = findMatchingDictEnd(in: trailerTail, from: dictStart.lowerBound) else {
            return (data, 0, 0)
        }
        let trailerDict = String(trailerTail[dictStart.lowerBound..<dictEnd])

        // 拼装全新 PDF 并生成 100% 精确字节偏移的 xref
        var out = Data()
        out.append(headerBytes)
        if !headerBytes.contains(0xE2) {
            out.append(Data([0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A]))
        }

        let maxObjNum = updatedObjects.map { $0.objNum }.max() ?? 0
        var offsets = [Int: (offset: Int, gen: Int)]()
        for obj in updatedObjects {
            offsets[obj.objNum] = (out.count, obj.genNum)
            out.append(Data("\(obj.objNum) \(obj.genNum) obj\n".utf8))
            out.append(obj.rawBody)
            if obj.rawBody.last != 0x0A { out.append(0x0A) }
            out.append(Data("endobj\n".utf8))
        }

        let xrefOffset = out.count
        var xrefText = "xref\n0 \(maxObjNum + 1)\n0000000000 65535 f \n"
        for num in 1...maxObjNum {
            if let entry = offsets[num] {
                xrefText += String(format: "%010d %05d n \n", entry.offset, entry.gen)
            } else {
                xrefText += "0000000000 65535 f \n"
            }
        }
        out.append(Data(xrefText.utf8))

        // 更新 trailer /Size（移除旧 /Prev 避免指向失效旧 xref）
        var cleanTrailer = trailerDict
        if let prevRegex = trailerPrevRegex {
            cleanTrailer = prevRegex.stringByReplacingMatches(
                in: cleanTrailer,
                options: [],
                range: NSRange(location: 0, length: (cleanTrailer as NSString).length),
                withTemplate: ""
            )
        }
        if let sizeRegex = trailerSizeRegex {
            cleanTrailer = sizeRegex.stringByReplacingMatches(
                in: cleanTrailer,
                options: [],
                range: NSRange(location: 0, length: (cleanTrailer as NSString).length),
                withTemplate: "/Size \(maxObjNum + 1)"
            )
        }

        let footer = "trailer\n\(cleanTrailer)\nstartxref\n\(xrefOffset)\n%%EOF\n"
        out.append(footer.data(using: .isoLatin1) ?? Data(footer.utf8))
        return (out, totalRemovedBlocks, totalRemovedImages)
    }

    private static func extractPageContentsObjNums(from pageDict: String) -> [Int] {
        guard let cRange = pageDict.range(of: "/Contents") else { return [] }
        let tail = String(pageDict[cRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.hasPrefix("[") {
            if let closeIdx = tail.firstIndex(of: "]") {
                return extractIndirectObjRefs(from: String(tail[..<closeIdx]))
            }
            return []
        }
        // 单一引用：/Contents 3 0 R
        guard let regex = leadingIndirectRefRegex else {
            return []
        }
        let ns = tail as NSString
        if let m = regex.firstMatch(in: tail, options: [], range: NSRange(location: 0, length: min(ns.length, 40))),
           let num = Int(ns.substring(with: m.range(at: 1))) {
            return [num]
        }
        return []
    }

    private static func extractIndirectObjRefs(from str: String) -> [Int] {
        guard let regex = indirectRefRegex else {
            return []
        }
        let ns = str as NSString
        return regex.matches(in: str, options: [], range: NSRange(location: 0, length: ns.length)).compactMap {
            Int(ns.substring(with: $0.range(at: 1)))
        }
    }

    /// 定位对象体首部顶层字典 `<< ... >>` 的结束位置以及紧随其后的 `stream` 负载起点（零拷贝扫描，不复制流二进制数据）
    private static func locateStreamHeader(in bytes: UnsafeBufferPointer<UInt8>) -> (dictEnd: Int, contentStart: Int?) {
        let n = bytes.count
        var i = 0
        while i < n && (bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D) {
            i += 1
        }
        guard i + 1 < n, bytes[i] == 0x3C, bytes[i + 1] == 0x3C else { return (-1, nil) }

        var depth = 0
        var dictEnd = -1
        while i < n {
            let b = bytes[i]
            if b == 0x28 { // (...) 字符串
                var pDepth = 1
                i += 1
                while i < n && pDepth > 0 {
                    if bytes[i] == 0x5C { i += 2; continue }
                    if bytes[i] == 0x28 { pDepth += 1 }
                    else if bytes[i] == 0x29 { pDepth -= 1 }
                    i += 1
                }
                continue
            } else if b == 0x3C && i + 1 < n && bytes[i + 1] == 0x3C {
                depth += 1
                i += 2
                continue
            } else if b == 0x3E && i + 1 < n && bytes[i + 1] == 0x3E {
                depth -= 1
                i += 2
                if depth == 0 {
                    dictEnd = i
                    break
                }
                continue
            }
            i += 1
        }
        guard dictEnd > 0 else { return (-1, nil) }

        var sPos = dictEnd
        while sPos < n && (bytes[sPos] == 0x20 || bytes[sPos] == 0x09 || bytes[sPos] == 0x0A || bytes[sPos] == 0x0D) {
            sPos += 1
        }
        // 匹配 "stream" + EOL
        guard sPos + 6 < n,
              bytes[sPos] == 0x73, bytes[sPos + 1] == 0x74, bytes[sPos + 2] == 0x72,
              bytes[sPos + 3] == 0x65, bytes[sPos + 4] == 0x61, bytes[sPos + 5] == 0x6D else {
            return (dictEnd, nil)
        }
        var contentStart = sPos + 6
        if contentStart + 1 < n && bytes[contentStart] == 0x0D && bytes[contentStart + 1] == 0x0A {
            contentStart += 2
        } else if contentStart < n && (bytes[contentStart] == 0x0A || bytes[contentStart] == 0x0D) {
            contentStart += 1
        } else {
            return (dictEnd, nil)
        }
        return (dictEnd, contentStart)
    }

    /// 轻量级首部检查：仅解码对象头部字典并判断是否为流对象，完全跳过大图像/字体二进制流字节拷贝
    private static func inspectObjectHeader(_ rawBody: Data) -> (dictStr: String, hasStream: Bool)? {
        rawBody.withUnsafeBytes { rawPtr in
            let bytes = rawPtr.bindMemory(to: UInt8.self)
            let (dictEnd, contentStart) = locateStreamHeader(in: bytes)
            if dictEnd > 0, contentStart != nil {
                guard let dictStr = String(bytes: bytes[0..<dictEnd], encoding: .isoLatin1) else { return nil }
                return (dictStr + "\n", true)
            }
            guard let fullStr = String(data: rawBody, encoding: .isoLatin1) else { return nil }
            return (fullStr, false)
        }
    }

    /// 精确切分 PDF 流对象：先配对跳过顶层字典 `<< ... >>`（忽略括号字符串内的 `"stream"` 字样），
    /// 仅在 `>>` 之后紧邻空白处匹配 `stream`，并优先按直接整数 `/Length N` 切片避免误删末字节 `0x0D`
    private static func splitStreamObject(_ rawBody: Data) -> (dictStr: String, streamBytes: Data)? {
        rawBody.withUnsafeBytes { rawPtr in
            let bytes = rawPtr.bindMemory(to: UInt8.self)
            let n = bytes.count
            let (dictEnd, optStart) = locateStreamHeader(in: bytes)
            guard dictEnd > 0, let contentStart = optStart else { return nil }

            let endStreamMarker = Data("endstream".utf8)
            let baseIdx = rawBody.startIndex
            guard let eRange = rawBody.range(
                of: endStreamMarker,
                options: .backwards,
                in: (baseIdx + contentStart)..<(baseIdx + n)
            ) else {
                return nil
            }
            let eOffset = eRange.lowerBound - baseIdx
            guard let dictStr = String(bytes: bytes[0..<dictEnd], encoding: .isoLatin1) else { return nil }

            // 优先采用直接整数 /Length N（排除 /Length N 0 R 间接引用），100% 保护末尾恰好为 0x0D 的二进制负载
            if let directLen = parseDirectStreamLength(dictStr),
               directLen > 0,
               contentStart + directLen <= eOffset {
                return (dictStr + "\n", Data(bytes[contentStart..<(contentStart + directLen)]))
            }

            // 仅剥离 endstream 前的单个 EOL（成对 \r\n 或单个 \n/\r）
            var contentEnd = eOffset
            if contentEnd >= contentStart + 2 && bytes[contentEnd - 2] == 0x0D && bytes[contentEnd - 1] == 0x0A {
                contentEnd -= 2
            } else if contentEnd > contentStart && (bytes[contentEnd - 1] == 0x0A || bytes[contentEnd - 1] == 0x0D) {
                contentEnd -= 1
            }
            guard contentEnd > contentStart else { return nil }
            return (dictStr + "\n", Data(bytes[contentStart..<contentEnd]))
        }
    }

    private static func parseDirectStreamLength(_ dictStr: String) -> Int? {
        guard let regex = directStreamLengthRegex else {
            return nil
        }
        let ns = dictStr as NSString
        guard let m = regex.firstMatch(in: dictStr, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return Int(ns.substring(with: m.range(at: 1)))
    }

    private static func parseIndirectObjects(from data: Data, latin: String, upTo endIndex: String.Index) -> [PDFIndirectObject] {
        let prefix = String(latin[..<endIndex])
        let nsPrefix = prefix as NSString
        guard let regex = indirectObjectHeaderRegex else {
            return []
        }
        let matches = regex.matches(in: prefix, options: [], range: NSRange(location: 0, length: nsPrefix.length))
        var results: [PDFIndirectObject] = []
        results.reserveCapacity(matches.count)

        let bytes = [UInt8](data)
        for (i, m) in matches.enumerated() {
            let objNum = Int(nsPrefix.substring(with: m.range(at: 1))) ?? 0
            let genNum = Int(nsPrefix.substring(with: m.range(at: 2))) ?? 0
            var bodyStart = m.range.location + m.range.length
            while bodyStart < bytes.count && (bytes[bodyStart] == 0x20 || bytes[bodyStart] == 0x0D || bytes[bodyStart] == 0x0A) {
                bodyStart += 1
            }

            let searchLimit = (i + 1 < matches.count) ? matches[i + 1].range.location : nsPrefix.length
            guard bodyStart < searchLimit else { continue }
            let sliceRange = NSRange(location: bodyStart, length: searchLimit - bodyStart)
            let endObjRange = nsPrefix.range(of: "endobj", options: .backwards, range: sliceRange)
            guard endObjRange.location != NSNotFound, endObjRange.location > bodyStart else { continue }

            var bodyEnd = endObjRange.location
            while bodyEnd > bodyStart && (bytes[bodyEnd - 1] == 0x0D || bytes[bodyEnd - 1] == 0x0A) {
                bodyEnd -= 1
            }
            let bodyData = Data(bytes[bodyStart..<bodyEnd])
            results.append(PDFIndirectObject(objNum: objNum, genNum: genNum, rawBody: bodyData))
        }
        return results
    }

    private static func isLowAlphaExtGState(_ dictStr: String) -> Bool {
        guard dictStr.contains("/ca") || dictStr.contains("/CA"),
              let regex = lowAlphaExtGStateRegex else {
            return false
        }
        let ns = dictStr as NSString
        let matches = regex.matches(in: dictStr, options: [], range: NSRange(location: 0, length: ns.length))
        for m in matches {
            if let val = Double(ns.substring(with: m.range(at: 1))), val > 0.001 && val < 0.45 {
                return true
            }
        }
        return false
    }

    private static func isWatermarkOCGDict(_ dictStr: String) -> Bool {
        guard dictStr.contains("/Type /OCG") || dictStr.contains("/Type/OCG") else { return false }
        let lower = dictStr.lowercased()
        if lower.contains("watermark") || lower.contains("background") || lower.contains("confidential") {
            return true
        }
        // UTF-16BE / UTF-8 中文“水印”特征字节（FEFF 6C34 5370）或原文
        if dictStr.contains("水印") || lower.contains("6c345370") {
            return true
        }
        return false
    }

    private struct ScopedResources {
        let lowAlphaGSNames: Set<String>
        let formXObjNames: Set<String>
        let watermarkOCGNames: Set<String>
    }

    /// 提取 Page/Form 字典对应的 /Resources 子字典（同时兼容内联 `<< ... >>` 与间接引用 `N 0 R`）
    private static func resolveResourcesDict(from ownerDict: String, objectDictMap: [Int: String]) -> String? {
        extractSubDict(forKey: "/Resources", in: ownerDict, objectDictMap: objectDictMap)
    }

    private static func extractSubDict(forKey key: String, in dictStr: String, objectDictMap: [Int: String]) -> String? {
        guard let keyRange = dictStr.range(of: key) else { return nil }
        let tail = String(dictStr[keyRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.hasPrefix("<<") {
            guard let endIdx = findMatchingDictEnd(in: tail, from: tail.startIndex) else { return nil }
            return String(tail[..<endIdx])
        }
        if let regex = leadingIndirectRefRegex {
            let ns = tail as NSString
            if let m = regex.firstMatch(in: tail, options: [], range: NSRange(location: 0, length: min(ns.length, 40))),
               let objNum = Int(ns.substring(with: m.range(at: 1))) {
                return objectDictMap[objNum]
            }
        }
        return nil
    }

    private static func parseScopedResources(
        from resDictStr: String,
        lowAlphaObjNums: Set<Int>,
        formXObjNums: Set<Int>,
        watermarkOCGObjNums: Set<Int>,
        objectDictMap: [Int: String]
    ) -> ScopedResources {
        var lowGS = Set<String>()
        if let gsSub = extractSubDict(forKey: "/ExtGState", in: resDictStr, objectDictMap: objectDictMap) {
            lowGS.formUnion(collectResourceNamesInDict(gsSub, targetObjNums: lowAlphaObjNums))
            lowGS.formUnion(findInlineLowAlphaGSNames(in: gsSub))
        }
        var forms = Set<String>()
        if let xobjSub = extractSubDict(forKey: "/XObject", in: resDictStr, objectDictMap: objectDictMap) {
            forms.formUnion(collectResourceNamesInDict(xobjSub, targetObjNums: formXObjNums))
        }
        var ocgs = Set<String>()
        if let propSub = extractSubDict(forKey: "/Properties", in: resDictStr, objectDictMap: objectDictMap) {
            ocgs.formUnion(collectResourceNamesInDict(propSub, targetObjNums: watermarkOCGObjNums))
        }
        return ScopedResources(lowAlphaGSNames: lowGS, formXObjNames: forms, watermarkOCGNames: ocgs)
    }

    private static func collectResourceNamesInDict(_ dictStr: String, targetObjNums: Set<Int>) -> Set<String> {
        guard !targetObjNums.isEmpty, let refRegex = resourceRefRegex else {
            return []
        }
        var names = Set<String>()
        let ns = dictStr as NSString
        for m in refRegex.matches(in: dictStr, options: [], range: NSRange(location: 0, length: ns.length)) {
            let refNum = Int(ns.substring(with: m.range(at: 2))) ?? -1
            if targetObjNums.contains(refNum) {
                names.insert(ns.substring(with: m.range(at: 1)))
            }
        }
        return names
    }

    private static func collectGlobalResourceNames(
        objectDictMap: [Int: String],
        sectionKey: String,
        targetObjNums: Set<Int>
    ) -> Set<String> {
        guard !targetObjNums.isEmpty else { return [] }
        var names = Set<String>()
        for s in objectDictMap.values where s.contains(sectionKey) {
            names.formUnion(collectResourceNamesInDict(s, targetObjNums: targetObjNums))
        }
        return names
    }

    private static func findInlineLowAlphaGSNames(in s: String) -> Set<String> {
        var names = Set<String>()
        // 使用 <<[^<>]*>> 严禁跨越嵌套 <<（防误吞外层 /ExtGState），并交由 isLowAlphaExtGState 遍历字典内全部 /ca 与 /CA（防 /CA 1 /ca 0.2 顺序漏检）
        guard let regex = inlineLowAlphaGSRegex else {
            return []
        }
        let ns = s as NSString
        for m in regex.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length)) {
            let dictBody = ns.substring(with: m.range(at: 2))
            if isLowAlphaExtGState(dictBody) {
                names.insert(ns.substring(with: m.range(at: 1)))
            }
        }
        return names
    }

    private static func hasRotatedDictMatrix(_ dictStr: String) -> Bool {
        guard let regex = dictMatrixRegex else {
            return false
        }
        let ns = dictStr as NSString
        guard let m = regex.firstMatch(in: dictStr, options: [], range: NSRange(location: 0, length: ns.length)),
              let a = Double(ns.substring(with: m.range(at: 1))),
              let b = Double(ns.substring(with: m.range(at: 2))),
              let c = Double(ns.substring(with: m.range(at: 3))),
              let d = Double(ns.substring(with: m.range(at: 4))) else {
            return false
        }
        let diag = max(abs(a), abs(d))
        let off = max(abs(b), abs(c))
        return diag > 0.0001 && off > diag * 0.16 && off < diag * 5.8
    }

    private static func findMatchingDictEnd(in str: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var i = start
        while i < str.endIndex {
            let next = str.index(after: i)
            if next < str.endIndex {
                let two = str[i...next]
                if two == "<<" {
                    depth += 1
                    i = str.index(after: next)
                    continue
                } else if two == ">>" {
                    depth -= 1
                    i = str.index(after: next)
                    if depth == 0 { return i }
                    continue
                }
            }
            i = next
        }
        return nil
    }

    // MARK: - 第二层：单个矢量 Stream 对象水印剔除

    private static func cleanStreamObject(
        _ rawBody: Data,
        lowAlphaGSNames: Set<String>,
        formXObjectNames: Set<String>,
        watermarkOCGNames: Set<String>
    ) -> (Data, Int)? {
        guard let (dictStr, streamBytes) = splitStreamObject(rawBody) else {
            return nil
        }

        // 严格跳过图片（交由第三层专门处理）、字体、元数据、CMap 等非内容流对象
        if dictStr.contains("/Subtype /Image") || dictStr.contains("/Subtype/Image")
            || dictStr.contains("/Subtype /Type1C") || dictStr.contains("/Subtype /CIDFontType0C")
            || dictStr.contains("/Subtype /OpenType") || dictStr.contains("/Subtype /XML")
            || dictStr.contains("/Length1") || dictStr.contains("/W ") || dictStr.contains("/Type /XRef") {
            return nil
        }

        // 检查过滤方式：仅处理未压缩或无 DecodeParms 的单一 FlateDecode（排除复合/其他过滤器）
        let isFlate: Bool
        if dictStr.contains("/Filter") {
            if dictStr.contains("/FlateDecode")
                && !dictStr.contains("/DecodeParms")
                && !dictStr.contains("/DCTDecode") && !dictStr.contains("/JPXDecode")
                && !dictStr.contains("/ASCII") && !dictStr.contains("/CCITT")
                && !dictStr.contains("/LZWDecode") && !dictStr.contains("/RunLengthDecode")
                && !dictStr.contains("/JBIG2Decode") && !dictStr.contains("/Crypt") {
                isFlate = true
            } else {
                return nil
            }
        } else {
            isFlate = false
        }

        let plainBytes: Data
        if isFlate {
            guard let dec = zlibDecompress(streamBytes, maxOutputBytes: 8 * 1024 * 1024) else { return nil }
            plainBytes = dec
        } else {
            plainBytes = streamBytes
        }

        guard plainBytes.count <= 8 * 1024 * 1024,
              let contentText = String(data: plainBytes, encoding: .isoLatin1) else {
            return nil
        }

        // 含内联图像二进制段（BI ... ID ... EI）的内容流跳过词法擦除，避免二进制字节令 q/Q 栈失步
        if hasInlineImageSequence(in: contentText) {
            return nil
        }

        // 特例 A：本身带斜向 /Matrix 旋转的纯文本 Form XObject
        let isFormObj = dictStr.contains("/Subtype /Form") || dictStr.contains("/Subtype/Form")
        if isFormObj && hasRotatedDictMatrix(dictStr) && contentText.contains("BT") && contentText.contains("ET")
            && !contentText.contains(" Do") && !contentText.contains("BI") {
            return rebuildStreamBody(dictStr: dictStr, newPlainText: " ", isFlate: isFlate, removedCount: 1)
        }

        // 特例 B：平铺文字水印 Pattern（/PatternType 1 内含斜向或低透明度文字）
        let isTilingPattern = dictStr.contains("/PatternType 1") || dictStr.contains("/PatternType\n1")
        if isTilingPattern && contentText.contains("BT") && contentText.contains("ET") {
            let chars = [UInt8](contentText.data(using: .isoLatin1) ?? Data())
            let toks = tokenizePDFStream(chars)
            let hasRot = hasRotatedMatrix(tokens: toks, startIdx: 0, endIdx: toks.count, operatorName: "cm")
                || hasRotatedMatrix(tokens: toks, startIdx: 0, endIdx: toks.count, operatorName: "Tm")
            let hasLowGS = toks.enumerated().contains { idx, t in
                !t.isStringOrComment && t.text == "gs" && idx > 0 && lowAlphaGSNames.contains(toks[idx - 1].text)
            }
            if hasRot || hasLowGS {
                return rebuildStreamBody(dictStr: dictStr, newPlainText: " ", isFlate: isFlate, removedCount: 1)
            }
        }

        // 常规页面/Form 内容流：放宽到含 BT / BDC / Do 均可进入扫描
        guard contentText.contains("BT") || contentText.contains("BDC") || contentText.contains("Do") else {
            return nil
        }

        let (cleanedText, removedCount) = stripWatermarkOperators(
            in: contentText,
            lowAlphaGSNames: lowAlphaGSNames,
            formXObjectNames: formXObjectNames,
            watermarkOCGNames: watermarkOCGNames
        )
        guard removedCount > 0 else { return nil }

        return rebuildStreamBody(dictStr: dictStr, newPlainText: cleanedText, isFlate: isFlate, removedCount: removedCount)
    }

    private static func rebuildStreamBody(
        dictStr: String,
        newPlainText: String,
        isFlate: Bool,
        removedCount: Int
    ) -> (Data, Int)? {
        guard let newPlain = newPlainText.data(using: .isoLatin1) else { return nil }
        let newStreamBytes: Data
        if isFlate {
            guard let enc = zlibCompress(newPlain) else { return nil }
            newStreamBytes = enc
        } else {
            newStreamBytes = newPlain
        }
        guard let rebuilt = rebuildStreamObjectBytes(dictStr: dictStr, streamBytes: newStreamBytes) else {
            return nil
        }
        return (rebuilt, removedCount)
    }

    private static func rebuildStreamObjectBytes(dictStr: String, streamBytes: Data) -> Data? {
        var newDictStr = dictStr
        if let lenRegex = streamLengthReplaceRegex {
            newDictStr = lenRegex.stringByReplacingMatches(
                in: newDictStr,
                options: [],
                range: NSRange(location: 0, length: (newDictStr as NSString).length),
                withTemplate: "/Length \(streamBytes.count)"
            )
        }
        guard var rebuilt = newDictStr.data(using: .isoLatin1) else { return nil }
        rebuilt.append(Data("stream\n".utf8))
        rebuilt.append(streamBytes)
        rebuilt.append(Data("\nendstream".utf8))
        return rebuilt
    }

    // MARK: - PDF 内容流词法安全解析与矢量水印指令剔除

    private struct Token {
        let text: String
        let start: Int
        let end: Int
        let isStringOrComment: Bool
    }

    private static func stripWatermarkOperators(
        in content: String,
        lowAlphaGSNames: Set<String>,
        formXObjectNames: Set<String>,
        watermarkOCGNames: Set<String>
    ) -> (String, Int) {
        let chars = [UInt8](content.data(using: .isoLatin1) ?? Data())
        let tokens = tokenizePDFStream(chars)
        guard !tokens.isEmpty else { return (content, 0) }

        var eraseRanges: [(Int, Int)] = []

        // 1. 检测 Marked Content 水印块：
        //    - /Artifact << ... /Subtype /Watermark ... >> BDC ... EMC
        //    - /Watermark ... BDC ... EMC
        //    - /OC /<watermarkOCGName> BDC ... EMC
        var mcStack: [(startByte: Int, isWatermark: Bool)] = []
        for idx in 0..<tokens.count {
            let tok = tokens[idx]
            if tok.isStringOrComment { continue }
            if tok.text == "BMC" {
                let startByte = idx > 0 ? tokens[idx - 1].start : tok.start
                let isWM = idx > 0 && tokens[idx - 1].text.lowercased().contains("watermark")
                mcStack.append((startByte, isWM))
            } else if tok.text == "BDC" {
                let (startByte, isWM) = inspectBDCWatermarking(
                    tokens: tokens,
                    bdcIdx: idx,
                    watermarkOCGNames: watermarkOCGNames
                )
                mcStack.append((startByte, isWM))
            } else if tok.text == "EMC", let frame = mcStack.popLast() {
                if frame.isWatermark {
                    eraseRanges.append((frame.startByte, tok.end))
                }
            }
        }

        // 2. 检测嵌套的 q ... Q 水印块（纯文本水印块 或 斜向/低透明度 Form XObject Do 块）
        var qStack: [Int] = []
        for idx in 0..<tokens.count {
            let tok = tokens[idx]
            if tok.isStringOrComment { continue }
            if tok.text == "q" {
                qStack.append(idx)
            } else if tok.text == "Q", let startTokIdx = qStack.popLast() {
                let byteStart = tokens[startTokIdx].start
                let byteEnd = tokens[idx].end
                let alreadyErased = eraseRanges.contains { byteStart >= $0.0 && byteEnd <= $0.1 }
                let containsErasedChild = eraseRanges.contains { $0.0 >= byteStart && $0.1 <= byteEnd }
                if alreadyErased || containsErasedChild { continue }
                if isPureTextWatermarkQBlock(tokens: tokens, startIdx: startTokIdx, endIdx: idx, lowAlphaGSNames: lowAlphaGSNames)
                    || isWatermarkXObjectQBlock(
                        tokens: tokens,
                        startIdx: startTokIdx,
                        endIdx: idx,
                        lowAlphaGSNames: lowAlphaGSNames,
                        formXObjectNames: formXObjectNames
                    ) {
                    eraseRanges.append((byteStart, byteEnd))
                }
            }
        }

        // 3. 检测独立 BT ... ET 块内的斜向 Tm 旋转文字水印（仅当块内所有 Tm 均为斜向旋转且其前无正文绘制时才整块擦除）
        var btStart: Int? = nil
        for idx in 0..<tokens.count {
            let tok = tokens[idx]
            if tok.isStringOrComment { continue }
            if tok.text == "BT" {
                btStart = idx
            } else if tok.text == "ET", let sIdx = btStart {
                btStart = nil
                let byteStart = tokens[sIdx].start
                let byteEnd = tokens[idx].end
                let alreadyErased = eraseRanges.contains { byteStart >= $0.0 && byteEnd <= $0.1 }
                if !alreadyErased && isExclusivelyRotatedTextBlock(tokens: tokens, startIdx: sIdx, endIdx: idx) {
                    eraseRanges.append((byteStart, byteEnd))
                }
            }
        }

        guard !eraseRanges.isEmpty else { return (content, 0) }

        // 合并重叠擦除区间，将水印指令替换为空格（保持字节合法且绝对不破坏前后语法）
        let sorted = eraseRanges.sorted { $0.0 < $1.0 }
        var merged: [(Int, Int)] = []
        for r in sorted {
            if let last = merged.last, r.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, r.1)
            } else {
                merged.append(r)
            }
        }

        var outBytes = chars
        for r in merged {
            for pos in max(0, r.0)..<min(outBytes.count, r.1) {
                outBytes[pos] = 0x20
            }
        }

        let cleanedPass1 = String(bytes: outBytes, encoding: .isoLatin1) ?? content
        if cleanedPass1.contains("ActualText"), cleanedPass1.contains("BDC") {
            let finalText = stripEmptyActualTextSpans(cleanedPass1)
            return (finalText, merged.count)
        }
        return (cleanedPass1, merged.count)
    }

    private static func inspectBDCWatermarking(
        tokens: [Token],
        bdcIdx: Int,
        watermarkOCGNames: Set<String>
    ) -> (startByte: Int, isWatermark: Bool) {
        guard bdcIdx >= 2 else { return (tokens[bdcIdx].start, false) }
        let prev = tokens[bdcIdx - 1]
        // 形式 1：/Tag << ... >> BDC
        if prev.text == ">>" {
            var depth = 0
            var scan = bdcIdx - 1
            var hasWatermarkSubtype = false
            while scan >= 0 {
                let t = tokens[scan].text
                if t == ">>" {
                    depth += 1
                } else if t == "<<" {
                    depth -= 1
                    if depth == 0 { break }
                } else if t == "/Watermark" || t.lowercased() == "/watermark" {
                    hasWatermarkSubtype = true
                }
                scan -= 1
            }
            let tagIdx = max(0, scan - 1)
            let tagText = tokens[tagIdx].text.lowercased()
            let isWM = hasWatermarkSubtype || tagText.contains("watermark")
            return (tokens[tagIdx].start, isWM)
        }
        // 形式 2：/Tag /PropName BDC（如 /OC /MC0 BDC 或 /Watermark /P1 BDC）
        let tagIdx = bdcIdx - 2
        let tagText = tokens[tagIdx].text
        let propName = prev.text
        if tagText == "/OC" && watermarkOCGNames.contains(propName) {
            return (tokens[tagIdx].start, true)
        }
        if tagText.lowercased().contains("watermark") || propName.lowercased().contains("watermark") {
            return (tokens[tagIdx].start, true)
        }
        return (tokens[tagIdx].start, false)
    }

    private static func stripEmptyActualTextSpans(_ text: String) -> String {
        guard let regex = emptyActualTextSpanRegex else {
            return text
        }
        let ns = text as NSString
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: NSRange(location: 0, length: ns.length),
            withTemplate: " "
        )
    }

    /// 严格判定：只有「包含文字 BT..ET、不含任何路径描边/填充/图像 Do、且在当前层首个文字绘制之前就设定了斜向旋转或低透明度 GS」的 q...Q 块才视为水印
    /// 注意追踪嵌套 qDepth：内层 q...Q 结束后状态已恢复，绝不把内层水印的 gs/cm 误当成外层整页状态！
    private static func isPureTextWatermarkQBlock(
        tokens: [Token],
        startIdx: Int,
        endIdx: Int,
        lowAlphaGSNames: Set<String>
    ) -> Bool {
        var hasText = false
        var firstBTIdx: Int? = nil
        var hasNonTextDrawing = false
        var hasLowAlphaBeforeFirstBT = false
        var qDepth = 0

        for i in (startIdx + 1)..<endIdx {
            let t = tokens[i]
            if t.isStringOrComment { continue }
            switch t.text {
            case "q":
                qDepth += 1
            case "Q":
                qDepth = max(0, qDepth - 1)
            case "BT":
                hasText = true
                if firstBTIdx == nil { firstBTIdx = i }
            case "Tj", "TJ", "'", "\"":
                hasText = true
            case "S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "re", "Do", "BI", "sh":
                hasNonTextDrawing = true
            case "gs":
                if qDepth == 0 && firstBTIdx == nil && i > startIdx && lowAlphaGSNames.contains(tokens[i - 1].text) {
                    hasLowAlphaBeforeFirstBT = true
                }
            default:
                break
            }
        }

        guard hasText && !hasNonTextDrawing, let btIdx = firstBTIdx else { return false }
        if hasLowAlphaBeforeFirstBT { return true }
        if hasRotatedMatrix(tokens: tokens, startIdx: startIdx, endIdx: btIdx, operatorName: "cm", topLevelQOnly: true) { return true }
        if hasRotatedMatrix(tokens: tokens, startIdx: startIdx, endIdx: endIdx, operatorName: "Tm") {
            let btCount = ((startIdx + 1)..<endIdx).filter { !tokens[$0].isStringOrComment && tokens[$0].text == "BT" }.count
            if btCount == 1 { return true }
        }
        return false
    }

    /// 严格判定：仅包含 Do 调用（无正文 BT、无路径绘图），且在当前层首个 Do 前设置了低透明度 GS，或对 Form XObject 设置了斜向旋转 cm
    private static func isWatermarkXObjectQBlock(
        tokens: [Token],
        startIdx: Int,
        endIdx: Int,
        lowAlphaGSNames: Set<String>,
        formXObjectNames: Set<String>
    ) -> Bool {
        var firstDoIdx: Int? = nil
        var doTargets: [String] = []
        var hasLowAlphaBeforeFirstDo = false
        var qDepth = 0

        for i in (startIdx + 1)..<endIdx {
            let t = tokens[i]
            if t.isStringOrComment { continue }
            switch t.text {
            case "q":
                qDepth += 1
            case "Q":
                qDepth = max(0, qDepth - 1)
            case "Do":
                if firstDoIdx == nil { firstDoIdx = i }
                if i > startIdx {
                    doTargets.append(tokens[i - 1].text)
                }
            case "BT", "S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "re", "BI", "sh":
                return false
            case "gs":
                if qDepth == 0 && firstDoIdx == nil && i > startIdx && lowAlphaGSNames.contains(tokens[i - 1].text) {
                    hasLowAlphaBeforeFirstDo = true
                }
            default:
                break
            }
        }

        guard let doIdx = firstDoIdx, !doTargets.isEmpty else { return false }
        if hasLowAlphaBeforeFirstDo { return true }
        let allForms = doTargets.allSatisfy { formXObjectNames.contains($0) }
        if allForms && hasRotatedMatrix(tokens: tokens, startIdx: startIdx, endIdx: doIdx, operatorName: "cm", topLevelQOnly: true) {
            return true
        }
        return false
    }

    /// 严格检查独立 BT...ET 块：仅当存在至少一个 Tm、全部 Tm 均为斜向旋转、且首个 Tm 前不存在已绘制的正文算子时才判定整块为水印
    private static func isExclusivelyRotatedTextBlock(tokens: [Token], startIdx: Int, endIdx: Int) -> Bool {
        guard endIdx - startIdx >= 7 else { return false }
        var tmCount = 0
        var sawTextBeforeTm = false
        for i in (startIdx + 1)..<endIdx {
            let tok = tokens[i]
            if tok.isStringOrComment { continue }
            if tok.text == "Tj" || tok.text == "TJ" || tok.text == "'" || tok.text == "\"" {
                if tmCount == 0 { sawTextBeforeTm = true }
            } else if tok.text == "Tm" {
                guard i >= startIdx + 6,
                      let a = Double(tokens[i - 6].text),
                      let b = Double(tokens[i - 5].text),
                      let c = Double(tokens[i - 4].text),
                      let d = Double(tokens[i - 3].text) else {
                    return false
                }
                let diag = max(abs(a), abs(d))
                let off = max(abs(b), abs(c))
                let isRotated = diag > 0.0001 && off > diag * 0.16 && off < diag * 5.8
                if !isRotated {
                    return false
                }
                tmCount += 1
            }
        }
        return tmCount > 0 && !sawTextBeforeTm
    }

    private static func hasRotatedMatrix(
        tokens: [Token],
        startIdx: Int,
        endIdx: Int,
        operatorName: String,
        topLevelQOnly: Bool = false
    ) -> Bool {
        guard endIdx - startIdx >= 7 else { return false }
        var qDepth = 0
        for i in (startIdx + 1)..<endIdx {
            let tok = tokens[i]
            if tok.isStringOrComment { continue }
            if topLevelQOnly {
                if tok.text == "q" { qDepth += 1; continue }
                if tok.text == "Q" { qDepth = max(0, qDepth - 1); continue }
            }
            guard (!topLevelQOnly || qDepth == 0), i >= startIdx + 6, tok.text == operatorName else { continue }
            if let a = Double(tokens[i - 6].text),
               let b = Double(tokens[i - 5].text),
               let c = Double(tokens[i - 4].text),
               let d = Double(tokens[i - 3].text) {
                let diag = max(abs(a), abs(d))
                let off = max(abs(b), abs(c))
                if diag > 0.0001 && off > diag * 0.16 && off < diag * 5.8 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 第三层：内嵌光栅图像（截图/扫描 PDF）智能浅色水印清洗

    private static func hasInlineImageSequence(in contentText: String) -> Bool {
        guard contentText.contains("BI") && contentText.contains("ID") && contentText.contains("EI"),
              let regex = inlineImageStartRegex else {
            return false
        }
        let ns = contentText as NSString
        return regex.firstMatch(in: contentText, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func cleanImageStreamObject(_ rawBody: Data) -> Data? {
        guard let (dictStr, streamBytes) = splitStreamObject(rawBody) else {
            return nil
        }
        guard dictStr.contains("/Subtype /Image") || dictStr.contains("/Subtype/Image") else { return nil }

        // 跳过透明蒙版图、索引色、CMYK、非默认 /Decode、1-bit 传真图、带预测器等特殊图像，防止颜色异常或反色破坏
        if dictStr.contains("/ImageMask true") || dictStr.contains("/ImageMask\ntrue")
            || dictStr.contains("/SMask") || dictStr.contains("/Mask")
            || dictStr.contains("/Indexed") || dictStr.contains("/DeviceCMYK")
            || dictStr.contains("/Decode ") || dictStr.contains("/Decode[")
            || dictStr.contains("/DecodeParms")
            || dictStr.contains("/Predictor") || dictStr.contains("/CCITTFaxDecode")
            || dictStr.contains("/JBIG2Decode") || dictStr.contains("/ASCII")
            || dictStr.contains("/LZWDecode") || dictStr.contains("/RunLengthDecode") {
            return nil
        }

        guard let width = parseIntDictValue(dictStr, key: "/Width"),
              let height = parseIntDictValue(dictStr, key: "/Height"),
              width >= 120, height >= 80,
              width <= 12_000_000, height <= 12_000_000,
              Double(width) * Double(height) <= 12_000_000 else {
            return nil
        }

        let isDCT = dictStr.contains("/DCTDecode")
        let isFlate = dictStr.contains("/FlateDecode")
        let hasFilter = dictStr.contains("/Filter")

        if isDCT && !isFlate {
            return cleanDCTImageStream(dictStr: dictStr, jpegData: streamBytes, width: width, height: height)
        }

        if hasFilter && !isFlate {
            return nil
        }
        if let bpc = parseIntDictValue(dictStr, key: "/BitsPerComponent"), bpc != 8 {
            return nil
        }

        let pixelCount = width * height
        let plainBytes: Data
        if isFlate {
            guard let dec = zlibDecompress(streamBytes, maxOutputBytes: pixelCount * 3 + 64) else { return nil }
            plainBytes = dec
        } else {
            plainBytes = streamBytes
        }

        let channels: Int
        if plainBytes.count == pixelCount * 3 {
            channels = 3
        } else if plainBytes.count == pixelCount {
            channels = 1
        } else {
            return nil
        }

        var pixels = [UInt8](plainBytes)
        guard cleanRasterDocumentWatermark(pixels: &pixels, width: width, height: height, channels: channels) else {
            return nil
        }

        let newPlain = Data(pixels)
        let newStreamBytes: Data
        if isFlate {
            guard let enc = zlibCompress(newPlain) else { return nil }
            newStreamBytes = enc
        } else {
            newStreamBytes = newPlain
        }
        return rebuildStreamObjectBytes(dictStr: dictStr, streamBytes: newStreamBytes)
    }

    private static func cleanDCTImageStream(dictStr: String, jpegData: Data, width: Int, height: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil),
              cgImage.width == width, cgImage.height == height else {
            return nil
        }

        // 严格匹配原始色彩空间与通道数，绝不将 /DeviceGray 或 CMYK JPEG 强转为 3 通道 RGB 破坏原字典
        let dictIsGray = dictStr.contains("/DeviceGray") || dictStr.contains("/CalGray")
        let imgModel = cgImage.colorSpace?.model
        let pixelCount = width * height

        if dictIsGray || imgModel == .monochrome {
            guard dictIsGray || !dictStr.contains("/DeviceRGB") else { return nil }
            let grayCS = CGColorSpaceCreateDeviceGray()
            // 使用 CGContext 自托管缓冲（data: nil），彻底杜绝 -O 优化下 &array 临时指针逃逸引发 Use-After-Free
            guard let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: grayCS,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ), let ctxData = ctx.data else {
                return nil
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            let ctxBytes = ctxData.assumingMemoryBound(to: UInt8.self)
            var gray = Array(UnsafeBufferPointer(start: ctxBytes, count: pixelCount))

            guard cleanRasterDocumentWatermark(pixels: &gray, width: width, height: height, channels: 1) else {
                return nil
            }
            gray.withUnsafeBytes { srcBuf in
                if let base = srcBuf.baseAddress {
                    memcpy(ctxData, base, pixelCount)
                }
            }
            guard let outCGImage = ctx.makeImage() else { return nil }
            let outJPEG = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(outJPEG, "public.jpeg" as CFString, 1, nil) else {
                return nil
            }
            let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
            CGImageDestinationAddImage(dest, outCGImage, opts as CFDictionary)
            guard CGImageDestinationFinalize(dest), outJPEG.length > 0 else { return nil }
            return rebuildStreamObjectBytes(dictStr: dictStr, streamBytes: outJPEG as Data)
        }

        // 非 RGB（如 CMYK / Lab）直接跳过，避免通道数不匹配导致花屏/反色
        guard imgModel == .rgb else { return nil }

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let ctxData = ctx.data else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let rgbaPtr = ctxData.assumingMemoryBound(to: UInt8.self)
        var rgb = [UInt8](repeating: 255, count: pixelCount * 3)
        for i in 0..<pixelCount {
            rgb[i * 3] = rgbaPtr[i * 4]
            rgb[i * 3 + 1] = rgbaPtr[i * 4 + 1]
            rgb[i * 3 + 2] = rgbaPtr[i * 4 + 2]
        }

        guard cleanRasterDocumentWatermark(pixels: &rgb, width: width, height: height, channels: 3) else {
            return nil
        }

        for i in 0..<pixelCount {
            rgbaPtr[i * 4] = rgb[i * 3]
            rgbaPtr[i * 4 + 1] = rgb[i * 3 + 1]
            rgbaPtr[i * 4 + 2] = rgb[i * 3 + 2]
            rgbaPtr[i * 4 + 3] = 255
        }
        guard let outCGImage = ctx.makeImage() else { return nil }
        let outJPEG = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outJPEG, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(dest, outCGImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest), outJPEG.length > 0 else { return nil }

        return rebuildStreamObjectBytes(dictStr: dictStr, streamBytes: outJPEG as Data)
    }

    private static func parseIntDictValue(_ dictStr: String, key: String) -> Int? {
        let utf8 = dictStr.utf8
        var searchStart = dictStr.startIndex
        while let r = dictStr.range(of: key, range: searchStart..<dictStr.endIndex) {
            var idx = r.upperBound.samePosition(in: utf8) ?? utf8.endIndex
            var sawSpace = false
            // 按字节检查 PDF 空白（含 Windows PDF 常见的 \r\n），避免 Swift Character 将 "\r\n" 合并为单一扩展字形簇导致漏判
            while idx < utf8.endIndex {
                let b = utf8[idx]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x00 {
                    sawSpace = true
                    idx = utf8.index(after: idx)
                } else {
                    break
                }
            }
            if sawSpace {
                let digitStart = idx
                var value = 0
                var hasDigit = false
                while idx < utf8.endIndex {
                    let b = utf8[idx]
                    guard b >= 0x30 && b <= 0x39 else { break }
                    let d = Int(b - 0x30)
                    guard value <= (Int.max - d) / 10 else { return nil }
                    value = value * 10 + d
                    hasDigit = true
                    idx = utf8.index(after: idx)
                }
                if hasDigit && idx > digitStart {
                    return value
                }
            }
            searchStart = r.upperBound
        }
        return nil
    }

    /// 白底文档光栅图像浅色水印精准清洗算法：
    /// 1) 仅处理白底占比 >= 45% 的文档/表格截图，自动跳过普通照片与深色幻灯片
    /// 2) 水平/垂直连续 >= 48px 结构线段保护（完整保留 1px 表格细线与矩形底色）
    /// 3) 二维实心填充色检测（横 >= 48px 且纵 >= 8px）+ 同亮度连通泛洪（完整保留灰底表头及字母内部封闭孔洞）
    /// 4) 可分离 2px 深色/彩色正文抗锯齿光晕保护（正文笔划 100% 锐利零损失）
    /// 5) 4×4 网格空间分布校验 + 面积上下限双重兜底，零误杀干净无水印页面
    internal static func cleanRasterDocumentWatermark(
        pixels: inout [UInt8],
        width: Int,
        height: Int,
        channels: Int
    ) -> Bool {
        let n = width * height
        guard n > 0, (channels == 1 || channels == 3), pixels.count == n * channels else { return false }

        var lum = [UInt8](repeating: 255, count: n)
        var isDark = [UInt8](repeating: 0, count: n)
        var isFaint = [UInt8](repeating: 0, count: n)
        var whiteCount = 0

        if channels == 3 {
            for i in 0..<n {
                let p = i * 3
                let r = Int(pixels[p])
                let g = Int(pixels[p + 1])
                let b = Int(pixels[p + 2])
                let l = (r * 77 + g * 150 + b * 29) >> 8
                lum[i] = UInt8(l)
                let mx = max(r, max(g, b))
                let mn = min(r, min(g, b))
                let sat = mx - mn
                if mn >= 248 { whiteCount += 1 }
                if l < 175 || sat > 48 {
                    isDark[i] = 1
                } else if l >= 200 && l <= 254 && sat <= 42 {
                    isFaint[i] = 1
                }
            }
        } else {
            for i in 0..<n {
                let l = Int(pixels[i])
                lum[i] = UInt8(l)
                if l >= 248 { whiteCount += 1 }
                if l < 175 {
                    isDark[i] = 1
                } else if l >= 200 && l <= 254 {
                    isFaint[i] = 1
                }
            }
        }

        // 护栏 1：必须为白底文档图像（普通照片/深色页面白底比例极低，直接跳过）
        guard Double(whiteCount) / Double(n) >= 0.45 else { return false }

        var protected = [UInt8](repeating: 0, count: n)
        var hRunMask = [UInt8](repeating: 0, count: n)
        let runMin = 48

        // 护栏 2A：水平结构线段与填充保护（保留表格横线、分割线、底色条）
        for y in 0..<height {
            let row = y * width
            var x = 0
            while x < width {
                let idx = row + x
                let v = Int(lum[idx])
                if v >= 252 || isDark[idx] == 1 {
                    x += 1
                    continue
                }
                var x2 = x + 1
                while x2 < width {
                    let i2 = row + x2
                    if isDark[i2] == 1 || lum[i2] >= 252 || abs(Int(lum[i2]) - v) > 6 {
                        break
                    }
                    x2 += 1
                }
                if x2 - x >= runMin {
                    for k in x..<x2 {
                        let pk = row + k
                        protected[pk] = 1
                        hRunMask[pk] = 1
                        if y > 0 { protected[pk - width] = 1 }
                        if y + 1 < height { protected[pk + width] = 1 }
                    }
                }
                x = x2
            }
        }

        // 护栏 2B：垂直结构线段保护 + 统计二维实心填充直方图（横 >= 48px 且纵 >= 8px）
        var fillHist = [Int](repeating: 0, count: 256)
        for x in 0..<width {
            var y = 0
            while y < height {
                let idx = y * width + x
                let v = Int(lum[idx])
                if v >= 252 || isDark[idx] == 1 {
                    y += 1
                    continue
                }
                var y2 = y + 1
                while y2 < height {
                    let i2 = y2 * width + x
                    if isDark[i2] == 1 || lum[i2] >= 252 || abs(Int(lum[i2]) - v) > 6 {
                        break
                    }
                    y2 += 1
                }
                let runLen = y2 - y
                if runLen >= runMin {
                    for k in y..<y2 {
                        let pk = k * width + x
                        protected[pk] = 1
                        if x > 0 { protected[pk - 1] = 1 }
                        if x + 1 < width { protected[pk + 1] = 1 }
                    }
                }
                if runLen >= 8 {
                    for k in y..<y2 {
                        let pk = k * width + x
                        if hRunMask[pk] == 1 {
                            fillHist[Int(lum[pk])] += 1
                        }
                    }
                }
                y = y2
            }
        }

        // 护栏 3：二维表头/底色块全局保护 + 同亮度(±3)连通泛洪，确保灰底表头内字母缝隙与封闭孔洞完好
        let fillThresh = max(1500, Int(Double(n) * 0.004))
        var protectedFillLums = [Bool](repeating: false, count: 256)
        var hasFillLum = false
        for v in 175...250 {
            if fillHist[v] >= fillThresh {
                hasFillLum = true
                for d in -2...2 {
                    let vv = v + d
                    if vv >= 175 && vv <= 250 {
                        protectedFillLums[vv] = true
                    }
                }
            }
        }

        if hasFillLum {
            var pQueue: [Int32] = []
            pQueue.reserveCapacity(min(n, 65_536))
            for i in 0..<n {
                if protectedFillLums[Int(lum[i])] {
                    protected[i] = 1
                    pQueue.append(Int32(i))
                }
            }
            var head = 0
            while head < pQueue.count {
                let idx = Int(pQueue[head])
                head += 1
                let v = Int(lum[idx])
                let y = idx / width
                let x = idx - y * width
                if y > 0 {
                    let ni = idx - width
                    if protected[ni] == 0 && isDark[ni] == 0 && lum[ni] < 252 && abs(Int(lum[ni]) - v) <= 3 {
                        protected[ni] = 1; pQueue.append(Int32(ni))
                    }
                }
                if y + 1 < height {
                    let ni = idx + width
                    if protected[ni] == 0 && isDark[ni] == 0 && lum[ni] < 252 && abs(Int(lum[ni]) - v) <= 3 {
                        protected[ni] = 1; pQueue.append(Int32(ni))
                    }
                }
                if x > 0 {
                    let ni = idx - 1
                    if protected[ni] == 0 && isDark[ni] == 0 && lum[ni] < 252 && abs(Int(lum[ni]) - v) <= 3 {
                        protected[ni] = 1; pQueue.append(Int32(ni))
                    }
                }
                if x + 1 < width {
                    let ni = idx + 1
                    if protected[ni] == 0 && isDark[ni] == 0 && lum[ni] < 252 && abs(Int(lum[ni]) - v) <= 3 {
                        protected[ni] = 1; pQueue.append(Int32(ni))
                    }
                }
            }
        }

        // 护栏 4：可分离 O(n) 2px 切比雪夫膨胀标记深色/彩色正文邻域（保护正文抗锯齿光晕）
        var nearDarkH = [UInt8](repeating: 0, count: n)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                if isDark[row + x] == 1 {
                    let x0 = max(0, x - 2)
                    let x1 = min(width - 1, x + 2)
                    for xx in x0...x1 {
                        nearDarkH[row + xx] = 1
                    }
                }
            }
        }
        var nearDark = [UInt8](repeating: 0, count: n)
        for y in 0..<height {
            let row = y * width
            let y0 = max(0, y - 2)
            let y1 = min(height - 1, y + 2)
            for x in 0..<width {
                if nearDarkH[row + x] == 1 {
                    for yy in y0...y1 {
                        nearDark[yy * width + x] = 1
                    }
                }
            }
        }

        // 护栏 5：采集水印核心种子（lum <= 251，避免误中 JPEG 白底微弱噪点）并做 4×4 空间分布校验
        var mask = [UInt8](repeating: 0, count: n)
        var frontier: [Int32] = []
        frontier.reserveCapacity(min(n / 32, 32_768))
        var gridCounts = [Int](repeating: 0, count: 16)

        for y in 0..<height {
            let gy = min(3, (y * 4) / height)
            let row = y * width
            for x in 0..<width {
                let i = row + x
                if isFaint[i] == 1 && protected[i] == 0 && nearDark[i] == 0 && lum[i] <= 251 {
                    mask[i] = 1
                    frontier.append(Int32(i))
                    let gx = min(3, (x * 4) / width)
                    gridCounts[gy * 4 + gx] += 1
                }
            }
        }

        let minSeeds = max(350, Int(Double(n) * 0.0012))
        let activeCells = gridCounts.filter { $0 >= 25 }.count
        guard frontier.count >= minSeeds && activeCells >= 2 else {
            return false
        }

        // 从水印核心向外扩展 4 步，连带清除水印自身的浅灰抗锯齿边缘（严格止步于正文与受保护表格结构）
        var removedCount = frontier.count
        for _ in 0..<4 {
            var nextFrontier: [Int32] = []
            nextFrontier.reserveCapacity(frontier.count)
            for rawIdx in frontier {
                let idx = Int(rawIdx)
                let y = idx / width
                let x = idx - y * width
                if y > 0 {
                    let ni = idx - width
                    if mask[ni] == 0 && isFaint[ni] == 1 && protected[ni] == 0 {
                        mask[ni] = 1; removedCount += 1; nextFrontier.append(Int32(ni))
                    }
                }
                if y + 1 < height {
                    let ni = idx + width
                    if mask[ni] == 0 && isFaint[ni] == 1 && protected[ni] == 0 {
                        mask[ni] = 1; removedCount += 1; nextFrontier.append(Int32(ni))
                    }
                }
                if x > 0 {
                    let ni = idx - 1
                    if mask[ni] == 0 && isFaint[ni] == 1 && protected[ni] == 0 {
                        mask[ni] = 1; removedCount += 1; nextFrontier.append(Int32(ni))
                    }
                }
                if x + 1 < width {
                    let ni = idx + 1
                    if mask[ni] == 0 && isFaint[ni] == 1 && protected[ni] == 0 {
                        mask[ni] = 1; removedCount += 1; nextFrontier.append(Int32(ni))
                    }
                }
            }
            frontier = nextFrontier
            if frontier.isEmpty { break }
        }

        // 上限安全护栏：水印面积不应超过整图 35%（防止误洗纸张纹理或浅灰网点照片）
        guard Double(removedCount) / Double(n) <= 0.35 else {
            return false
        }

        // 将命中水印像素精准漂白为纯白（255），其余像素逐比特原样保留
        if channels == 3 {
            for i in 0..<n {
                if mask[i] == 1 {
                    let p = i * 3
                    pixels[p] = 255
                    pixels[p + 1] = 255
                    pixels[p + 2] = 255
                }
            }
        } else {
            for i in 0..<n {
                if mask[i] == 1 {
                    pixels[i] = 255
                }
            }
        }
        return true
    }

    // MARK: - 词法安全的 PDF 内容流分词器

    private static func tokenizePDFStream(_ bytes: [UInt8]) -> [Token] {
        var tokens: [Token] = []
        let n = bytes.count
        var i = 0

        func isWhitespace(_ b: UInt8) -> Bool {
            b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x00
        }
        func isDelimiter(_ b: UInt8) -> Bool {
            b == 0x28 || b == 0x29 || b == 0x3C || b == 0x3E || b == 0x5B || b == 0x5D || b == 0x7B || b == 0x7D || b == 0x2F || b == 0x25
        }

        while i < n {
            if isWhitespace(bytes[i]) {
                i += 1
                continue
            }
            let start = i
            let ch = bytes[i]
            if ch == 0x25 { // % 注释至行尾
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D { i += 1 }
                tokens.append(Token(text: "", start: start, end: i, isStringOrComment: true))
            } else if ch == 0x28 { // (...) 字符串（支持转义与嵌套括号）
                var depth = 1
                i += 1
                while i < n && depth > 0 {
                    if bytes[i] == 0x5C { // '\'
                        i += 2
                        continue
                    } else if bytes[i] == 0x28 {
                        depth += 1
                    } else if bytes[i] == 0x29 {
                        depth -= 1
                    }
                    i += 1
                }
                tokens.append(Token(text: "", start: start, end: i, isStringOrComment: true))
            } else if ch == 0x3C { // <...> 或 <<
                if i + 1 < n && bytes[i + 1] == 0x3C {
                    i += 2
                    tokens.append(Token(text: "<<", start: start, end: i, isStringOrComment: false))
                } else {
                    i += 1
                    while i < n && bytes[i] != 0x3E { i += 1 }
                    if i < n { i += 1 }
                    tokens.append(Token(text: "", start: start, end: i, isStringOrComment: true))
                }
            } else if ch == 0x3E {
                if i + 1 < n && bytes[i + 1] == 0x3E {
                    i += 2
                    tokens.append(Token(text: ">>", start: start, end: i, isStringOrComment: false))
                } else {
                    i += 1
                }
            } else if ch == 0x5B || ch == 0x5D || ch == 0x7B || ch == 0x7D {
                i += 1
                tokens.append(Token(text: String(bytes: [ch], encoding: .isoLatin1) ?? "", start: start, end: i, isStringOrComment: false))
            } else if ch == 0x2F { // /Name
                i += 1
                while i < n && !isWhitespace(bytes[i]) && !isDelimiter(bytes[i]) { i += 1 }
                let s = String(bytes: bytes[start..<i], encoding: .isoLatin1) ?? ""
                tokens.append(Token(text: s, start: start, end: i, isStringOrComment: false))
            } else {
                while i < n && !isWhitespace(bytes[i]) && !isDelimiter(bytes[i]) { i += 1 }
                let s = String(bytes: bytes[start..<i], encoding: .isoLatin1) ?? ""
                tokens.append(Token(text: s, start: start, end: i, isStringOrComment: false))
            }
        }
        return tokens
    }

    // MARK: - RFC 1950 zlib (FlateDecode) 编解码

    /// 流式 RFC 1950 zlib 解压（严格拒绝 FDICT 预设字典并强制 maxOutputBytes 硬内存上限，绝不分配 3× 冗余巨型缓冲）
    private static func zlibDecompress(_ data: Data, maxOutputBytes: Int = 40 * 1024 * 1024) -> Data? {
        guard data.count > 6, maxOutputBytes > 0 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        // 校验 deflate 算法（CM=8）且拒绝 FDICT=1（无预设字典无法解压）
        guard (b0 & 0x0F) == 8, (b1 & 0x20) == 0 else { return nil }
        let headerLen = 2
        guard data.count > headerLen + 4 else { return nil }

        let payload = data.subdata(in: headerLen..<(data.count - 4))
        let chunkSize = 65_536
        var outChunk = [UInt8](repeating: 0, count: chunkSize)
        var output = Data()
        output.reserveCapacity(min(maxOutputBytes, max(4096, payload.count * 4)))

        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: dummyPtr,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        var succeeded = false
        payload.withUnsafeBytes { rawSrc in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = srcBase
            stream.src_size = payload.count

            outChunk.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                while true {
                    stream.dst_ptr = dstBase
                    stream.dst_size = chunkSize
                    let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        if output.count + produced > maxOutputBytes {
                            return
                        }
                        output.append(dstBase, count: produced)
                    }
                    if status == COMPRESSION_STATUS_END {
                        succeeded = true
                        return
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        return
                    }
                    if produced == 0 && stream.src_size == 0 {
                        return
                    }
                }
            }
        }
        return succeeded && !output.isEmpty ? output : nil
    }

    private static func zlibCompress(_ plain: Data) -> Data? {
        let cap = max(512, plain.count + max(128, plain.count / 16))
        var outBuf = [UInt8](repeating: 0, count: cap)
        let encSize = plain.withUnsafeBytes { rawPtr -> Int in
            guard let base = rawPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&outBuf, cap, base, plain.count, nil, COMPRESSION_ZLIB)
        }
        guard encSize > 0 else { return nil }
        var result = Data([0x78, 0x9C])
        result.append(contentsOf: outBuf.prefix(encSize))
        var checksum = adler32(plain).bigEndian
        withUnsafeBytes(of: &checksum) { result.append(contentsOf: $0) }
        return result
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        data.withUnsafeBytes { rawPtr in
            guard let ptr = rawPtr.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = data.count
            var i = 0
            while i < count {
                let chunkEnd = min(i + 5552, count)
                while i < chunkEnd {
                    a &+= UInt32(ptr[i])
                    b &+= a
                    i += 1
                }
                a %= 65521
                b %= 65521
            }
        }
        return (b << 16) | a
    }
}
