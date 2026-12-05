import SwiftUI
import CoreGraphics

/// 等宽平行缝隙 + 4角平滑圆角的花瓣环形扇区 Shape
/// 角度约定：0° 在正上方（12 点钟方向），顺时针递增
public struct RoundedSectorShape: Shape {
    public var innerRadius: CGFloat
    public var outerRadius: CGFloat
    public var startAngleDeg: Double
    public var endAngleDeg: Double
    public var gapWidth: CGFloat
    public var cornerRadius: CGFloat

    public init(
        innerRadius: CGFloat,
        outerRadius: CGFloat,
        startAngleDeg: Double,
        endAngleDeg: Double,
        gapWidth: CGFloat = 4.6,
        cornerRadius: CGFloat = 8.0
    ) {
        self.innerRadius = innerRadius
        self.outerRadius = outerRadius
        self.startAngleDeg = startAngleDeg
        self.endAngleDeg = endAngleDeg
        self.gapWidth = gapWidth
        self.cornerRadius = cornerRadius
    }

    public static func toRadians(_ degrees: Double) -> CGFloat {
        CGFloat((degrees - 90.0) * .pi / 180.0)
    }

    public static func polar(center: CGPoint, radius: CGFloat, radians: CGFloat) -> CGPoint {
        CGPoint(
            x: center.x + radius * cos(radians),
            y: center.y + radius * sin(radians)
        )
    }

    /// 计算扇区几何中心位置（用于水平正向放置图标与文字）
    public static func labelPosition(
        center: CGPoint,
        innerRadius: CGFloat,
        outerRadius: CGFloat,
        startAngleDeg: Double,
        endAngleDeg: Double
    ) -> CGPoint {
        let midRad = toRadians((startAngleDeg + endAngleDeg) / 2.0)
        let midR = (innerRadius + outerRadius) / 2.0
        return polar(center: center, radius: midR, radians: midRad)
    }

    public func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let rIn = max(1, innerRadius)
        let rOut = max(rIn + 2, outerRadius)

        let sRad = Self.toRadians(startAngleDeg)
        let eRad = Self.toRadians(endAngleDeg)

        // 当完整 360° 只有一个扇区时，画两条独立闭合子路径（外圆 + 反向内圆），避免 3 点钟方向出现径向接缝描边
        if (endAngleDeg - startAngleDeg) >= 359.5 {
            var full = Path()
            full.move(to: CGPoint(x: center.x + rOut, y: center.y))
            full.addArc(center: center, radius: rOut, startAngle: .radians(0), endAngle: .radians(.pi * 2), clockwise: false)
            full.closeSubpath()
            full.move(to: CGPoint(x: center.x + rIn, y: center.y))
            full.addArc(center: center, radius: rIn, startAngle: .radians(.pi * 2), endAngle: .radians(0), clockwise: true)
            full.closeSubpath()
            return full
        }

        let gapOut = (gapWidth / 2.0) / rOut
        let gapIn = (gapWidth / 2.0) / rIn

        let a1Out = sRad + gapOut
        let a2Out = eRad - gapOut
        let a1In = sRad + gapIn
        let a2In = eRad - gapIn

        guard a2Out > a1Out, a2In > a1In else { return Path() }

        let maxR = min(
            cornerRadius,
            (rOut - rIn) * 0.36,
            (a2In - a1In) * rIn * 0.38,
            (a2Out - a1Out) * rOut * 0.38
        )
        let crOut = max(1.0, maxR)
        let crIn = max(1.0, maxR * 0.85)
        let dOut = crOut / rOut
        let dIn = crIn / rIn

        let pOutStartArc = Self.polar(center: center, radius: rOut, radians: a1Out + dOut)
        let vOutEnd      = Self.polar(center: center, radius: rOut, radians: a2Out)
        let pOutEndRad   = Self.polar(center: center, radius: rOut - crOut, radians: a2Out)

        let pInEndRad    = Self.polar(center: center, radius: rIn + crIn, radians: a2In)
        let vInEnd       = Self.polar(center: center, radius: rIn, radians: a2In)
        let pInEndArc    = Self.polar(center: center, radius: rIn, radians: a2In - dIn)

        let vInStart     = Self.polar(center: center, radius: rIn, radians: a1In)
        let pInStartRad  = Self.polar(center: center, radius: rIn + crIn, radians: a1In)

        let pOutStartRad = Self.polar(center: center, radius: rOut - crOut, radians: a1Out)
        let vOutStart    = Self.polar(center: center, radius: rOut, radians: a1Out)

        var path = Path()
        path.move(to: pOutStartArc)
        path.addArc(
            center: center,
            radius: rOut,
            startAngle: .radians(Double(a1Out + dOut)),
            endAngle: .radians(Double(a2Out - dOut)),
            clockwise: false
        )
        path.addQuadCurve(to: pOutEndRad, control: vOutEnd)
        path.addLine(to: pInEndRad)
        path.addQuadCurve(to: pInEndArc, control: vInEnd)
        path.addArc(
            center: center,
            radius: rIn,
            startAngle: .radians(Double(a2In - dIn)),
            endAngle: .radians(Double(a1In + dIn)),
            clockwise: true
        )
        path.addQuadCurve(to: pInStartRad, control: vInStart)
        path.addLine(to: pOutStartRad)
        path.addQuadCurve(to: pOutStartArc, control: vOutStart)
        path.closeSubpath()
        return path
    }
}
