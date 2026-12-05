import Foundation
import AppKit
import CoreGraphics
import CoreText
import PDFKit
import HaloCore

/// 纯 Swift 零依赖 OpenXML (.docx) 读写器、Markdown 排版引擎与 100% 后台线程 CoreText 矢量 PDF 引擎
/// 特点：零外部 GUI 弹窗、零 XPC 挂起、毫秒级完成、绝对安全不阻塞主线程
public enum DocxNativeEngine {

    // MARK: - 1. 生成标准 OpenXML (.docx) 文件

    public struct DocxBlock {
        public let isHeading: Bool
        public let text: String
        public let pageBreakBefore: Bool

        public init(isHeading: Bool = false, text: String, pageBreakBefore: Bool = false) {
            self.isHeading = isHeading
            self.text = text
            self.pageBreakBefore = pageBreakBefore
        }
    }

    public static func writeDocx(
        blocks: [DocxBlock],
        to destinationURL: URL,
        cancellationToken: CancellationToken? = nil
    ) throws {
        try cancellationToken?.throwIfCancelled()
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("HaloDocx_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let relsDir = tempRoot.appendingPathComponent("_rels", isDirectory: true)
        let wordDir = tempRoot.appendingPathComponent("word", isDirectory: true)
        let wordRelsDir = wordDir.appendingPathComponent("_rels", isDirectory: true)

        try fm.createDirectory(at: relsDir, withIntermediateDirectories: true, attributes: nil)
        try fm.createDirectory(at: wordRelsDir, withIntermediateDirectories: true, attributes: nil)

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
          <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
        </Types>
        """

        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """

        let wordRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """

        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
            <w:name w:val="Normal"/>
            <w:rPr>
              <w:rFonts w:ascii="PingFang SC" w:hAnsi="PingFang SC" w:eastAsia="PingFang SC"/>
              <w:sz w:val="22"/>
            </w:rPr>
          </w:style>
          <w:style w:type="paragraph" w:styleId="Heading1">
            <w:name w:val="heading 1"/>
            <w:basedOn w:val="Normal"/>
            <w:pPr><w:spacing w:before="240" w:after="120"/></w:pPr>
            <w:rPr>
              <w:b/>
              <w:sz w:val="32"/>
            </w:rPr>
          </w:style>
        </w:styles>
        """

        var bodyParagraphs = ""
        for block in blocks {
            try cancellationToken?.throwIfCancelled()
            let lines = block.text.components(separatedBy: .newlines)
            for (idx, rawLine) in lines.enumerated() {
                let line = xmlEscape(stripIllegalXMLChars(rawLine))
                let pBreak = (idx == 0 && block.pageBreakBefore) ? "<w:pageBreakBefore/>" : ""
                let pStyle = block.isHeading ? "<w:pStyle w:val=\"Heading1\"/>" : ""
                let pPr = (!pBreak.isEmpty || !pStyle.isEmpty) ? "<w:pPr>\(pStyle)\(pBreak)</w:pPr>" : ""
                bodyParagraphs += "<w:p>\(pPr)<w:r><w:t xml:space=\"preserve\">\(line)</w:t></w:r></w:p>\n"
            }
        }

        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            \(bodyParagraphs)
            <w:sectPr>
              <w:pgSz w:w="11906" w:h="16838"/>
              <w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440"/>
            </w:sectPr>
          </w:body>
        </w:document>
        """

        try contentTypes.write(to: tempRoot.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try rootRels.write(to: relsDir.appendingPathComponent(".rels"), atomically: true, encoding: .utf8)
        try wordRels.write(to: wordRelsDir.appendingPathComponent("document.xml.rels"), atomically: true, encoding: .utf8)
        try stylesXML.write(to: wordDir.appendingPathComponent("styles.xml"), atomically: true, encoding: .utf8)
        try documentXML.write(to: wordDir.appendingPathComponent("document.xml"), atomically: true, encoding: .utf8)

        // 在临时目录内先打包固定名称 output.docx，避免文件名以 "-" 开头触发 zip 参数注入或破坏目标目录
        let stagedZip = tempRoot.appendingPathComponent("output.docx")
        let res = try SafeProcessRunner.run(
            executablePath: "/usr/bin/zip",
            arguments: ["-q", "-r", stagedZip.path, "[Content_Types].xml", "_rels", "word"],
            currentDirectoryURL: tempRoot,
            timeoutSeconds: 15,
            cancellationToken: cancellationToken
        )
        guard res.exitCode == 0, fm.fileExists(atPath: stagedZip.path) else {
            throw ConversionError.conversionFailed("封装 .docx 文件失败")
        }
        try OutputPathResolver.commitStagedFile(stagedZip, to: destinationURL)
    }

    // MARK: - 1B. 生成支持真表格/合并单元格/底纹/样式的结构化 OpenXML (.docx)

    public enum DocxVMerge: Equatable {
        case none
        case restart
        case `continue`
    }

    public struct DocxTableCell {
        public let paragraphs: [String]
        public let colSpan: Int
        public let vMerge: DocxVMerge
        public let widthTwips: Int
        public let shadingHex: String?
        public let isBold: Bool
        public let fontSizePt: Double
        public let alignment: String

        public init(
            paragraphs: [String],
            colSpan: Int = 1,
            vMerge: DocxVMerge = .none,
            widthTwips: Int = 1500,
            shadingHex: String? = nil,
            isBold: Bool = false,
            fontSizePt: Double = 9.5,
            alignment: String = "left"
        ) {
            self.paragraphs = paragraphs
            self.colSpan = max(1, colSpan)
            self.vMerge = vMerge
            self.widthTwips = max(200, widthTwips)
            self.shadingHex = shadingHex
            self.isBold = isBold
            self.fontSizePt = fontSizePt
            self.alignment = alignment
        }
    }

    public struct DocxTable {
        public let columnWidthsTwips: [Int]
        public let rows: [[DocxTableCell]]
        public let pageBreakBefore: Bool

        public init(columnWidthsTwips: [Int], rows: [[DocxTableCell]], pageBreakBefore: Bool = false) {
            self.columnWidthsTwips = columnWidthsTwips
            self.rows = rows
            self.pageBreakBefore = pageBreakBefore
        }
    }

    public struct DocxParagraph {
        public let text: String
        public let fontSizePt: Double
        public let isBold: Bool
        public let alignment: String
        public let pageBreakBefore: Bool
        public let spaceBeforePt: Double
        public let spaceAfterPt: Double

        public init(
            text: String,
            fontSizePt: Double = 10.5,
            isBold: Bool = false,
            alignment: String = "left",
            pageBreakBefore: Bool = false,
            spaceBeforePt: Double = 2.0,
            spaceAfterPt: Double = 5.0
        ) {
            self.text = text
            self.fontSizePt = fontSizePt
            self.isBold = isBold
            self.alignment = alignment
            self.pageBreakBefore = pageBreakBefore
            self.spaceBeforePt = spaceBeforePt
            self.spaceAfterPt = spaceAfterPt
        }
    }

    public enum DocxElement {
        case paragraph(DocxParagraph)
        case table(DocxTable)
    }

    public static func writeStructuredDocx(
        elements: [DocxElement],
        to destinationURL: URL,
        cancellationToken: CancellationToken? = nil
    ) throws {
        try cancellationToken?.throwIfCancelled()
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("HaloDocx_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let relsDir = tempRoot.appendingPathComponent("_rels", isDirectory: true)
        let wordDir = tempRoot.appendingPathComponent("word", isDirectory: true)
        let wordRelsDir = wordDir.appendingPathComponent("_rels", isDirectory: true)

        try fm.createDirectory(at: relsDir, withIntermediateDirectories: true, attributes: nil)
        try fm.createDirectory(at: wordRelsDir, withIntermediateDirectories: true, attributes: nil)

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
          <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
        </Types>
        """

        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """

        let wordRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """

        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
            <w:name w:val="Normal"/>
            <w:rPr>
              <w:rFonts w:ascii="PingFang SC" w:hAnsi="PingFang SC" w:eastAsia="PingFang SC"/>
              <w:sz w:val="21"/>
              <w:szCs w:val="21"/>
            </w:rPr>
          </w:style>
        </w:styles>
        """

        var bodyXML = ""
        for element in elements {
            try cancellationToken?.throwIfCancelled()
            switch element {
            case .paragraph(let p):
                let safeText = xmlEscape(stripIllegalXMLChars(p.text))
                let halfPts = max(14, min(72, Int((p.fontSizePt * 2.0).rounded())))
                let beforeTwips = max(0, Int((p.spaceBeforePt * 20.0).rounded()))
                let afterTwips = max(0, Int((p.spaceAfterPt * 20.0).rounded()))
                let pBreak = p.pageBreakBefore ? "<w:pageBreakBefore/>" : ""
                let jc = p.alignment == "center" ? "<w:jc w:val=\"center\"/>" : (p.alignment == "right" ? "<w:jc w:val=\"right\"/>" : "")
                let boldTag = p.isBold ? "<w:b/><w:bCs/>" : ""
                bodyXML += """
                <w:p>
                  <w:pPr>\(pBreak)\(jc)<w:spacing w:before="\(beforeTwips)" w:after="\(afterTwips)" w:line="276" w:lineRule="auto"/></w:pPr>
                  <w:r>
                    <w:rPr><w:rFonts w:ascii="PingFang SC" w:hAnsi="PingFang SC" w:eastAsia="PingFang SC"/>\(boldTag)<w:sz w:val="\(halfPts)"/><w:szCs w:val="\(halfPts)"/></w:rPr>
                    <w:t xml:space="preserve">\(safeText)</w:t>
                  </w:r>
                </w:p>
                """
                bodyXML += "\n"

            case .table(let tbl):
                if tbl.pageBreakBefore {
                    bodyXML += "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>\n"
                }
                let totalW = max(1000, tbl.columnWidthsTwips.reduce(0, +))
                var gridCols = ""
                for w in tbl.columnWidthsTwips {
                    gridCols += "<w:gridCol w:w=\"\(max(200, w))\"/>"
                }

                var rowsXML = ""
                for row in tbl.rows {
                    var cellsXML = ""
                    for cell in row {
                        let spanTag = cell.colSpan > 1 ? "<w:gridSpan w:val=\"\(cell.colSpan)\"/>" : ""
                        let vMergeTag: String
                        switch cell.vMerge {
                        case .none: vMergeTag = ""
                        case .restart: vMergeTag = "<w:vMerge w:val=\"restart\"/>"
                        case .continue: vMergeTag = "<w:vMerge/>"
                        }
                        let shdTag: String
                        if let hex = cell.shadingHex, !hex.isEmpty {
                            shdTag = "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(hex)\"/>"
                        } else {
                            shdTag = ""
                        }
                        let tcPr = """
                        <w:tcPr>
                          <w:tcW w:w="\(cell.widthTwips)" w:type="dxa"/>
                          \(spanTag)\(vMergeTag)\(shdTag)
                          <w:vAlign w:val="center"/>
                        </w:tcPr>
                        """

                        let halfPts = max(14, min(48, Int((cell.fontSizePt * 2.0).rounded())))
                        let boldTag = cell.isBold ? "<w:b/><w:bCs/>" : ""
                        let jc = cell.alignment == "center" ? "<w:jc w:val=\"center\"/>" : ""

                        let parasToWrite = (cell.vMerge == .continue || cell.paragraphs.isEmpty) ? [""] : cell.paragraphs
                        var cellParasXML = ""
                        for line in parasToWrite {
                            let safeLine = xmlEscape(stripIllegalXMLChars(line))
                            cellParasXML += """
                            <w:p>
                              <w:pPr>\(jc)<w:spacing w:before="40" w:after="40" w:line="240" w:lineRule="auto"/></w:pPr>
                              <w:r>
                                <w:rPr><w:rFonts w:ascii="PingFang SC" w:hAnsi="PingFang SC" w:eastAsia="PingFang SC"/>\(boldTag)<w:sz w:val="\(halfPts)"/><w:szCs w:val="\(halfPts)"/></w:rPr>
                                <w:t xml:space="preserve">\(safeLine)</w:t>
                              </w:r>
                            </w:p>
                            """
                        }
                        cellsXML += "<w:tc>\(tcPr)\(cellParasXML)</w:tc>"
                    }
                    rowsXML += "<w:tr><w:trPr><w:cantSplit/></w:trPr>\(cellsXML)</w:tr>\n"
                }

                bodyXML += """
                <w:tbl>
                  <w:tblPr>
                    <w:tblW w:w="\(totalW)" w:type="dxa"/>
                    <w:tblLayout w:type="fixed"/>
                    <w:tblBorders>
                      <w:top w:val="single" w:sz="4" w:space="0" w:color="D0D0D0"/>
                      <w:left w:val="single" w:sz="4" w:space="0" w:color="D0D0D0"/>
                      <w:bottom w:val="single" w:sz="4" w:space="0" w:color="D0D0D0"/>
                      <w:right w:val="single" w:sz="4" w:space="0" w:color="D0D0D0"/>
                      <w:insideH w:val="single" w:sz="4" w:space="0" w:color="D9D9D9"/>
                      <w:insideV w:val="single" w:sz="4" w:space="0" w:color="D9D9D9"/>
                    </w:tblBorders>
                    <w:tblCellMar>
                      <w:top w:w="70" w:type="dxa"/>
                      <w:left w:w="110" w:type="dxa"/>
                      <w:bottom w:w="70" w:type="dxa"/>
                      <w:right w:w="110" w:type="dxa"/>
                    </w:tblCellMar>
                  </w:tblPr>
                  <w:tblGrid>\(gridCols)</w:tblGrid>
                  \(rowsXML)
                </w:tbl>
                <w:p><w:pPr><w:spacing w:before="0" w:after="100"/></w:pPr></w:p>
                """
                bodyXML += "\n"
            }
        }

        if bodyXML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyXML = "<w:p><w:r><w:t></w:t></w:r></w:p>\n"
        }

        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            \(bodyXML)
            <w:sectPr>
              <w:pgSz w:w="11906" w:h="16838"/>
              <w:pgMar w:top="1080" w:right="1080" w:bottom="1080" w:left="1080"/>
            </w:sectPr>
          </w:body>
        </w:document>
        """

        try contentTypes.write(to: tempRoot.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try rootRels.write(to: relsDir.appendingPathComponent(".rels"), atomically: true, encoding: .utf8)
        try wordRels.write(to: wordRelsDir.appendingPathComponent("document.xml.rels"), atomically: true, encoding: .utf8)
        try stylesXML.write(to: wordDir.appendingPathComponent("styles.xml"), atomically: true, encoding: .utf8)
        try documentXML.write(to: wordDir.appendingPathComponent("document.xml"), atomically: true, encoding: .utf8)

        let stagedZip = tempRoot.appendingPathComponent("output.docx")
        let res = try SafeProcessRunner.run(
            executablePath: "/usr/bin/zip",
            arguments: ["-q", "-r", stagedZip.path, "[Content_Types].xml", "_rels", "word"],
            currentDirectoryURL: tempRoot,
            timeoutSeconds: 20,
            cancellationToken: cancellationToken
        )
        guard res.exitCode == 0, fm.fileExists(atPath: stagedZip.path) else {
            throw ConversionError.conversionFailed("封装结构化 .docx 文件失败")
        }
        try OutputPathResolver.commitStagedFile(stagedZip, to: destinationURL)
    }

    private static func stripIllegalXMLChars(_ s: String) -> String {
        var result = ""
        result.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D || (v >= 0x20 && v <= 0xD7FF) || (v >= 0xE000 && v <= 0xFFFD) || (v >= 0x10000 && v <= 0x10FFFF) {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // MARK: - 2. 读取 .docx / .doc / .rtf 为结构化段落与富文本 NSAttributedString

    public struct ParsedParagraph {
        public let headingLevel: Int
        public let text: String
    }

    public static func parseDocx(url: URL, cancellationToken: CancellationToken? = nil) throws -> [ParsedParagraph] {
        try cancellationToken?.throwIfCancelled()
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloUnzip_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)

        // 在独立临时目录内建立固定名软链 input.docx，彻底免疫 Info-ZIP 对文件名中 `[...]`, `*`, `?` 通配符与 `-` 参数的误解析
        let safeLink = tempDir.appendingPathComponent("input.docx")
        try fm.createSymbolicLink(at: safeLink, withDestinationURL: url.standardizedFileURL)

        _ = try? SafeProcessRunner.run(
            executablePath: "/usr/bin/unzip",
            arguments: ["-q", "-o", "input.docx", "word/document.xml", "-d", tempDir.path],
            currentDirectoryURL: tempDir,
            timeoutSeconds: 15,
            cancellationToken: cancellationToken
        )
        try cancellationToken?.throwIfCancelled()

        let docXML = tempDir.appendingPathComponent("word/document.xml")
        // 防 Zip Bomb：拒绝解压后超过 50 MB 的单 XML
        let xmlSize = (try? fm.attributesOfItem(atPath: docXML.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard fm.fileExists(atPath: docXML.path),
              xmlSize > 0, xmlSize <= 50 * 1024 * 1024,
              let data = try? Data(contentsOf: docXML) else {
            let fallbackText = try extractTextViaTextutil(url: url, cancellationToken: cancellationToken)
            return fallbackText.components(separatedBy: .newlines).map { ParsedParagraph(headingLevel: 0, text: $0) }
        }

        let delegate = DocxXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse() else {
            let fallbackText = try extractTextViaTextutil(url: url, cancellationToken: cancellationToken)
            return fallbackText.components(separatedBy: .newlines).map { ParsedParagraph(headingLevel: 0, text: $0) }
        }
        return delegate.paragraphs
    }

    public static func extractTextViaTextutil(url: URL, cancellationToken: CancellationToken? = nil) throws -> String {
        let res = try SafeProcessRunner.run(
            executablePath: "/usr/bin/textutil",
            arguments: ["-convert", "txt", "-stdout", url.path],
            timeoutSeconds: 15,
            cancellationToken: cancellationToken
        )
        guard res.exitCode == 0, let str = String(data: res.stdout, encoding: .utf8) else {
            throw ConversionError.conversionFailed("无法解析文档内容：\(url.lastPathComponent)")
        }
        return str
    }

    /// 携带原始文档属性（纸张尺寸、页边距等）的富文本载入结果
    public struct RichDocumentPayload {
        public let attributedString: NSAttributedString
        public let paperSize: NSSize
        public let topMargin: CGFloat
        public let bottomMargin: CGFloat
        public let leftMargin: CGFloat
        public let rightMargin: CGFloat
    }

    /// 同进程直接加载 Word/RTF 为富文本与原始页面属性（保留表格 NSTextTable、内嵌图片 NSTextAttachment、字体、颜色、对齐与页边距）
    public static func loadRichDocumentFromWord(url: URL) throws -> RichDocumentPayload {
        let ext = url.pathExtension.lowercased()
        let docType: NSAttributedString.DocumentType
        switch ext {
        case "docx": docType = .officeOpenXML
        case "doc":  docType = .docFormat
        case "rtf":  docType = .rtf
        default:     docType = .officeOpenXML
        }

        var docAttrs: NSDictionary?
        if let attr = try? NSAttributedString(
            url: url,
            options: [.documentType: docType],
            documentAttributes: &docAttrs
        ), attr.length > 0 {
            let paper = (docAttrs?[NSAttributedString.DocumentAttributeKey.paperSize] as? NSValue)?.sizeValue
                ?? NSSize(width: 595.2, height: 841.8)
            let validPaper = (paper.width >= 200 && paper.height >= 200) ? paper : NSSize(width: 595.2, height: 841.8)
            let top = (docAttrs?[NSAttributedString.DocumentAttributeKey.topMargin] as? CGFloat) ?? 54
            let bottom = (docAttrs?[NSAttributedString.DocumentAttributeKey.bottomMargin] as? CGFloat) ?? 54
            let left = (docAttrs?[NSAttributedString.DocumentAttributeKey.leftMargin] as? CGFloat) ?? 54
            let right = (docAttrs?[NSAttributedString.DocumentAttributeKey.rightMargin] as? CGFloat) ?? 54

            return RichDocumentPayload(
                attributedString: normalizeAttributedStringForPrint(attr),
                paperSize: validPaper,
                topMargin: max(24, min(144, top)),
                bottomMargin: max(24, min(144, bottom)),
                leftMargin: max(24, min(144, left)),
                rightMargin: max(24, min(144, right))
            )
        }

        // 若特殊文档无法被 AppKit 直接解码，回退到纯 XMLParser 结构化组装富文本
        let paragraphs = try parseDocx(url: url)
        return RichDocumentPayload(
            attributedString: buildAttributedString(fromParagraphs: paragraphs),
            paperSize: NSSize(width: 595.2, height: 841.8),
            topMargin: 54,
            bottomMargin: 54,
            leftMargin: 54,
            rightMargin: 54
        )
    }

    public static func loadRichTextFromWord(url: URL) throws -> NSAttributedString {
        try loadRichDocumentFromWord(url: url).attributedString
    }

    /// 使用同进程 AppKit TextKit (NSTextView + NSPrintOperation) 高保真导出 PDF：
    /// 完整保留表格边框 (NSTextTable)、内嵌图片 (NSTextAttachment)、颜色、字体、对齐与原始页边距，零外部软件、零弹窗；
    /// 若在无 GUI 环境下不可用则自动无缝降级到后台 CoreText 引擎。
    public static func renderRichDocumentToPDF(
        _ payload: RichDocumentPayload,
        to destinationURL: URL,
        cancellationToken: CancellationToken? = nil
    ) throws {
        try cancellationToken?.throwIfCancelled()
        guard payload.attributedString.length > 0 else {
            throw ConversionError.invalidInput("文档内容为空，无法生成 PDF")
        }

        let stagedURL = OutputPathResolver.stagedFileURL(for: destinationURL)
        var committed = false
        defer {
            if !committed {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: destinationURL)
            }
        }

        let contentW = max(200, payload.paperSize.width - payload.leftMargin - payload.rightMargin)
        let preparedAttr = constrainInlineAttachments(payload.attributedString, maxWidth: contentW)
        // 为后台 CoreText 降级路径保留独立不可变副本，杜绝超时后与主线程 NSPrintOperation 并发读写同一属性串
        let fallbackAttr = NSAttributedString(attributedString: preparedAttr)

        final class PrintRunState {
            let lock = NSLock()
            var printOK = false
            var timedOut = false
            var completed = false
        }
        let state = PrintRunState()

        // 超长文档（> 60,000 字）直接走 100% 后台 CoreText，避免主线程 NSPrintOperation 长时间冻结 UI
        let canUseMainPrint = (NSApp != nil) && (preparedAttr.length <= 60_000)

        let runPrintBlock: () -> Void = {
            state.lock.lock()
            let alreadyAborted = state.timedOut || (cancellationToken?.isCancelled == true)
            state.lock.unlock()
            if alreadyAborted {
                try? FileManager.default.removeItem(at: stagedURL)
                state.lock.lock()
                state.completed = true
                state.lock.unlock()
                return
            }

            let printInfo = NSPrintInfo()
            printInfo.paperSize = payload.paperSize
            printInfo.topMargin = payload.topMargin
            printInfo.bottomMargin = payload.bottomMargin
            printInfo.leftMargin = payload.leftMargin
            printInfo.rightMargin = payload.rightMargin
            printInfo.horizontalPagination = .fit
            printInfo.verticalPagination = .automatic
            printInfo.isHorizontallyCentered = false
            printInfo.isVerticallyCentered = false
            printInfo.jobDisposition = .save
            printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = stagedURL

            let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: contentW, height: 1000))
            textView.drawsBackground = true
            textView.backgroundColor = .white
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.textContainerInset = .zero
            textView.textContainer?.lineFragmentPadding = 0
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(width: contentW, height: CGFloat.greatestFiniteMagnitude)
            textView.textStorage?.setAttributedString(preparedAttr)

            if let lm = textView.layoutManager, let tc = textView.textContainer {
                lm.ensureLayout(for: tc)
                let used = lm.usedRect(for: tc)
                textView.frame = NSRect(x: 0, y: 0, width: contentW, height: max(used.height + 24, 100))
            }

            let op = NSPrintOperation(view: textView, printInfo: printInfo)
            op.showsPrintPanel = false
            op.showsProgressPanel = false
            let ok = op.run()

            state.lock.lock()
            let wasTimedOut = state.timedOut
            state.printOK = ok && !wasTimedOut
            state.completed = true
            state.lock.unlock()

            // 若后台已超时降级，由主线程在 op.run() 真正收尾后安全删除 stagedURL，防止残留与并发冲突
            if wasTimedOut || !ok {
                try? FileManager.default.removeItem(at: stagedURL)
            }
        }

        if canUseMainPrint {
            if Thread.isMainThread {
                runPrintBlock()
            } else {
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    runPrintBlock()
                    sem.signal()
                }
                let waitRes = sem.wait(timeout: .now() + 15.0)
                if waitRes == .timedOut {
                    state.lock.lock()
                    state.timedOut = true
                    state.printOK = false
                    state.lock.unlock()
                }
            }
        }

        try cancellationToken?.throwIfCancelled()

        state.lock.lock()
        let okToCommit = state.printOK && state.completed && !state.timedOut
        let stillRunningOnMain = canUseMainPrint && !state.completed
        state.lock.unlock()

        if okToCommit,
           PDFUtilities.withPDFKitLock({ (PDFDocument(url: stagedURL)?.pageCount ?? 0) > 0 }) {
            try OutputPathResolver.commitStagedFile(stagedURL, to: destinationURL)
            committed = true
            return
        }

        // 若 TextKit 打印不可用或超时，自动无缝降级到纯后台 CoreText（主线程仍在写 stagedURL 时绝不跨线程删除）
        if !stillRunningOnMain {
            try? FileManager.default.removeItem(at: stagedURL)
        }
        try renderAttributedStringToPDF(fallbackAttr, to: destinationURL, cancellationToken: cancellationToken)
        committed = true
    }

    /// 约束超宽的内嵌图片附件不超过页面内容宽度，防止导出 PDF 时图片被裁切
    private static func constrainInlineAttachments(_ source: NSAttributedString, maxWidth: CGFloat) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: source)
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            let currentSize: NSSize
            if let img = attachment.image {
                currentSize = img.size
            } else if let cell = attachment.attachmentCell as? NSTextAttachmentCell, let img = cell.image {
                currentSize = img.size
            } else {
                return
            }
            if currentSize.width > maxWidth && currentSize.width > 0 {
                let scale = maxWidth / currentSize.width
                let newSize = NSSize(width: maxWidth, height: max(1, currentSize.height * scale))
                attachment.bounds = NSRect(origin: .zero, size: newSize)
                attachment.image?.size = newSize
                if let cell = attachment.attachmentCell as? NSTextAttachmentCell {
                    cell.image?.size = newSize
                }
            }
        }
        return mutable
    }

    private static func normalizeAttributedStringForPrint(_ source: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: source)
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { value, range, _ in
            if value == nil {
                mutable.addAttribute(.foregroundColor, value: NSColor.black, range: range)
            }
        }
        return mutable
    }

    private static func buildAttributedString(fromParagraphs paragraphs: [ParsedParagraph]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = 5
        bodyPara.paragraphSpacing = 8

        let headingPara = NSMutableParagraphStyle()
        headingPara.paragraphSpacingBefore = 14
        headingPara.paragraphSpacing = 8

        for p in paragraphs {
            let line = p.text + "\n"
            if p.headingLevel > 0 {
                let size: CGFloat = p.headingLevel == 1 ? 20 : (p.headingLevel == 2 ? 16 : 14)
                result.append(NSAttributedString(string: line, attributes: [
                    .font: NSFont.boldSystemFont(ofSize: size),
                    .foregroundColor: NSColor.black,
                    .paragraphStyle: headingPara
                ]))
            } else {
                result.append(NSAttributedString(string: line, attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1.0),
                    .paragraphStyle: bodyPara
                ]))
            }
        }
        return result
    }

    // MARK: - 3. 100% 后台线程 CoreText 高清矢量 PDF 分页引擎（零阻塞、永不卡死）

    public static func renderAttributedStringToPDF(
        _ attributedString: NSAttributedString,
        to destinationURL: URL,
        cancellationToken: CancellationToken? = nil
    ) throws {
        try cancellationToken?.throwIfCancelled()
        guard attributedString.length > 0 else {
            throw ConversionError.invalidInput("文档内容为空，无法生成 PDF")
        }

        let stagedURL = OutputPathResolver.stagedFileURL(for: destinationURL)
        var committed = false
        defer {
            if !committed {
                OutputPathResolver.rollbackFailedOutput(stagedURL: stagedURL, finalURL: destinationURL)
            }
        }

        var mediaBox = CGRect(x: 0, y: 0, width: 595.2, height: 841.8) // 标准 A4 (72 DPI)
        guard let consumer = CGDataConsumer(url: stagedURL as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw ConversionError.conversionFailed("无法创建目标 PDF 文件")
        }

        let marginX: CGFloat = 54
        let marginY: CGFloat = 54
        let textRect = CGRect(
            x: marginX,
            y: marginY,
            width: mediaBox.width - marginX * 2,
            height: mediaBox.height - marginY * 2
        )

        let framesetter = CTFramesetterCreateWithAttributedString(attributedString as CFAttributedString)
        let nsString = attributedString.string as NSString
        let totalLength = attributedString.length
        var currentIndex = 0
        var pageSafetyCounter = 0
        let maxPages = 2000

        while currentIndex < totalLength && pageSafetyCounter < maxPages {
            try cancellationToken?.throwIfCancelled()
            autoreleasepool {
                let path = CGMutablePath()
                path.addRect(textRect)
                let frame = CTFramesetterCreateFrame(
                    framesetter,
                    CFRange(location: currentIndex, length: 0),
                    path,
                    nil
                )
                let visible = CTFrameGetVisibleStringRange(frame)
                if visible.length <= 0 {
                    // 按完整组合字符簇（含 Emoji / UTF-16 代理对）安全步进，绝不劈断代理对导致乱码
                    let seqRange = nsString.rangeOfComposedCharacterSequence(at: currentIndex)
                    currentIndex += max(1, seqRange.length)
                    return
                }

                ctx.beginPDFPage(nil)
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(mediaBox)
                CTFrameDraw(frame, ctx)
                ctx.endPDFPage()

                currentIndex += visible.length
                pageSafetyCounter += 1
            }
        }

        ctx.closePDF()
        guard pageSafetyCounter > 0 else {
            throw ConversionError.conversionFailed("未能排版出有效的 PDF 页面")
        }
        try OutputPathResolver.commitStagedFile(stagedURL, to: destinationURL)
        committed = true
    }

    // MARK: - 4. Markdown 富文本排版（支持直接 CoreText 导出 PDF / 长图）与 HTML 渲染

    public static func markdownToAttributedString(_ markdown: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let lines = markdown.components(separatedBy: .newlines)

        let bodyPara = NSMutableParagraphStyle()
        bodyPara.lineSpacing = 5.5
        bodyPara.paragraphSpacing = 8

        let codePara = NSMutableParagraphStyle()
        codePara.lineSpacing = 3.5
        codePara.paragraphSpacing = 4
        codePara.firstLineHeadIndent = 12
        codePara.headIndent = 12

        let quotePara = NSMutableParagraphStyle()
        quotePara.lineSpacing = 5
        quotePara.paragraphSpacing = 8
        quotePara.firstLineHeadIndent = 14
        quotePara.headIndent = 14

        var inCode = false
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode {
                result.append(NSAttributedString(string: raw + "\n", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                    .foregroundColor: NSColor(calibratedRed: 0.14, green: 0.18, blue: 0.26, alpha: 1),
                    .paragraphStyle: codePara
                ]))
                continue
            }
            if trimmed.isEmpty {
                result.append(NSAttributedString(string: "\n"))
                continue
            }
            if trimmed.hasPrefix("# ") {
                let p = NSMutableParagraphStyle()
                p.paragraphSpacingBefore = 12
                p.paragraphSpacing = 10
                result.append(NSAttributedString(string: String(trimmed.dropFirst(2)) + "\n", attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 22),
                    .foregroundColor: NSColor.black,
                    .paragraphStyle: p
                ]))
            } else if trimmed.hasPrefix("## ") {
                let p = NSMutableParagraphStyle()
                p.paragraphSpacingBefore = 10
                p.paragraphSpacing = 8
                result.append(NSAttributedString(string: String(trimmed.dropFirst(3)) + "\n", attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 17),
                    .foregroundColor: NSColor.black,
                    .paragraphStyle: p
                ]))
            } else if trimmed.hasPrefix("### ") {
                let p = NSMutableParagraphStyle()
                p.paragraphSpacingBefore = 8
                p.paragraphSpacing = 6
                result.append(NSAttributedString(string: String(trimmed.dropFirst(4)) + "\n", attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 14.5),
                    .foregroundColor: NSColor.black,
                    .paragraphStyle: p
                ]))
            } else if trimmed.hasPrefix("> ") {
                result.append(NSAttributedString(string: "▎ " + stripInlineMD(String(trimmed.dropFirst(2))) + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor(calibratedWhite: 0.35, alpha: 1),
                    .paragraphStyle: quotePara
                ]))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                result.append(NSAttributedString(string: "•  " + stripInlineMD(String(trimmed.dropFirst(2))) + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1),
                    .paragraphStyle: bodyPara
                ]))
            } else {
                result.append(NSAttributedString(string: stripInlineMD(trimmed) + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1),
                    .paragraphStyle: bodyPara
                ]))
            }
        }
        return result
    }

    private static let mdBoldRegex = try? NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#, options: [])
    private static let mdItalicRegex = try? NSRegularExpression(pattern: #"\*([^*]+)\*"#, options: [])
    private static let mdCodeRegex = try? NSRegularExpression(pattern: #"`([^`]+)`"#, options: [])
    private static let mdLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)]+)\)"#, options: [])

    private static func stripInlineMD(_ s: String) -> String {
        var out = s
        out = applyRegex(mdBoldRegex, to: out, template: "$1")
        out = applyRegex(mdItalicRegex, to: out, template: "$1")
        out = applyRegex(mdCodeRegex, to: out, template: "$1")
        out = applyRegex(mdLinkRegex, to: out, template: "$1 ($2)")
        return out
    }

    public static func markdownToHTML(markdown: String, title: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        var htmlParts: [String] = []
        var inCodeBlock = false
        var codeBuffer: [String] = []
        var inUL = false
        var inOL = false

        func closeLists() {
            if inUL { htmlParts.append("</ul>"); inUL = false }
            if inOL { htmlParts.append("</ol>"); inOL = false }
        }

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                closeLists()
                if inCodeBlock {
                    htmlParts.append("<pre><code>\(htmlEscape(codeBuffer.joined(separator: "\n")))</code></pre>")
                    codeBuffer.removeAll()
                    inCodeBlock = false
                } else {
                    inCodeBlock = true
                }
                continue
            }
            if inCodeBlock {
                codeBuffer.append(raw)
                continue
            }
            if trimmed.isEmpty { closeLists(); continue }
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                closeLists()
                htmlParts.append("<hr/>")
                continue
            }
            if trimmed.hasPrefix("#### ") {
                closeLists(); htmlParts.append("<h4>\(renderInlineMarkdown(String(trimmed.dropFirst(5))))</h4>")
            } else if trimmed.hasPrefix("### ") {
                closeLists(); htmlParts.append("<h3>\(renderInlineMarkdown(String(trimmed.dropFirst(4))))</h3>")
            } else if trimmed.hasPrefix("## ") {
                closeLists(); htmlParts.append("<h2>\(renderInlineMarkdown(String(trimmed.dropFirst(3))))</h2>")
            } else if trimmed.hasPrefix("# ") {
                closeLists(); htmlParts.append("<h1>\(renderInlineMarkdown(String(trimmed.dropFirst(2))))</h1>")
            } else if trimmed.hasPrefix("> ") {
                closeLists(); htmlParts.append("<blockquote>\(renderInlineMarkdown(String(trimmed.dropFirst(2))))</blockquote>")
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if inOL { htmlParts.append("</ol>"); inOL = false }
                if !inUL { htmlParts.append("<ul>"); inUL = true }
                htmlParts.append("<li>\(renderInlineMarkdown(String(trimmed.dropFirst(2))))</li>")
            } else if let dotRange = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                if inUL { htmlParts.append("</ul>"); inUL = false }
                if !inOL { htmlParts.append("<ol>"); inOL = true }
                htmlParts.append("<li>\(renderInlineMarkdown(String(trimmed[dotRange.upperBound...])))</li>")
            } else {
                closeLists()
                htmlParts.append("<p>\(renderInlineMarkdown(trimmed))</p>")
            }
        }
        closeLists()
        if inCodeBlock {
            htmlParts.append("<pre><code>\(htmlEscape(codeBuffer.joined(separator: "\n")))</code></pre>")
        }

        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head><meta charset="UTF-8"/><title>\(htmlEscape(title))</title>
        <style>
          body { font-family: -apple-system, "PingFang SC", sans-serif; color: #1f2937; line-height: 1.72; max-width: 780px; margin: 0 auto; padding: 28px 32px; }
          h1 { font-size: 24px; border-bottom: 1px solid #e5e7eb; padding-bottom: 8px; }
          code { background: #f3f4f6; padding: 2px 6px; border-radius: 4px; font-family: "SF Mono", Menlo, monospace; }
          pre { background: #f8fafc; border: 1px solid #e2e8f0; border-radius: 8px; padding: 14px; overflow-x: auto; }
          blockquote { margin: 1em 0; padding: 8px 16px; border-left: 3.5px solid #3b82f6; background: #f8fafc; color: #475569; }
        </style></head>
        <body>\(htmlParts.joined(separator: "\n"))</body></html>
        """
    }

    private static func renderInlineMarkdown(_ text: String) -> String {
        var s = htmlEscape(text)
        s = applyRegex(mdCodeRegex, to: s, template: "<code>$1</code>")
        s = applyRegex(mdBoldRegex, to: s, template: "<strong>$1</strong>")
        s = applyRegex(mdItalicRegex, to: s, template: "<em>$1</em>")
        s = renderSafeMarkdownLinks(in: s)
        return s
    }

    private static func applyRegex(_ regex: NSRegularExpression?, to input: String, template: String) -> String {
        guard let regex = regex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }

    /// 渲染 Markdown 链接并对 href 执行安全协议白名单校验（拦截 javascript:/data:/vbscript: 等 XSS 载荷）
    private static func renderSafeMarkdownLinks(in escaped: String) -> String {
        guard let regex = mdLinkRegex else { return escaped }
        let ns = escaped as NSString
        let matches = regex.matches(in: escaped, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return escaped }

        var result = ""
        var lastLoc = 0
        for m in matches {
            if m.range.location > lastLoc {
                result += ns.substring(with: NSRange(location: lastLoc, length: m.range.location - lastLoc))
            }
            let label = ns.substring(with: m.range(at: 1))
            let rawHref = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            let safeHref = sanitizeMarkdownHref(rawHref)
            result += "<a href=\"\(safeHref)\">\(label)</a>"
            lastLoc = m.range.location + m.range.length
        }
        if lastLoc < ns.length {
            result += ns.substring(from: lastLoc)
        }
        return result
    }

    private static func sanitizeMarkdownHref(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "#" }
        // 移除控制字符与空白后再检查协议前缀，防止 "java\tscript:" 等绕过
        let normalized = trimmed
            .unicodeScalars
            .filter { $0.value > 0x20 && $0.value != 0x7F }
            .map { Character($0) }
        let lower = String(normalized).lowercased()

        let allowedPrefixes = ["http://", "https://", "mailto:", "#", "/", "./", "../"]
        if allowedPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return trimmed
        }
        // 允许不含协议冒号的纯相对路径（如 "docs/guide.html"）
        let firstSlash = lower.firstIndex(of: "/") ?? lower.endIndex
        if let colon = lower.firstIndex(of: ":"), colon < firstSlash {
            return "#"
        }
        return trimmed
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

private final class DocxXMLDelegate: NSObject, XMLParserDelegate {
    private struct ActiveParagraph {
        var headingLevel: Int = 0
        var text: String = ""
    }

    var paragraphs: [DocxNativeEngine.ParsedParagraph] = []
    /// 使用段落栈替代扁平布尔标志，完美兼容 Word 文本框（<w:txbxContent>）内嵌套 <w:p> 不丢失外层正文
    private var paragraphStack: [ActiveParagraph] = []
    private var textDepth = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = elementName.components(separatedBy: ":").last ?? elementName
        if name == "p" {
            paragraphStack.append(ActiveParagraph())
        } else if name == "t", !paragraphStack.isEmpty {
            textDepth += 1
        } else if name == "br", !paragraphStack.isEmpty {
            paragraphStack[paragraphStack.count - 1].text += "\n"
        } else if name == "tab", !paragraphStack.isEmpty {
            paragraphStack[paragraphStack.count - 1].text += "\t"
        } else if name == "pStyle", !paragraphStack.isEmpty {
            if let val = attributeDict["w:val"] ?? attributeDict["val"] {
                let lower = val.lowercased()
                if lower.contains("heading1") || lower == "1" {
                    paragraphStack[paragraphStack.count - 1].headingLevel = 1
                } else if lower.contains("heading2") || lower == "2" {
                    paragraphStack[paragraphStack.count - 1].headingLevel = 2
                } else if lower.contains("heading3") || lower == "3" {
                    paragraphStack[paragraphStack.count - 1].headingLevel = 3
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if textDepth > 0, !paragraphStack.isEmpty {
            paragraphStack[paragraphStack.count - 1].text += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.components(separatedBy: ":").last ?? elementName
        if name == "t" {
            textDepth = max(0, textDepth - 1)
        } else if name == "p", let finished = paragraphStack.popLast() {
            paragraphs.append(DocxNativeEngine.ParsedParagraph(headingLevel: finished.headingLevel, text: finished.text))
        }
    }
}
