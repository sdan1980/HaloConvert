import Foundation
import CoreGraphics
import ImageIO

/// 纯 CoreGraphics + ImageIO 生成标准 Apple macOS AppIcon.icns（绕过 iconutil 兼容性坑）
/// 设计语言：macOS Big Sur~Sequoia 标准 Squircle 图标 + 6 瓣发光径向光环 + 中心转换内核

func renderIconPNG(pixelSize: Int) -> Data {
    let s = CGFloat(pixelSize)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS 标准安全留白（824/1024）
    let margin = s * 0.098
    let iconRect = CGRect(x: margin, y: margin, width: s - margin * 2, height: s - margin * 2)
    let cornerRadius = iconRect.width * 0.225
    let squirclePath = CGPath(
        roundedRect: iconRect,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    )

    // 底部柔和阴影
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.036,
        color: CGColor(colorSpace: colorSpace, components: [0.02, 0.05, 0.14, 0.34])
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.08, 0.22, 0.56, 1.0])!)
    ctx.fillPath()
    ctx.restoreGState()

    // 裁剪在圆角底板内绘制主视觉
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    // 主背景渐变（深邃蓝紫 → 明亮科技天青）
    let bgColors = [
        CGColor(colorSpace: colorSpace, components: [0.07, 0.14, 0.36, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.11, 0.36, 0.78, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.16, 0.64, 0.94, 1.0])!
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: iconRect.minX, y: iconRect.minY),
            end: CGPoint(x: iconRect.maxX, y: iconRect.maxY),
            options: []
        )
    }

    // 顶部细腻玻璃高光
    let sheenColors = [
        CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.26])!,
        CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.0])!
    ] as CFArray
    if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sheenGrad,
            start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
            end: CGPoint(x: iconRect.midX, y: iconRect.midY),
            options: []
        )
    }

    // 中心 6 瓣圆角径向光环（HaloConvert 标志性多级花瓣视觉）
    let center = CGPoint(x: s / 2.0, y: s / 2.0)
    let rIn = iconRect.width * 0.195
    let rOut = iconRect.width * 0.375
    let petalCount = 6
    let gapDeg: CGFloat = 10.0
    let stepDeg: CGFloat = 360.0 / CGFloat(petalCount)

    for i in 0..<petalCount {
        let startDeg = 90.0 - stepDeg / 2.0 + CGFloat(i) * stepDeg + gapDeg / 2.0
        let endDeg = 90.0 - stepDeg / 2.0 + CGFloat(i + 1) * stepDeg - gapDeg / 2.0
        let a1 = startDeg * .pi / 180.0
        let a2 = endDeg * .pi / 180.0

        let petal = CGMutablePath()
        petal.addArc(center: center, radius: rOut, startAngle: a1, endAngle: a2, clockwise: false)
        petal.addArc(center: center, radius: rIn, startAngle: a2, endAngle: a1, clockwise: true)
        petal.closeSubpath()

        let isHighlighted = (i == 0)
        ctx.saveGState()
        ctx.addPath(petal)
        if isHighlighted {
            // 顶部高亮激活花瓣（纯白发光）
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.96])!)
        } else {
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.36])!)
        }
        ctx.fillPath()

        ctx.addPath(petal)
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, isHighlighted ? 0.95 : 0.58])!)
        ctx.setLineWidth(max(1.0, s * 0.008))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // 外环微妙光晕细圆环
    ctx.saveGState()
    let haloRadius = iconRect.width * 0.42
    ctx.addEllipse(in: CGRect(x: center.x - haloRadius, y: center.y - haloRadius, width: haloRadius * 2, height: haloRadius * 2))
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.22])!)
    ctx.setLineWidth(max(1.0, s * 0.009))
    ctx.strokePath()
    ctx.restoreGState()

    // 中心锚点圆核
    let coreR = iconRect.width * 0.135
    let coreRect = CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)
    ctx.saveGState()
    ctx.addEllipse(in: coreRect)
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.95])!)
    ctx.fillPath()

    // 圆核内双向转换极简箭头符号
    let arrowR = coreR * 0.46
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.10, 0.38, 0.82, 1.0])!)
    ctx.setLineWidth(max(1.2, s * 0.017))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.addArc(center: center, radius: arrowR, startAngle: 0.28 * .pi, endAngle: 1.08 * .pi, clockwise: false)
    ctx.strokePath()
    ctx.addArc(center: center, radius: arrowR, startAngle: 1.28 * .pi, endAngle: 2.08 * .pi, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // 精致内描边
    ctx.addPath(squirclePath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.28])!)
    ctx.setLineWidth(max(1.0, s * 0.010))
    ctx.strokePath()
    ctx.restoreGState()

    let cgImage = ctx.makeImage()!
    let outData = NSMutableData()
    let dest = CGImageDestinationCreateWithData(outData as CFMutableData, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else {
        fatalError("PNG 编码失败（尺寸：\(pixelSize)px）")
    }
    return outData as Data
}

func buildICNS(to outputURL: URL) throws {
    let entries: [(type: String, size: Int)] = [
        ("icp4", 16),
        ("icp5", 32),
        ("ic11", 32),
        ("icp6", 64),
        ("ic12", 64),
        ("ic07", 128),
        ("ic13", 256),
        ("ic08", 256),
        ("ic14", 512),
        ("ic09", 512),
        ("ic10", 1024)
    ]

    var chunks = Data()
    var cache: [Int: Data] = [:]

    for entry in entries {
        let png = cache[entry.size] ?? {
            let d = renderIconPNG(pixelSize: entry.size)
            cache[entry.size] = d
            return d
        }()
        chunks.append(Data(entry.type.utf8))
        var chunkLen = UInt32(8 + png.count).bigEndian
        withUnsafeBytes(of: &chunkLen) { chunks.append(contentsOf: $0) }
        chunks.append(png)
    }

    var icns = Data("icns".utf8)
    var totalLen = UInt32(8 + chunks.count).bigEndian
    withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
    icns.append(chunks)

    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try icns.write(to: outputURL, options: .atomic)
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon <output.icns>\n", stderr)
    exit(1)
}

let outPath = CommandLine.arguments[1]
try buildICNS(to: URL(fileURLWithPath: outPath))
print("Generated AppIcon.icns at \(outPath)")
