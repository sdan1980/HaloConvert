import Foundation
import CoreGraphics

/// 统一的三档输出质量预设（原图 / 均衡 / 轻巧）
public enum QualityPreset: String, CaseIterable, Codable, Identifiable {
    case original
    case balanced
    case compact

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: return L10n.t("原图", "Original")
        case .balanced: return L10n.t("均衡", "Balanced")
        case .compact: return L10n.t("轻巧", "Compact")
        }
    }

    public var subtitle: String {
        switch self {
        case .original: return L10n.t("无损 / 100%", "Lossless / 100%")
        case .balanced: return L10n.t("高细节小体积", "Crisp & Compact")
        case .compact: return L10n.t("最小体积", "Smallest Size")
        }
    }

    /// 有损图片格式（JPG / WebP / HEIC）的编码压缩质量 [0.0, 1.0]
    public var imageCompressionQuality: CGFloat {
        switch self {
        case .original: return 0.95
        case .balanced: return 0.78
        case .compact: return 0.55
        }
    }

    /// 图片缩放后的最大边长限制（nil 表示保持 100% 原始分辨率）
    public var maxImagePixelDimension: CGFloat? {
        switch self {
        case .original: return nil
        case .balanced: return 4096
        case .compact: return 1600
        }
    }

    /// PDF 栅格化渲染分辨率（DPI）
    public var pdfRenderDPI: CGFloat {
        switch self {
        case .original: return 300
        case .balanced: return 200
        case .compact: return 120
        }
    }

    /// GIF 导出帧率（fps）
    public var gifFrameRate: Double {
        switch self {
        case .original: return 24
        case .balanced: return 15
        case .compact: return 10
        }
    }

    /// GIF 最大宽度像素（控制动态图体积）
    public var gifMaxWidth: CGFloat {
        switch self {
        case .original: return 1280
        case .balanced: return 800
        case .compact: return 540
        }
    }

    public var filenameTag: String {
        switch self {
        case .original: return "原图"
        case .balanced: return "均衡"
        case .compact: return "轻巧"
        }
    }
}
