import Foundation
import HaloCore

/// 统一装配所有独立转换模块（新增格式只需实现 FileConverter 并在此注册一行即可）
public enum DefaultConverterRegistry {
    public static func make() -> ConverterRegistry {
        let registry = ConverterRegistry()
        registry.register(ImageConverter())
        registry.register(PDFConverter())
        registry.register(DocumentConverter())
        registry.register(MediaConverter())
        registry.register(ChecksumConverter())
        return registry
    }
}
