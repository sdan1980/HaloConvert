import Foundation

/// 转换动作唯一标识与参数负载
public struct ConversionAction: Equatable, Hashable {
    public let converterID: String
    public let operationID: String
    public let targetFormat: String
    public let quality: QualityPreset?
    public let extraOptions: [String: String]
    public let displayTitle: String

    public init(
        converterID: String,
        operationID: String,
        targetFormat: String,
        quality: QualityPreset? = nil,
        extraOptions: [String: String] = [:],
        displayTitle: String
    ) {
        self.converterID = converterID
        self.operationID = operationID
        self.targetFormat = targetFormat
        self.quality = quality
        self.extraOptions = extraOptions
        self.displayTitle = displayTitle
    }
}

/// 径向菜单树形节点（有 children 则展开下一环；无 children 则点击叶子节点直接执行 action）
public struct ConversionNode: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let sfSymbol: String?
    public let children: [ConversionNode]
    public let action: ConversionAction?

    public var isLeaf: Bool {
        children.isEmpty && action != nil
    }

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        sfSymbol: String? = nil,
        children: [ConversionNode] = [],
        action: ConversionAction? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.sfSymbol = sfSymbol
        self.children = children
        self.action = action
    }

    /// 快捷生成标准三档质量子节点
    public static func qualityChildren(
        prefixID: String,
        converterID: String,
        operationID: String,
        targetFormat: String,
        extraOptions: [String: String] = [:],
        titlePrefix: String
    ) -> [ConversionNode] {
        QualityPreset.allCases.map { preset in
            ConversionNode(
                id: "\(prefixID).\(preset.rawValue)",
                title: preset.title,
                subtitle: preset.subtitle,
                action: ConversionAction(
                    converterID: converterID,
                    operationID: operationID,
                    targetFormat: targetFormat,
                    quality: preset,
                    extraOptions: extraOptions,
                    displayTitle: "\(titlePrefix) · \(preset.title)"
                )
            )
        }
    }
}
