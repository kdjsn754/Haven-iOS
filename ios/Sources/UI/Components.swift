import SwiftUI
import UIKit

// MARK: - 自动换行布局（标签流 / 筛选胶囊）

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var rowHeight: CGFloat = 0
        var total: CGFloat = 0
        var widest: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                total += rowHeight + lineSpacing
                widest = max(widest, x - spacing)
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        total += rowHeight
        widest = max(widest, max(0, x - spacing))
        return CGSize(width: min(maxWidth, max(widest, 1)), height: max(total, 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - 胶囊按钮

struct PillChip: View {
    let title: String
    let selected: Bool
    var compact: Bool = true
    var action: () -> Void

    @Environment(\.colorScheme) private var scheme
    private var palette: Palette { Palette(dark: scheme == .dark) }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(compact ? F.pillCompact() : F.pill())
                .foregroundStyle(selected ? palette.onInk : palette.textSecondary)
                .padding(.horizontal, compact ? 11 : 14)
                .padding(.vertical, compact ? 6 : 7)
                .background(selected ? palette.ink : palette.surfaceAlt)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 圆形图标按钮（搜索 / 筛选 / 返回）
struct CircleIconButton: View {
    let systemImage: String
    var size: CGFloat = 36
    var iconSize: CGFloat = 17
    var action: () -> Void

    @Environment(\.colorScheme) private var scheme
    private var palette: Palette { Palette(dark: scheme == .dark) }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .frame(width: size, height: size)
                .background(palette.surfaceAlt)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 普通键盘输入框（API 密钥）

/// 用 UITextField 包一层，专门避开系统「密码键盘」：
/// - 不走 secure entry，不会弹「自动填充密码 / 使用强密码」那一套
/// - textContentType 清空，避免 iOS 把这一格识别成密码栏
/// - ASCII 键盘，关掉联想、纠错、智能标点，粘贴 48 位十六进制密钥不会被打断
struct KeyField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var textColor: UIColor
    var placeholderColor: UIColor

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(
            context.coordinator,
            action: #selector(Coordinator.editingChanged(_:)),
            for: .editingChanged
        )
        field.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        field.keyboardType = .asciiCapable
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.returnKeyType = .done
        field.clearButtonMode = .never
        field.isSecureTextEntry = false
        field.textContentType = UITextContentType(rawValue: "")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.textColor = textColor
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: placeholderColor,
                .font: UIFont.systemFont(ofSize: 14),
            ]
        )
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: KeyField

        init(_ parent: KeyField) { self.parent = parent }

        @objc func editingChanged(_ field: UITextField) {
            parent.text = field.text ?? ""
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }
    }
}

// MARK: - 加载占位

struct ShimmerView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var animate = false

    var body: some View {
        let palette = Palette(dark: scheme == .dark)
        GeometryReader { geo in
            ZStack {
                palette.surfaceAlt
                LinearGradient(
                    colors: [Color.clear, palette.line.opacity(0.85), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(width: max(geo.size.width * 0.6, 1))
                .rotationEffect(.degrees(18))
                .offset(x: animate ? geo.size.width : -geo.size.width)
            }
            .clipped()
        }
        .onAppear {
            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                animate = true
            }
        }
    }
}

// MARK: - 网络图片

struct RemoteImage: View {
    let url: String
    var fill: Bool = true

    @State private var image: UIImage?
    @State private var failed = false
    @Environment(\.colorScheme) private var scheme

    private var palette: Palette { Palette(dark: scheme == .dark) }

    var body: some View {
        ZStack {
            palette.surfaceAlt
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
            } else if failed {
                Image(systemName: "photo")
                    .font(.system(size: 20))
                    .foregroundStyle(palette.textTertiary)
            } else {
                ShimmerView()
            }
        }
        .clipped()
        .task(id: url) {
            failed = false
            if let cached = ImageCache.shared.cached(url) {
                image = cached
                return
            }
            image = nil
            let loaded = await ImageCache.shared.load(url)
            if Task.isCancelled { return }
            image = loaded
            failed = loaded == nil
        }
    }
}

// MARK: - 卡片

struct WallpaperCard: View {
    let item: Wallpaper
    let width: CGFloat
    let showMeta: Bool
    let downloaded: Bool

    @Environment(\.colorScheme) private var scheme

    private var palette: Palette { Palette(dark: scheme == .dark) }
    private var height: CGFloat { max(48, width / item.clampedAspect) }

    var body: some View {
        RemoteImage(url: item.previewUrl, fill: true)
            .frame(width: width, height: height)
            .background(palette.surfaceAlt)
            .clipShape(RoundedRectangle(cornerRadius: M.cardRadius, style: .continuous))
            .overlay(alignment: .topLeading) {
                if showMeta && !item.sizeKbLabel.isEmpty {
                    badge(item.sizeKbLabel)
                        .padding(5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showMeta {
                    VStack(alignment: .trailing, spacing: 3) {
                        badge(item.viewsLabel, systemImage: "eye")
                        badge(item.favoritesLabel, systemImage: "heart")
                    }
                    .padding(5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if downloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(palette.downloaded)
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
    }

    private func badge(_ text: String, systemImage: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(F.badge())
        }
        .foregroundStyle(palette.badgeText)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(palette.badgeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .fixedSize()
    }
}

// MARK: - 全局无缝瀑布流几何计算（固定高度条带 + 单 LazyVStack，0 大空、0 右列空白）

enum MasonryLayout {
    /// 每条带约 1 屏高度（900pt），外层用唯一 LazyVStack 按条带懒加载，
    /// 条带内左右列同步渲染且不裁切跨界卡片，视觉上 100% 为连续无缝全局瀑布流。
    static let bandHeight: CGFloat = 900

    struct Placement {
        let item: Wallpaper
        let column: Int
        let x: CGFloat
        let minY: CGFloat
        let height: CGFloat
        var id: String { item.id }
        var midY: CGFloat { minY + height * 0.5 }
        var maxY: CGFloat { minY + height }
    }

    struct BandEntry: Identifiable {
        let item: Wallpaper
        let x: CGFloat
        let localY: CGFloat
        let height: CGFloat
        var id: String { item.id }
    }

    struct Band: Identifiable {
        let index: Int
        let minY: CGFloat
        let height: CGFloat
        let entries: [BandEntry]
        var id: Int { index }
    }

    static func columnWidth(totalWidth: CGFloat, columns: Int) -> CGFloat {
        let n = CGFloat(max(columns, 1))
        return max(1, (totalWidth - M.gridSpacing * (n - 1)) / n)
    }

    /// 全局连续贪心排布（无分块对齐空隙），并切分为固定高度的渲染条带。
    static func build(items: [Wallpaper], columns: Int, width: CGFloat) -> (bands: [Band], placements: [Placement]) {
        guard !items.isEmpty, width > 1 else { return ([], []) }
        let count = max(columns, 1)
        let colWidth = columnWidth(totalWidth: width, columns: count)

        var heights = Array(repeating: CGFloat(0), count: count)
        var placements: [Placement] = []
        placements.reserveCapacity(items.count)

        for item in items {
            var target = 0
            if heights.count > 1 {
                for i in 1..<heights.count where heights[i] < heights[target] {
                    target = i
                }
            }
            let minY = heights[target]
            let h = max(48, colWidth / item.clampedAspect)
            let x = CGFloat(target) * (colWidth + M.gridSpacing)
            placements.append(Placement(item: item, column: target, x: x, minY: minY, height: h))
            heights[target] = minY + h + M.gridSpacing
        }

        let rawMax = heights.max() ?? 0
        let totalHeight = max(1, rawMax > M.gridSpacing ? rawMax - M.gridSpacing : rawMax)
        let bandCount = max(1, Int(ceil(totalHeight / bandHeight)))

        var buckets = Array(repeating: [BandEntry](), count: bandCount)
        for p in placements {
            let idx = min(bandCount - 1, max(0, Int(p.minY / bandHeight)))
            let bandMinY = CGFloat(idx) * bandHeight
            buckets[idx].append(
                BandEntry(item: p.item, x: p.x, localY: p.minY - bandMinY, height: p.height)
            )
        }

        var bands: [Band] = []
        bands.reserveCapacity(bandCount)
        for idx in 0..<bandCount {
            let minY = CGFloat(idx) * bandHeight
            let h = max(1, min(bandHeight, totalHeight - minY))
            bands.append(Band(index: idx, minY: minY, height: h, entries: buckets[idx]))
        }

        return (bands, placements)
    }

    /// 查找指定壁纸在全局无缝瀑布流内的精确纵向位置。
    static func placement(for id: String, items: [Wallpaper], columns: Int, width: CGFloat) -> Placement? {
        build(items: items, columns: columns, width: width).placements.first { $0.id == id }
    }

    /// 给定当前相对瀑布流顶部的滚动偏移 `localY`，找出最靠近视口顶部的锚点壁纸及卡片内偏移。
    static func anchor(at localY: CGFloat, items: [Wallpaper], columns: Int, width: CGFloat) -> (id: String, deltaY: CGFloat)? {
        let list = build(items: items, columns: columns, width: width).placements
        guard !list.isEmpty else { return nil }
        let y = max(0, localY)

        if let covering = list.first(where: { $0.minY <= y && $0.maxY > y }) {
            return (covering.id, y - covering.minY)
        }
        var best = list[0]
        var bestDist = abs(best.minY - y)
        for p in list {
            let d = abs(p.minY - y)
            if d < bestDist {
                best = p
                bestDist = d
            }
        }
        return (best.id, y - best.minY)
    }
}

// MARK: - 瀑布流（全局无缝坐标 + 外层唯一 LazyVStack 条带虚拟化）

struct MasonryColumns: View {
    let items: [Wallpaper]
    let columns: Int
    let width: CGFloat
    let showMeta: Bool
    let downloadedIds: Set<String>
    let enableLoadMore: Bool
    var highlightedId: String? = nil
    let onOpen: (Wallpaper) -> Void
    let onLongPress: (Wallpaper) -> Void
    let onReachEnd: () -> Void

    private var columnCount: Int { max(columns, 1) }

    private var columnWidth: CGFloat {
        MasonryLayout.columnWidth(totalWidth: width, columns: columnCount)
    }

    var body: some View {
        let bands = MasonryLayout.build(items: items, columns: columnCount, width: width).bands
        let lastIndex = bands.last?.index

        LazyVStack(spacing: 0) {
            ForEach(bands) { band in
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .frame(width: width, height: band.height)

                    ForEach(band.entries) { entry in
                        let item = entry.item
                        let isHighlighted = highlightedId == item.id
                        WallpaperCard(
                            item: item,
                            width: columnWidth,
                            showMeta: showMeta,
                            downloaded: downloadedIds.contains(item.id)
                        )
                        .overlay {
                            if isHighlighted {
                                RoundedRectangle(cornerRadius: M.cardRadius, style: .continuous)
                                    .strokeBorder(Color.accentColor, lineWidth: 3)
                                    .shadow(color: Color.accentColor.opacity(0.45), radius: 8, x: 0, y: 0)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if isHighlighted {
                                Text("当前")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor, in: Capsule())
                                    .padding(6)
                            }
                        }
                        .animation(.easeInOut(duration: 0.25), value: isHighlighted)
                        .id(item.id)
                        .onTapGesture {
                            // 先塞进 LRU：详情页第一帧就能用真实数据渲染，不会白屏。
                            WallpaperCache.shared.put(item)
                            onOpen(item)
                        }
                        .onLongPressGesture(minimumDuration: 0.35) { onLongPress(item) }
                        .offset(x: entry.x, y: entry.localY)
                    }
                }
                .frame(width: width, height: band.height, alignment: .topLeading)
                .onAppear {
                    if enableLoadMore, band.index == lastIndex {
                        onReachEnd()
                    }
                }
            }
        }
    }
}

// MARK: - 空 / 错误态

struct EmptyStateView: View {
    let systemImage: String
    let title: String
    let subtitle: String
    var retryTitle: String? = nil
    var onRetry: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    private var palette: Palette { Palette(dark: scheme == .dark) }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(palette.textTertiary)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
            Text(subtitle)
                .font(F.bodySmall())
                .foregroundStyle(palette.textTertiary)
                .multilineTextAlignment(.center)
            if let retryTitle, let onRetry {
                Button(action: onRetry) {
                    Text(retryTitle)
                        .font(F.pill())
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Toast

struct ToastView: View {
    let text: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = Palette(dark: scheme == .dark)
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(palette.onInk)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(palette.ink)
            .clipShape(Capsule())
            .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
            .padding(.bottom, 92)
            .transition(.opacity)
    }
}
