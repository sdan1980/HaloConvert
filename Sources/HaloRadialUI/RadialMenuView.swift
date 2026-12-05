import SwiftUI
import AppKit
import ImageIO
import HaloCore

/// 纯函数径向几何布局计算器（保证无论节点数量多少，外环总展开角度永不超过 320°，绝不首尾重叠）
public enum RadialLayoutCalculator {
    public struct ArcSpan: Equatable {
        public let startAngle: Double
        public let endAngle: Double
        public var midAngle: Double { (startAngle + endAngle) / 2.0 }
        public var width: Double { endAngle - startAngle }
    }

    public static func ring1Spans(count: Int) -> [ArcSpan] {
        guard count > 0 else { return [] }
        let step = 360.0 / Double(count)
        let offset = -step / 2.0
        return (0..<count).map { idx in
            let s = offset + Double(idx) * step
            return ArcSpan(startAngle: s, endAngle: s + step)
        }
    }

    public static func outerRingSpans(
        count: Int,
        parentMidAngle: Double,
        preferredTotalSpan: Double,
        minPerSector: Double,
        maxPerSector: Double,
        maxTotalSpan: Double = 320.0
    ) -> [ArcSpan] {
        guard count > 0 else { return [] }
        let rawPer = min(maxPerSector, max(minPerSector, preferredTotalSpan / Double(count)))
        let cappedPer = min(rawPer, maxTotalSpan / Double(count))
        let total = cappedPer * Double(count)
        let startBase = parentMidAngle - total / 2.0
        return (0..<count).map { idx in
            let s = startBase + Double(idx) * cappedPer
            return ArcSpan(startAngle: s, endAngle: s + cappedPer)
        }
    }
}

public final class RadialMenuViewModel: ObservableObject {
    public struct HubSummary: Equatable {
        public let badge: String
        public let title: String
        public let subtitle: String
        public let accentHex: String
    }

    public struct HubFileItem: Identifiable {
        public let id: String
        public let url: URL
        public let name: String
        public let sizeText: String
        public let icon: NSImage
        public let isThumbnail: Bool
    }

    @Published public var inputURLs: [URL] = []
    @Published public var rootNodes: [ConversionNode] = []
    @Published public var hubSummary: HubSummary = HubSummary(badge: "FILE", title: "", subtitle: "", accentHex: "#64748b")
    @Published public var hubItems: [HubFileItem] = []
    @Published public var totalFileCount: Int = 0
    @Published public var isCenterHovered: Bool = false
    @Published public var selectedRing1Index: Int? = nil
    @Published public var selectedRing2Index: Int? = nil
    @Published public var appeared: Bool = false

    public var enableHaptics: Bool = true
    public var onSelectAction: ((ConversionAction) -> Void)?
    public var onDismiss: (() -> Void)?

    private var appearWorkItem: DispatchWorkItem?
    private var isActionCommitted: Bool = false
    private var thumbnailLoadToken: Int = 0

    public init() {}

    public func configure(
        urls: [URL],
        nodes: [ConversionNode],
        enableHaptics: Bool,
        initiallyCenterHovered: Bool = false
    ) {
        appearWorkItem?.cancel()
        appearWorkItem = nil
        isActionCommitted = false
        thumbnailLoadToken &+= 1
        let currentToken = thumbnailLoadToken

        let validFiles = urls.filter { !$0.hasDirectoryPath }
        self.inputURLs = urls
        self.rootNodes = nodes
        self.totalFileCount = validFiles.count
        // 超大批量多选（> 20 个文件）时先秒出占位摘要，将跨目录/NAS 的 stat 总大小聚合放到后台异步回填，避免阻塞主线程
        if validFiles.count > 20 {
            let kind = FileClassifier.classify(urls: validFiles)
            let quickSummary: HubSummary
            switch kind {
            case .multipleImages:
                quickSummary = HubSummary(
                    badge: "×\(validFiles.count)",
                    title: L10n.plural(validFiles.count, zh: "\(validFiles.count) 张图片", enSingular: "1 Image", enPlural: "\(validFiles.count) Images"),
                    subtitle: L10n.t("批量 / 合并", "Batch / Merge"),
                    accentHex: "#0ea5e9"
                )
            case .multiplePDFs:
                quickSummary = HubSummary(
                    badge: "×\(validFiles.count)",
                    title: L10n.plural(validFiles.count, zh: "\(validFiles.count) 份 PDF", enSingular: "1 PDF", enPlural: "\(validFiles.count) PDFs"),
                    subtitle: L10n.t("合并文档", "Merge PDFs"),
                    accentHex: "#ef4444"
                )
            default:
                quickSummary = HubSummary(
                    badge: "×\(validFiles.count)",
                    title: L10n.plural(validFiles.count, zh: "\(validFiles.count) 个文件", enSingular: "1 File", enPlural: "\(validFiles.count) Files"),
                    subtitle: L10n.t("计算大小中…", "Calculating…"),
                    accentHex: "#64748b"
                )
            }
            self.hubSummary = quickSummary
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let totalSize = FileClassifier.formattedTotalSize(urls: validFiles)
                guard !totalSize.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self = self, self.thumbnailLoadToken == currentToken else { return }
                    let cur = self.hubSummary
                    self.hubSummary = HubSummary(
                        badge: cur.badge,
                        title: cur.title,
                        subtitle: totalSize,
                        accentHex: cur.accentHex
                    )
                }
            }
        } else {
            let rawSummary = FileClassifier.hubSummary(for: urls)
            self.hubSummary = HubSummary(
                badge: rawSummary.badge,
                title: rawSummary.title,
                subtitle: rawSummary.subtitle,
                accentHex: rawSummary.accentHex
            )
        }

        // 先同步装载系统真实文件图标（毫秒级零阻塞），供中心锚点与悬停清单即时展示
        let previewFiles = Array(validFiles.prefix(5))
        self.hubItems = previewFiles.enumerated().map { idx, url in
            let sysIcon = NSWorkspace.shared.icon(forFile: url.path)
            return HubFileItem(
                id: "\(idx)-\(url.path)",
                url: url,
                name: url.lastPathComponent,
                sizeText: FileClassifier.formattedFileSize(url: url),
                icon: sysIcon,
                isThumbnail: false
            )
        }

        // 异步为前 3 个图片文件生成 96px 轻量 EXIF 正向真实缩略图
        let thumbCandidates: [(Int, URL)] = previewFiles.prefix(3).enumerated().compactMap { idx, url in
            let ext = url.pathExtension.lowercased()
            return FileClassifier.imageExtensions.contains(ext) ? (idx, url) : nil
        }
        if !thumbCandidates.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var loaded: [(Int, NSImage)] = []
                for (idx, url) in thumbCandidates {
                    if let thumb = Self.makeImageThumbnail(for: url, maxPixelSize: 96) {
                        loaded.append((idx, thumb))
                    }
                }
                guard !loaded.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self = self, self.thumbnailLoadToken == currentToken else { return }
                    var updated = self.hubItems
                    for (idx, thumb) in loaded where idx < updated.count {
                        let old = updated[idx]
                        updated[idx] = HubFileItem(
                            id: old.id,
                            url: old.url,
                            name: old.name,
                            sizeText: old.sizeText,
                            icon: thumb,
                            isThumbnail: true
                        )
                    }
                    self.hubItems = updated
                }
            }
        }

        self.isCenterHovered = initiallyCenterHovered && !validFiles.isEmpty
        self.selectedRing1Index = nil
        self.selectedRing2Index = nil
        self.enableHaptics = enableHaptics
        self.appeared = false

        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                self.appeared = true
            }
        }
        self.appearWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015, execute: item)
    }

    public func setCenterHovered(_ hovered: Bool) {
        let target = hovered && totalFileCount > 0
        guard isCenterHovered != target else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            isCenterHovered = target
            // 光标回到中心圆查看文件信息光环时，收起外圈子功能环，确保同一同心轨道零重叠
            if target {
                selectedRing1Index = nil
                selectedRing2Index = nil
            }
        }
    }

    public func resetPendingAnimations() {
        appearWorkItem?.cancel()
        appearWorkItem = nil
        thumbnailLoadToken &+= 1
        isCenterHovered = false
    }

    private static func makeImageThumbnail(for url: URL, maxPixelSize: Int) -> NSImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// 幂等提交转换动作：同一光环会话内仅允许触发一次，彻底杜绝快速双击叶子节点重复执行两次转换
    @discardableResult
    public func commitAction(_ action: ConversionAction) -> Bool {
        guard !isActionCommitted else { return false }
        isActionCommitted = true
        triggerHaptic()
        onSelectAction?(action)
        return true
    }

    public func triggerHaptic() {
        guard enableHaptics else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

public struct RadialMenuView: View {
    @ObservedObject public var viewModel: RadialMenuViewModel
    @Environment(\.colorScheme) private var colorScheme

    private let canvasSize: CGFloat = 440
    private let centerRadius: CGFloat = 43
    private let r1In: CGFloat = 49
    private let r1Out: CGFloat = 96
    private let r2In: CGFloat = 102
    private let r2Out: CGFloat = 144
    private let r3In: CGFloat = 150
    private let r3Out: CGFloat = 192

    public init(viewModel: RadialMenuViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let center = CGPoint(x: canvasSize / 2, y: canvasSize / 2)
        let summary = viewModel.hubSummary

        ZStack {
            // 点击空白背景区域立即关闭
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    viewModel.onDismiss?()
                }

            ring3Layer(center: center)
            ring2Layer(center: center)
            ring1Layer(center: center)

            // 中心只读文件身份锚点（不再切换“取消”，悬停自动浮出完整文件名/多选清单）
            CenterHubView(
                summary: summary,
                items: viewModel.hubItems,
                totalFileCount: viewModel.totalFileCount,
                radius: centerRadius,
                isHovered: viewModel.isCenterHovered,
                colorScheme: colorScheme,
                onHoverChanged: { hovering in
                    viewModel.setCenterHovered(hovering)
                }
            )
            .zIndex(10)

            // 第一环外侧同心信息光环（复用第二环轨道 r=102..148，彻底零遮挡第一环功能区，鼠标滑出中心圆即刻淡出让位给二/三级环）
            if viewModel.totalFileCount > 0 {
                CenterInfoHaloView(
                    center: center,
                    innerRadius: r2In,
                    summary: summary,
                    items: viewModel.hubItems,
                    totalFileCount: viewModel.totalFileCount,
                    colorScheme: colorScheme
                )
                .scaleEffect(viewModel.isCenterHovered ? 1.0 : 0.94)
                .opacity(viewModel.isCenterHovered ? 1.0 : 0.0)
                .animation(.easeOut(duration: 0.12), value: viewModel.isCenterHovered)
                .allowsHitTesting(false)
                .zIndex(8)
            }
        }
        .frame(width: canvasSize, height: canvasSize)
        .scaleEffect(viewModel.appeared ? 1.0 : 0.84)
        .opacity(viewModel.appeared ? 1.0 : 0.0)
    }

    @ViewBuilder
    private func ring1Layer(center: CGPoint) -> some View {
        if !viewModel.rootNodes.isEmpty {
            let spans = RadialLayoutCalculator.ring1Spans(count: viewModel.rootNodes.count)
            let hasRing2 = (activeRing1Context?.children.isEmpty == false)

            ZStack {
                ForEach(Array(viewModel.rootNodes.enumerated()), id: \.element.id) { idx, node in
                    let span = spans[idx]
                    let isSelected = (viewModel.selectedRing1Index == idx)

                    SectorPetalView(
                        node: node,
                        center: center,
                        innerRadius: r1In,
                        outerRadius: r1Out,
                        startAngle: span.startAngle,
                        endAngle: span.endAngle,
                        isSelected: isSelected,
                        isDimmed: hasRing2 && !isSelected,
                        showIcon: true,
                        colorScheme: colorScheme,
                        onHoverChanged: { hovering in
                            if hovering {
                                viewModel.setCenterHovered(false)
                                viewModel.triggerHaptic()
                            }
                        },
                        onTap: {
                            handleRing1Tap(index: idx, node: node)
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func ring2Layer(center: CGPoint) -> some View {
        if let r1Info = activeRing1Context, !r1Info.children.isEmpty {
            let nodes2 = r1Info.children
            let spans = RadialLayoutCalculator.outerRingSpans(
                count: nodes2.count,
                parentMidAngle: r1Info.midAngle,
                preferredTotalSpan: 160.0,
                minPerSector: 32.0,
                maxPerSector: 46.0
            )
            let hasRing3 = (activeRing2Context?.selectedNode?.children.isEmpty == false)

            ZStack {
                ForEach(Array(nodes2.enumerated()), id: \.element.id) { idx, node in
                    let span = spans[idx]
                    let isSelected = (viewModel.selectedRing2Index == idx)

                    SectorPetalView(
                        node: node,
                        center: center,
                        innerRadius: r2In,
                        outerRadius: r2Out,
                        startAngle: span.startAngle,
                        endAngle: span.endAngle,
                        isSelected: isSelected,
                        isDimmed: hasRing3 && !isSelected,
                        showIcon: false,
                        colorScheme: colorScheme,
                        onHoverChanged: { hovering in
                            if hovering {
                                viewModel.setCenterHovered(false)
                                viewModel.triggerHaptic()
                            }
                        },
                        onTap: {
                            handleRing2Tap(index: idx, node: node)
                        }
                    )
                }
            }
            .transition(AnyTransition.scale(scale: 0.90).combined(with: AnyTransition.opacity))
        }
    }

    @ViewBuilder
    private func ring3Layer(center: CGPoint) -> some View {
        if let r2Info = activeRing2Context, let ring3Nodes = r2Info.selectedNode?.children, !ring3Nodes.isEmpty {
            let spans = RadialLayoutCalculator.outerRingSpans(
                count: ring3Nodes.count,
                parentMidAngle: r2Info.selectedMidAngle,
                preferredTotalSpan: 108.0,
                minPerSector: 27.0,
                maxPerSector: 34.0
            )

            ZStack {
                ForEach(Array(ring3Nodes.enumerated()), id: \.element.id) { idx, node in
                    let span = spans[idx]
                    SectorPetalView(
                        node: node,
                        center: center,
                        innerRadius: r3In,
                        outerRadius: r3Out,
                        startAngle: span.startAngle,
                        endAngle: span.endAngle,
                        isSelected: false,
                        isDimmed: false,
                        showIcon: false,
                        colorScheme: colorScheme,
                        onHoverChanged: { hovering in
                            if hovering {
                                viewModel.setCenterHovered(false)
                                viewModel.triggerHaptic()
                            }
                        },
                        onTap: {
                            if let action = node.action {
                                viewModel.commitAction(action)
                            }
                        }
                    )
                }
            }
            .transition(AnyTransition.scale(scale: 0.90).combined(with: AnyTransition.opacity))
        }
    }

    // MARK: - 交互逻辑

    private var activeRing1Context: (midAngle: Double, children: [ConversionNode])? {
        guard let idx = viewModel.selectedRing1Index,
              idx >= 0 && idx < viewModel.rootNodes.count else {
            return nil
        }
        let spans = RadialLayoutCalculator.ring1Spans(count: viewModel.rootNodes.count)
        return (spans[idx].midAngle, viewModel.rootNodes[idx].children)
    }

    private var activeRing2Context: (selectedMidAngle: Double, selectedNode: ConversionNode?)? {
        guard let r1 = activeRing1Context,
              let idx2 = viewModel.selectedRing2Index,
              idx2 >= 0 && idx2 < r1.children.count else {
            return nil
        }
        let spans = RadialLayoutCalculator.outerRingSpans(
            count: r1.children.count,
            parentMidAngle: r1.midAngle,
            preferredTotalSpan: 160.0,
            minPerSector: 32.0,
            maxPerSector: 46.0
        )
        return (spans[idx2].midAngle, r1.children[idx2])
    }

    private func handleRing1Tap(index: Int, node: ConversionNode) {
        viewModel.setCenterHovered(false)
        if node.isLeaf, let action = node.action {
            viewModel.commitAction(action)
            return
        }
        viewModel.triggerHaptic()
        withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
            if viewModel.selectedRing1Index == index {
                viewModel.selectedRing1Index = nil
                viewModel.selectedRing2Index = nil
            } else {
                viewModel.selectedRing1Index = index
                viewModel.selectedRing2Index = nil
            }
        }
    }

    private func handleRing2Tap(index: Int, node: ConversionNode) {
        viewModel.setCenterHovered(false)
        if node.isLeaf, let action = node.action {
            viewModel.commitAction(action)
            return
        }
        viewModel.triggerHaptic()
        withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
            if viewModel.selectedRing2Index == index {
                viewModel.selectedRing2Index = nil
            } else {
                viewModel.selectedRing2Index = index
            }
        }
    }
}

// MARK: - 单个圆角毛玻璃花瓣扇区组件

private struct SectorPetalView: View {
    let node: ConversionNode
    let center: CGPoint
    let innerRadius: CGFloat
    let outerRadius: CGFloat
    let startAngle: Double
    let endAngle: Double
    let isSelected: Bool
    let isDimmed: Bool
    let showIcon: Bool
    let colorScheme: ColorScheme
    let onHoverChanged: (Bool) -> Void
    let onTap: () -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        let shape = RoundedSectorShape(
            innerRadius: innerRadius,
            outerRadius: outerRadius,
            startAngleDeg: startAngle,
            endAngleDeg: endAngle
        )
        let pos = RoundedSectorShape.labelPosition(
            center: center,
            innerRadius: innerRadius,
            outerRadius: outerRadius,
            startAngleDeg: startAngle,
            endAngleDeg: endAngle
        )

        ZStack {
            VisualEffectView(
                material: colorScheme == .dark ? .hudWindow : .popover,
                blendingMode: .behindWindow,
                state: .active
            )
            .overlay(tintOverlay)
            .overlay(specularHighlightOverlay)
            .clipShape(shape)
            .overlay(
                shape.stroke(outerOutlineColor, lineWidth: isSelected ? 1.25 : 0.75)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14),
                radius: isHovering ? 9 : 6,
                x: 0,
                y: isHovering ? 4 : 2.5
            )

            VStack(spacing: 1.5) {
                if showIcon, let symbol = node.sfSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(primaryTextColor)
                }
                Text(node.title)
                    .font(.system(size: showIcon ? 11.5 : 12, weight: isSelected ? .semibold : .medium))
                    .foregroundColor(primaryTextColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if let sub = node.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 9, weight: .regular))
                        .foregroundColor(secondaryTextColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: 68)
            .position(x: pos.x, y: pos.y)
            .allowsHitTesting(false)
        }
        .scaleEffect(isHovering && !isDimmed ? 1.016 : 1.0)
        .opacity(effectiveOpacity)
        .contentShape(shape)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
            onHoverChanged(hovering)
        }
        .onTapGesture {
            onTap()
        }
    }

    private var effectiveOpacity: Double {
        if !isDimmed { return 1.0 }
        return isHovering ? 0.88 : 0.42
    }

    private var tintOverlay: Color {
        if isSelected {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.82 : 0.88)
        }
        if isHovering {
            return colorScheme == .dark ? Color.white.opacity(0.16) : Color.accentColor.opacity(0.12)
        }
        return colorScheme == .dark ? Color.black.opacity(0.24) : Color.white.opacity(0.32)
    }

    private var specularHighlightOverlay: LinearGradient {
        LinearGradient(
            gradient: Gradient(colors: [
                Color.white.opacity(isSelected ? 0.22 : (colorScheme == .dark ? 0.08 : 0.26)),
                Color.clear
            ]),
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var outerOutlineColor: Color {
        if isSelected {
            return Color.white.opacity(0.55)
        }
        if isHovering {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.65 : 0.45)
        }
        return colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.12)
    }

    private var primaryTextColor: Color {
        if isSelected { return .white }
        return colorScheme == .dark ? Color.white.opacity(0.95) : Color.black.opacity(0.86)
    }

    private var secondaryTextColor: Color {
        if isSelected { return Color.white.opacity(0.84) }
        return colorScheme == .dark ? Color.white.opacity(0.64) : Color.black.opacity(0.55)
    }
}

// MARK: - 中心只读文件锚点（真实系统图标 / 图片微缩图 / 批量叠卡 + 数量角标）

private struct CenterHubView: View {
    let summary: RadialMenuViewModel.HubSummary
    let items: [RadialMenuViewModel.HubFileItem]
    let totalFileCount: Int
    let radius: CGFloat
    let isHovered: Bool
    let colorScheme: ColorScheme
    let onHoverChanged: (Bool) -> Void

    var body: some View {
        ZStack {
            VisualEffectView(
                material: colorScheme == .dark ? .hudWindow : .popover,
                blendingMode: .behindWindow,
                state: .active
            )
            .overlay(colorScheme == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.46))
            .overlay(
                LinearGradient(
                    gradient: Gradient(colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.10 : 0.34),
                        Color.clear
                    ]),
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .clipShape(Circle())
            .overlay(
                Circle()
                    .stroke(
                        isHovered
                            ? Color.accentColor.opacity(colorScheme == .dark ? 0.65 : 0.48)
                            : (colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.12)),
                        lineWidth: isHovered ? 1.15 : 0.85
                    )
            )
            .overlay(
                Circle()
                    .inset(by: 1.0)
                    .stroke(colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.82), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.16), radius: 10, x: 0, y: 4)

            VStack(spacing: 2.5) {
                if totalFileCount > 1 {
                    multiFileIconStack
                } else if let first = items.first {
                    singleFileIcon(first)
                } else {
                    Text(summary.badge)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: summary.accentHex).opacity(0.92))
                        .cornerRadius(4)
                }

                Text(summary.title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(colorScheme == .dark ? Color.white.opacity(0.96) : Color.black.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: radius * 1.64)

                if !summary.subtitle.isEmpty {
                    Text(summary.subtitle)
                        .font(.system(size: 8.0, weight: .regular))
                        .foregroundColor(colorScheme == .dark ? Color.white.opacity(0.64) : Color.black.opacity(0.54))
                        .lineLimit(1)
                        .frame(maxWidth: radius * 1.45)
                }
            }
            .padding(.top, 2)
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(Circle())
        .onHover { hovering in
            onHoverChanged(hovering)
        }
        // 吸收中心圆点击，保持只读信息锚点（取消统一由点击空白区域或 Esc 触发）
        .onTapGesture {}
    }

    @ViewBuilder
    private func singleFileIcon(_ item: RadialMenuViewModel.HubFileItem) -> some View {
        if item.isThumbnail {
            Image(nsImage: item.icon)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 31, height: 31)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(colorScheme == .dark ? Color.white.opacity(0.32) : Color.white.opacity(0.90), lineWidth: 1.0)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 2, x: 0, y: 1)
        } else {
            Image(nsImage: item.icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 33, height: 33)
                .shadow(color: Color.black.opacity(0.12), radius: 1.5, x: 0, y: 1)
        }
    }

    private var multiFileIconStack: some View {
        let preview = Array(items.prefix(3))
        return ZStack(alignment: .topTrailing) {
            ZStack {
                if preview.count >= 3 {
                    stackedCard(preview[2], size: 25, angle: 11, xOffset: 5.5, yOffset: 1.5, opacity: 0.84)
                }
                if preview.count >= 2 {
                    stackedCard(preview[1], size: 26, angle: -10, xOffset: -5.5, yOffset: 1.5, opacity: 0.92)
                }
                if let front = preview.first {
                    stackedCard(front, size: 28, angle: 0, xOffset: 0, yOffset: 0, opacity: 1.0)
                }
            }
            .frame(width: 44, height: 32)

            Text("\(totalFileCount)")
                .font(Font(NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .bold)))
                .foregroundColor(.white)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.accentColor))
                .overlay(
                    Capsule()
                        .stroke(colorScheme == .dark ? Color.black.opacity(0.55) : Color.white.opacity(0.95), lineWidth: 1.1)
                )
                .shadow(color: Color.black.opacity(0.22), radius: 2, x: 0, y: 1)
                .offset(x: 4, y: -3)
        }
        .frame(height: 32)
    }

    @ViewBuilder
    private func stackedCard(
        _ item: RadialMenuViewModel.HubFileItem,
        size: CGFloat,
        angle: Double,
        xOffset: CGFloat,
        yOffset: CGFloat,
        opacity: Double
    ) -> some View {
        Group {
            if item.isThumbnail {
                Image(nsImage: item.icon)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(Color.white.opacity(colorScheme == .dark ? 0.36 : 0.92), lineWidth: 1.0)
                    )
            } else {
                Image(nsImage: item.icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size + 2, height: size + 2)
            }
        }
        .opacity(opacity)
        .shadow(color: Color.black.opacity(0.18), radius: 2, x: 0, y: 1)
        .rotationEffect(.degrees(angle))
        .offset(x: xOffset, y: yOffset)
    }
}

// MARK: - 第一环外侧同心信息光环（单文件顶弧轻弯排字 / 多选分段花瓣清单，严格零遮挡第一环）

private struct CenterInfoHaloView: View {
    let center: CGPoint
    let innerRadius: CGFloat
    let summary: RadialMenuViewModel.HubSummary
    let items: [RadialMenuViewModel.HubFileItem]
    let totalFileCount: Int
    let colorScheme: ColorScheme

    var body: some View {
        Group {
            if totalFileCount == 1, let first = items.first {
                SingleFileInfoArcView(
                    center: center,
                    innerRadius: innerRadius,
                    outerRadius: innerRadius + 34,
                    item: first,
                    colorScheme: colorScheme
                )
            } else {
                MultiFileInfoHaloView(
                    center: center,
                    innerRadius: innerRadius,
                    outerRadius: innerRadius + 46,
                    summary: summary,
                    items: items,
                    totalFileCount: totalFileCount,
                    colorScheme: colorScheme
                )
            }
        }
    }
}

private struct SingleFileInfoArcView: View {
    private struct CurvedGlyph {
        let text: String
        let angleDeg: Double
        let isSecondary: Bool
    }

    private struct ArcLayout {
        let startAngle: Double
        let endAngle: Double
        let iconAngleDeg: Double
        let glyphs: [CurvedGlyph]
    }

    let center: CGPoint
    let innerRadius: CGFloat
    let outerRadius: CGFloat
    let item: RadialMenuViewModel.HubFileItem
    let colorScheme: ColorScheme

    private var midRadius: CGFloat { (innerRadius + outerRadius) * 0.5 }

    var body: some View {
        let layout = Self.computeLayout(name: item.name, sizeText: item.sizeText, midRadius: midRadius)
        let shape = RoundedSectorShape(
            innerRadius: innerRadius,
            outerRadius: outerRadius,
            startAngleDeg: layout.startAngle,
            endAngleDeg: layout.endAngle,
            gapWidth: 0.0,
            cornerRadius: 11.0
        )
        let iconPos = RoundedSectorShape.polar(
            center: center,
            radius: midRadius,
            radians: RoundedSectorShape.toRadians(layout.iconAngleDeg)
        )

        ZStack {
            VisualEffectView(
                material: colorScheme == .dark ? .hudWindow : .popover,
                blendingMode: .behindWindow,
                state: .active
            )
            .overlay(colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.46))
            .overlay(
                LinearGradient(
                    gradient: Gradient(colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.10 : 0.30),
                        Color.clear
                    ]),
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .clipShape(shape)
            .overlay(
                shape.stroke(
                    colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.13),
                    lineWidth: 0.85
                )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.40 : 0.16),
                radius: 10,
                x: 0,
                y: 4
            )

            // 起始文件图标/微缩图（随起点弧度微倾）
            haloMiniIcon(item, size: 15)
                .rotationEffect(.degrees(layout.iconAngleDeg))
                .position(x: iconPos.x, y: iconPos.y)

            // 沿上半圆弧正向排布的完整文件名 + 体积字符（仅在 -78° ~ +78° 区间，绝不倒立）
            ForEach(Array(layout.glyphs.enumerated()), id: \.offset) { _, g in
                let pt = RoundedSectorShape.polar(
                    center: center,
                    radius: midRadius,
                    radians: RoundedSectorShape.toRadians(g.angleDeg)
                )
                Text(g.text)
                    .font(
                        g.isSecondary
                            ? Font(NSFont.monospacedDigitSystemFont(ofSize: 9.8, weight: .regular))
                            : .system(size: 11.0, weight: .medium)
                    )
                    .foregroundColor(
                        g.isSecondary
                            ? (colorScheme == .dark ? Color.white.opacity(0.62) : Color.black.opacity(0.50))
                            : (colorScheme == .dark ? Color.white.opacity(0.95) : Color.black.opacity(0.88))
                    )
                    .fixedSize()
                    .rotationEffect(.degrees(g.angleDeg))
                    .position(x: pt.x, y: pt.y)
            }
        }
    }

    private static func computeLayout(name: String, sizeText: String, midRadius: CGFloat) -> ArcLayout {
        let nameFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
        let sizeFont = NSFont.monospacedDigitSystemFont(ofSize: 9.8, weight: .regular)
        let tracking: CGFloat = 0.45
        let iconWidth: CGFloat = 15.0
        let iconGap: CGFloat = 6.0

        func measureChars(_ str: String, font: NSFont) -> [(String, CGFloat)] {
            str.map { ch in
                let s = String(ch)
                let w = (s as NSString).size(withAttributes: [.font: font]).width
                return (s, max(2.8, w) + tracking)
            }
        }

        let suffixText = sizeText.isEmpty ? "" : " · \(sizeText)"
        let suffixEntries = measureChars(suffixText, font: sizeFont)
        let suffixWidth = suffixEntries.reduce(CGFloat(0)) { $0 + $1.1 }

        // 上半圆最大文本弧长限制在 ~144° 以内，保证最两端字符倾角温和、始终正向易读
        let maxContentArcPx = midRadius * CGFloat(144.0 * .pi / 180.0)
        let maxNameArcPx = max(48.0, maxContentArcPx - iconWidth - iconGap - suffixWidth)

        var fittedName = name
        var nameEntries = measureChars(fittedName, font: nameFont)
        var nameWidth = nameEntries.reduce(CGFloat(0)) { $0 + $1.1 }

        if nameWidth > maxNameArcPx {
            let chars = Array(name)
            // 优先保留文件后缀与尾部标识，中间省略
            let extPartLen: Int = {
                if let dotIdx = chars.lastIndex(of: "."), chars.count - dotIdx <= 8 {
                    return min(chars.count - 2, (chars.count - dotIdx) + 3)
                }
                return min(6, max(2, chars.count / 3))
            }()
            var headLen = max(2, chars.count - extPartLen - 1)
            let tailLen = min(extPartLen, max(2, chars.count - 3))
            while headLen > 1 {
                let candidate = String(chars.prefix(headLen)) + "…" + String(chars.suffix(tailLen))
                let entries = measureChars(candidate, font: nameFont)
                let w = entries.reduce(CGFloat(0)) { $0 + $1.1 }
                if w <= maxNameArcPx || headLen <= 2 {
                    fittedName = candidate
                    nameEntries = entries
                    nameWidth = w
                    break
                }
                headLen -= 1
            }
        }

        let totalContentPx = iconWidth + iconGap + nameWidth + suffixWidth
        let pxToDeg = { (px: CGFloat) -> Double in
            Double(px / max(1, midRadius)) * 180.0 / .pi
        }

        let contentSpanDeg = pxToDeg(totalContentPx)
        let ribbonSpanDeg = max(62.0, min(168.0, contentSpanDeg + 22.0))
        let startContentDeg = -contentSpanDeg * 0.5
        let iconAngleDeg = startContentDeg + pxToDeg(iconWidth * 0.5)

        var cursorPx = iconWidth + iconGap
        var glyphs: [CurvedGlyph] = []
        glyphs.reserveCapacity(nameEntries.count + suffixEntries.count)

        for (ch, adv) in nameEntries {
            let midPx = cursorPx + adv * 0.5
            glyphs.append(CurvedGlyph(text: ch, angleDeg: startContentDeg + pxToDeg(midPx), isSecondary: false))
            cursorPx += adv
        }
        for (ch, adv) in suffixEntries {
            let midPx = cursorPx + adv * 0.5
            glyphs.append(CurvedGlyph(text: ch, angleDeg: startContentDeg + pxToDeg(midPx), isSecondary: true))
            cursorPx += adv
        }

        return ArcLayout(
            startAngle: -ribbonSpanDeg * 0.5,
            endAngle: ribbonSpanDeg * 0.5,
            iconAngleDeg: iconAngleDeg,
            glyphs: glyphs
        )
    }
}

private struct MultiFileInfoHaloView: View {
    private enum PetalContent {
        case file(RadialMenuViewModel.HubFileItem)
        case overflow(remaining: Int, totalSubtitle: String)
    }

    let center: CGPoint
    let innerRadius: CGFloat
    let outerRadius: CGFloat
    let summary: RadialMenuViewModel.HubSummary
    let items: [RadialMenuViewModel.HubFileItem]
    let totalFileCount: Int
    let colorScheme: ColorScheme

    private var petals: [PetalContent] {
        if totalFileCount <= 4 {
            return items.prefix(4).map { .file($0) }
        }
        var list: [PetalContent] = items.prefix(3).map { .file($0) }
        list.append(.overflow(remaining: max(1, totalFileCount - 3), totalSubtitle: summary.subtitle))
        return list
    }

    var body: some View {
        let entries = petals
        let spans = RadialLayoutCalculator.outerRingSpans(
            count: entries.count,
            parentMidAngle: 0.0,
            preferredTotalSpan: Double(entries.count) * 58.0,
            minPerSector: 48.0,
            maxPerSector: 64.0,
            maxTotalSpan: 224.0
        )

        ZStack {
            ForEach(Array(entries.enumerated()), id: \.offset) { idx, entry in
                let span = spans[idx]
                let shape = RoundedSectorShape(
                    innerRadius: innerRadius,
                    outerRadius: outerRadius,
                    startAngleDeg: span.startAngle,
                    endAngleDeg: span.endAngle,
                    gapWidth: 4.6,
                    cornerRadius: 9.0
                )
                let pos = RoundedSectorShape.labelPosition(
                    center: center,
                    innerRadius: innerRadius,
                    outerRadius: outerRadius,
                    startAngleDeg: span.startAngle,
                    endAngleDeg: span.endAngle
                )

                ZStack {
                    VisualEffectView(
                        material: colorScheme == .dark ? .hudWindow : .popover,
                        blendingMode: .behindWindow,
                        state: .active
                    )
                    .overlay(colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.46))
                    .overlay(
                        LinearGradient(
                            gradient: Gradient(colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.10 : 0.30),
                                Color.clear
                            ]),
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .clipShape(shape)
                    .overlay(
                        shape.stroke(
                            colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.13),
                            lineWidth: 0.85
                        )
                    )
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.15),
                        radius: 8,
                        x: 0,
                        y: 3
                    )

                    petalLabel(entry)
                        .frame(maxWidth: 82)
                        .position(x: pos.x, y: pos.y)
                }
            }
        }
    }

    @ViewBuilder
    private func petalLabel(_ entry: PetalContent) -> some View {
        switch entry {
        case .file(let item):
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    haloMiniIcon(item, size: 13)
                    Text(item.name)
                        .font(.system(size: 10.0, weight: .medium))
                        .foregroundColor(colorScheme == .dark ? Color.white.opacity(0.95) : Color.black.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !item.sizeText.isEmpty {
                    Text(item.sizeText)
                        .font(Font(NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)))
                        .foregroundColor(colorScheme == .dark ? Color.white.opacity(0.60) : Color.black.opacity(0.50))
                        .lineLimit(1)
                }
            }

        case .overflow(let remaining, let totalSubtitle):
            VStack(spacing: 2) {
                Text(L10n.plural(remaining, zh: "+\(remaining) 个文件", enSingular: "+1 More", enPlural: "+\(remaining) More"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color.accentColor)
                    .lineLimit(1)
                if !totalSubtitle.isEmpty {
                    Text(totalSubtitle)
                        .font(Font(NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)))
                        .foregroundColor(colorScheme == .dark ? Color.white.opacity(0.62) : Color.black.opacity(0.52))
                        .lineLimit(1)
                }
            }
        }
    }
}

@ViewBuilder
private func haloMiniIcon(_ item: RadialMenuViewModel.HubFileItem, size: CGFloat) -> some View {
    if item.isThumbnail {
        Image(nsImage: item.icon)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
    } else {
        Image(nsImage: item.icon)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}
