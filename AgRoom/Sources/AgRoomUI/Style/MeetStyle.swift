import SwiftUI
import AppKit
import Observation
import AgRoomCore

// MARK: - Shared Typography and Layout

/// 全局外观偏好只保存字号，不持有空间内容。值对象同时供 SwiftUI 与 TextKit 使用。
struct ReadingTypography: Hashable, Sendable {
    static let preferenceKey = "agroom.reading.pointSize"
    static let defaultSize = 15
    static let sizeRange = 14...30
    static let availableSizes = Array(sizeRange)
    static let presetSizes = [14, 15, 17, 20, 24, 30]

    let pointSize: Int
    let preservesSoftLineBreaks: Bool

    init(pointSize: Int = Self.defaultSize, preservesSoftLineBreaks: Bool = false) {
        self.pointSize = Self.availableSizes.contains(pointSize) ? pointSize : Self.defaultSize
        self.preservesSoftLineBreaks = preservesSoftLineBreaks
    }

    var bodySize: CGFloat { CGFloat(pointSize) }
    var codeSize: CGFloat { max(12, bodySize - 2) }

    func headingSize(level: Int) -> CGFloat {
        bodySize + [8, 5, 2, 0, 0, 0][min(5, max(0, level - 1))]
    }
}

/// Appearance only: this singleton never owns a space service or user content.
@MainActor @Observable
final class InterfaceTypographyPreferences {
    static let shared = InterfaceTypographyPreferences()
    private static let key = "agroom.interface.largeText"
    var isLarge: Bool {
        didSet { UserDefaults.standard.set(isLarge, forKey: Self.key) }
    }
    var scale: CGFloat { isLarge ? 1.2 : 1 }
    private init() { isLarge = UserDefaults.standard.bool(forKey: Self.key) }
}

@MainActor
enum MeetTypography {
    private static func size(_ base: CGFloat) -> CGFloat { base * InterfaceTypographyPreferences.shared.scale }
    static var pageTitle: Font { .system(size: size(20), weight: .semibold) }
    static var sectionTitle: Font { .system(size: size(15), weight: .semibold) }
    static var listTitle: Font { listTitle(weight: .medium) }
    static func listTitle(weight: Font.Weight) -> Font { .system(size: size(14), weight: weight) }
    static var navigation: Font { .system(size: size(15)) }
    static var secondary: Font { .system(size: size(12)) }
    static var caption: Font { .system(size: size(11)) }
    static var control: Font { .system(size: size(13)) }
}

/// 统一图标尺寸与热区分级规范（与 MeetTypography / MeetSpacing / MeetLayout 并列）：
/// 6 级语义字号 + 3 级命中区，避免全应用散落硬编码字号与不统一的按钮热区。
enum MeetIcon {
    enum Level: Sendable {
        /// 10pt · 树形折叠箭头、胶囊/角标迷你关闭按钮、面包屑箭头、小状态指示符
        case micro
        /// 12pt（随大字模式缩放）· 徽章图标、空间标签、列表元信息图标、内联复制/小操作
        case inline
        /// 14pt（随大字模式适度缩放）· 工具栏/列头按钮、输入框工具按钮、搜索图标、列表前缀图标
        case control
        /// 18pt · 主导航栏图标、弹窗关闭按钮、卡片/区块头图标、步骤图标
        case navigation
        /// 24pt · 主发送/停止按钮、回到底部悬浮按钮、权限预设大图标、面板空态引导图标
        case prominent
        /// 36pt · 应用启动器卡片主图标、大空状态占位图
        case hero

        var baseSize: CGFloat {
            switch self {
            case .micro: return 10
            case .inline: return 12
            case .control: return 14
            case .navigation: return 18
            case .prominent: return 24
            case .hero: return 36
            }
        }

        var defaultWeight: Font.Weight {
            switch self {
            case .micro: return .semibold
            case .inline, .control, .navigation, .prominent: return .regular
            case .hero: return .medium
            }
        }
    }

    enum HitTarget: Sendable {
        /// 22×22pt · 紧凑内部面板（标签关闭、代码框复制、内联清除）
        case compact
        /// 28×28pt · 全应用标准图标按钮（macOS HIG 推荐命中区，对齐 MeetLayout.rowActionSize）
        case standard

        var size: CGFloat {
            switch self {
            case .compact: return 22
            case .standard: return MeetLayout.rowActionSize
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .compact: return 5
            case .standard: return 6
            }
        }
    }

    /// 左侧窄导航栏（Compact Rail）统一热区尺寸
    static let railWidth: CGFloat = 44
    static let railHeight: CGFloat = 36
    static let railCornerRadius: CGFloat = 7

    @MainActor
    static func font(_ level: Level, weight: Font.Weight? = nil) -> Font {
        let scale = InterfaceTypographyPreferences.shared.scale
        let pointSize: CGFloat
        switch level {
        case .inline:
            pointSize = level.baseSize * scale
        case .control:
            pointSize = level.baseSize * min(1.1, scale)
        case .micro, .navigation, .prominent, .hero:
            pointSize = level.baseSize
        }
        return .system(size: pointSize, weight: weight ?? level.defaultWeight)
    }
    /// 非对称 SF Symbols 的光学垂直偏移（修正因笔尖/箭头向上伸出导致的主体下沉）。
    static func opticalYOffset(for systemName: String) -> CGFloat {
        switch systemName {
        case "square.and.pencil", "square.and.arrow.up":
            return -1
        default:
            return 0
        }
    }
}

extension View {
    /// 按统一层级设置 SF Symbols 图标字号与默认字重。
    @MainActor
    func meetIcon(_ level: MeetIcon.Level, weight: Font.Weight? = nil) -> some View {
        font(MeetIcon.font(level, weight: weight))
    }
}

struct ReadingTextSizeEditor: View {
    @AppStorage(ReadingTypography.preferenceKey) private var pointSize = ReadingTypography.defaultSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Stepper(value: $pointSize, in: ReadingTypography.sizeRange) {
                Text(L.format("settings.reading.size.value", pointSize)).monospacedDigit()
            }
            Slider(value: Binding(get: { Double(pointSize) }, set: { pointSize = Int($0.rounded()) }),
                   in: Double(ReadingTypography.sizeRange.lowerBound)...Double(ReadingTypography.sizeRange.upperBound), step: 1)
                .accessibilityLabel(L.string("settings.reading.size"))
            HStack {
                ForEach(ReadingTypography.presetSizes, id: \.self) { size in
                    Button { pointSize = size } label: {
                        Text("\(size)").monospacedDigit().frame(maxWidth: .infinity)
                    }
                    .tint(pointSize == size ? .accentColor : .secondary)
                    .accessibilityLabel(L.format("settings.reading.size.value", size))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(L.string("settings.reading.preview.title"))
                    .font(.system(size: ReadingTypography(pointSize: pointSize).headingSize(level: 3), weight: .semibold))
                Text(L.string("settings.reading.preview.body"))
                    .font(.system(size: ReadingTypography(pointSize: pointSize).bodySize))
                Text(L.string("settings.reading.preview.code"))
                    .font(.system(size: ReadingTypography(pointSize: pointSize).codeSize, design: .monospaced))
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            Button(L.string("settings.reading.reset")) { pointSize = ReadingTypography.defaultSize }
                .disabled(pointSize == ReadingTypography.defaultSize)
        }
    }
}

private struct ReadingBodyFont: ViewModifier {
    @AppStorage(ReadingTypography.preferenceKey) private var pointSize = ReadingTypography.defaultSize
    var monospaced: Bool
    func body(content: Content) -> some View {
        content.font(.system(size: ReadingTypography(pointSize: pointSize).bodySize,
                             design: monospaced ? .monospaced : .default))
    }
}

extension View {
    func readingBodyFont(monospaced: Bool = false) -> some View {
        modifier(ReadingBodyFont(monospaced: monospaced))
    }
}

struct ReadingTextSizeControl: View {
    @State private var showing = false
    var body: some View {
        Button { showing.toggle() } label: { Image(systemName: "textformat.size") }
            .help(L.string("settings.reading.size"))
            .accessibilityLabel(L.string("settings.reading.size"))
            .popover(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L.string("settings.reading.size")).font(.headline)
                    ReadingTextSizeEditor()
                }.padding(20).frame(width: 340)
            }
    }
}

/// Option avoids taking over WebKit/image preview's own Command +/- shortcuts.
/// Placed inside the standard macOS View menu to avoid adding an extra top-level menu.
public struct ReadingTextCommands: Commands {
    @AppStorage(ReadingTypography.preferenceKey) private var pointSize = ReadingTypography.defaultSize
    public init() {}
    public var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button(L.string("reading.increase")) { pointSize = min(ReadingTypography.sizeRange.upperBound, pointSize + 1) }
                .keyboardShortcut("+", modifiers: [.command, .option])
                .disabled(pointSize >= ReadingTypography.sizeRange.upperBound)
            Button(L.string("reading.decrease")) { pointSize = max(ReadingTypography.sizeRange.lowerBound, pointSize - 1) }
                .keyboardShortcut("-", modifiers: [.command, .option])
                .disabled(pointSize <= ReadingTypography.sizeRange.lowerBound)
            Button(L.string("settings.reading.reset")) { pointSize = ReadingTypography.defaultSize }
                .keyboardShortcut("0", modifiers: [.command, .option])
        }
    }
}

enum MeetSpacing {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
}

enum MeetRadius {
    static let card: CGFloat = 8
    static let message: CGFloat = 12
}

enum MeetLayout {
    static let minimumChatWidth: Double = 320
    static let rowActionSize: CGFloat = 28
    static let artifactListMaxWidth: CGFloat = 840
}

/// 保留控件的自然尺寸，空间不足时换行；测量只在 Layout 内完成，不回写观察态。
struct WrappingControlsLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrangement(subviews, width: bounds.width)
        for index in subviews.indices {
            let size = result.sizes[index]
            let offset = result.origins[index]
            // SwiftUI 为 Layout 自动适配从右到左的环境，不在此重复反转坐标。
            subviews[index].place(at: CGPoint(x: bounds.minX + offset.x, y: bounds.minY + offset.y),
                anchor: UnitPoint(x: 0, y: 0), proposal: ProposedViewSize(size))
        }
    }

    private func arrangement(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, sizes: [CGSize], origins: [CGPoint]) {
        guard !subviews.isEmpty else { return (.zero, [], []) }
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let available = width.isFinite ? max(0, width)
            : ideals.reduce(0) { $0 + $1.width } + spacing * CGFloat(subviews.count - 1)
        let sizes = subviews.indices.map { index in
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: min(ideals[index].width, available), height: nil))
            return CGSize(width: min(size.width, available), height: size.height)
        }
        var rows: [[Int]] = [[]]
        var rowWidth: CGFloat = 0
        for index in sizes.indices {
            let gap = rows[rows.count - 1].isEmpty ? 0 : spacing
            if rowWidth + gap + sizes[index].width > available, !rows[rows.count - 1].isEmpty {
                rows.append([])
                rowWidth = 0
            }
            rowWidth += (rows[rows.count - 1].isEmpty ? 0 : spacing) + sizes[index].width
            rows[rows.count - 1].append(index)
        }
        var origins = Array(repeating: CGPoint.zero, count: sizes.count)
        var y: CGFloat = 0
        for row in rows {
            let height = row.map { sizes[$0].height }.max() ?? 0
            let rowActualWidth = row.reduce(CGFloat(0)) { $0 + sizes[$1].width }
                + spacing * CGFloat(max(0, row.count - 1))
            var x: CGFloat
            switch alignment {
            case .trailing:
                x = max(0, available - rowActualWidth)
            case .center:
                x = max(0, (available - rowActualWidth) / 2)
            default:
                x = 0
            }
            for index in row {
                origins[index] = CGPoint(x: x, y: y + (height - sizes[index].height) / 2)
                x += sizes[index].width + spacing
            }
            y += height + rowSpacing
        }
        return (CGSize(width: available, height: max(0, y - rowSpacing)), sizes, origins)
    }
}

// MARK: - Shared Components

extension Color {
    /// 选中行底色较深时切换白色，保证可读性（MeetMemo adaptedForSelection）
    func adaptedForSelection(_ isSelected: Bool) -> Color {
        isSelected ? .white : self
    }
}

/// 胶囊状态徽章（MeetMemo 风格）
struct StatusBadge: View {
    let text: String
    let color: Color
    var icon: String? = nil
    var isSelected: Bool = false
    var verticalPadding: CGFloat = 2

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .meetIcon(.inline, weight: .semibold)
            }
            Text(text)
        }
        .font(MeetTypography.secondary)
        .foregroundStyle(color.adaptedForSelection(isSelected))
        .padding(.horizontal, 6)
        .padding(.vertical, verticalPadding)
        .background(color.opacity(isSelected ? 0.4 : 0.12))
        .clipShape(Capsule())
    }
}

/// 卡片使用语义背景与细描边，随系统外观切换。
struct MeetCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: MeetRadius.card))
            .overlay(
                RoundedRectangle(cornerRadius: MeetRadius.card)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
            )
    }
}

extension View {
    func meetCard() -> some View {
        modifier(MeetCardModifier())
    }
}

// MARK: - Column Header（列标题栏统一高度）

/// 三栏布局各列标题栏的统一高度：
/// 对话列表头 / 单个对话标题栏 / 技能列表头 / 技能编辑器头部共用，保证横向对齐
enum ColumnHeaderMetrics {
    static let height: CGFloat = 44
}

extension View {
    /// 固定列标题栏高度（内容垂直居中）：应用于各列头部 HStack，确保不同页面/列的标题栏高度一致
    func columnHeader() -> some View {
        frame(height: ColumnHeaderMetrics.height, alignment: .center)
    }
}

/// MeetMemo 语义状态色
enum MeetStatusColor {
    /// 处理中/信息类
    static let processing = Color.blue
    /// 完成/启用
    static let positive = Color.green
    /// 失败/危险
    static let negative = Color.red
    /// 资源类（图片/文档/API）
    static let resource = Color.orange
    /// 文本类（笔记/Wiki/Prompt）
    static let textual = Color.purple
}

// MARK: - Hover Highlight Button Style

/// 悬停高亮按钮样式：图标+文字按钮（消息操作栏等）的整块热区在悬停时
/// 显示浅色圆角底 + 强调色前景，点击有按压反馈（默认 plain 样式无任何效果）
struct HoverHighlightButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverHighlightButtonBody(configuration: configuration)
    }

    private struct HoverHighlightButtonBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            let scale = InterfaceTypographyPreferences.shared.scale
            configuration.label
                // 统一图标按钮最小占位，避免 SF Symbols 切换（如 doc.on.doc ↔ checkmark）时行高与宽度抖动
                .frame(minWidth: 14 * scale, minHeight: 16 * scale)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(hovering ? Color.primary.opacity(0.07) : Color.clear)
                )
                .foregroundColor(hovering ? .accentColor : .secondary)
                .contentShape(RoundedRectangle(cornerRadius: 5))
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Apple HIG Icon Action Button Style

/// 统一图标按钮样式：默认 28×28pt（HIG 推荐命中区），提供悬停圆角底色、按压反馈与系统焦点环。
struct IconActionButtonStyle: ButtonStyle {
    var size: CGFloat = MeetLayout.rowActionSize
    var cornerRadius: CGFloat = 6
    var isActive: Bool = false

    init(size: CGFloat = MeetLayout.rowActionSize, cornerRadius: CGFloat = 6, isActive: Bool = false) {
        self.size = size
        self.cornerRadius = cornerRadius
        self.isActive = isActive
    }

    init(_ target: MeetIcon.HitTarget, isActive: Bool = false) {
        self.size = target.size
        self.cornerRadius = target.cornerRadius
        self.isActive = isActive
    }

    func makeBody(configuration: Configuration) -> some View {
        IconActionButtonBody(
            configuration: configuration,
            size: size,
            cornerRadius: cornerRadius,
            isActive: isActive
        )
    }

    private struct IconActionButtonBody: View {
        let configuration: Configuration
        let size: CGFloat
        let cornerRadius: CGFloat
        let isActive: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .frame(minWidth: size, minHeight: size)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                )
                .foregroundStyle(foregroundColor)
                .opacity(isEnabled ? (configuration.isPressed ? 0.68 : 1) : 0.4)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { isHovered = $0 }
        }

        private var backgroundColor: Color {
            if !isEnabled { return .clear }
            if configuration.isPressed { return Color.primary.opacity(0.12) }
            if isActive { return Color.accentColor.opacity(0.14) }
            if isHovered { return Color.primary.opacity(0.07) }
            return .clear
        }

        private var foregroundColor: Color {
            if isActive { return .accentColor }
            return isHovered ? .primary : .secondary
        }
    }
}

/// 统一工具栏图文按钮样式：与 `IconActionButtonStyle(.standard)` 共享同一套 28pt 高度、
/// 6pt 连续圆角、悬停浅底、按压反馈与激活强调态，确保工具栏内纯图标与图文按钮视觉一致。
struct ToolbarActionButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 7
    var cornerRadius: CGFloat = MeetIcon.HitTarget.standard.cornerRadius
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ToolbarActionButtonBody(
            configuration: configuration,
            horizontalPadding: horizontalPadding,
            cornerRadius: cornerRadius,
            isActive: isActive
        )
    }

    private struct ToolbarActionButtonBody: View {
        let configuration: Configuration
        let horizontalPadding: CGFloat
        let cornerRadius: CGFloat
        let isActive: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .fixedSize()
                .padding(.horizontal, horizontalPadding)
                .frame(minHeight: MeetLayout.rowActionSize)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                )
                .foregroundStyle(foregroundColor)
                .opacity(isEnabled ? (configuration.isPressed ? 0.68 : 1) : 0.4)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { isHovered = $0 }
        }

        private var backgroundColor: Color {
            if !isEnabled { return .clear }
            if configuration.isPressed { return Color.primary.opacity(0.12) }
            if isActive { return Color.accentColor.opacity(0.14) }
            if isHovered { return Color.primary.opacity(0.07) }
            return .clear
        }

        private var foregroundColor: Color {
            if isActive { return .accentColor }
            return isHovered ? .primary : .secondary
        }
    }
}

/// 统一工具栏下拉菜单外观：使 `.borderlessButton` 菜单与 `IconActionButtonStyle(.standard)` /
/// `ToolbarActionButtonStyle` 在高度、圆角、悬停底色和前景色上保持一致。
private struct ToolbarMenuSurfaceModifier: ViewModifier {
    var horizontalPadding: CGFloat = 7
    var cornerRadius: CGFloat = MeetIcon.HitTarget.standard.cornerRadius
    var isActive: Bool = false
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .menuStyle(.borderlessButton)
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: MeetLayout.rowActionSize)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(backgroundColor)
            )
            .foregroundStyle(foregroundColor)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .fixedSize()
            .onHover { isHovered = $0 }
    }

    private var backgroundColor: Color {
        if !isEnabled { return .clear }
        if isActive { return Color.accentColor.opacity(0.14) }
        if isHovered { return Color.primary.opacity(0.07) }
        return .clear
    }

    private var foregroundColor: Color {
        if isActive { return .accentColor }
        return isHovered ? .primary : .secondary
    }
}

extension View {
    func toolbarMenuSurface(
        horizontalPadding: CGFloat = 7,
        cornerRadius: CGFloat = MeetIcon.HitTarget.standard.cornerRadius,
        isActive: Bool = false
    ) -> some View {
        modifier(ToolbarMenuSurfaceModifier(
            horizontalPadding: horizontalPadding,
            cornerRadius: cornerRadius,
            isActive: isActive
        ))
    }
}

// MARK: - Accessible Motion & Vibrancy Surfaces

/// 尊重系统「减少动态效果」的统一动画包装。
func withAccessibleAnimation<Result>(
    _ animation: Animation? = .easeOut(duration: 0.16),
    reduceMotion: Bool,
    _ body: () throws -> Result
) rethrows -> Result {
    if reduceMotion {
        return try body()
    }
    return try withAnimation(animation, body)
}

/// macOS 原生侧栏半透明毛玻璃材质（开启「减少透明度」时自动退回不透明系统背景）。
struct SidebarVibrancyBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            VisualEffectBackdrop(material: .sidebar, blendingMode: .behindWindow)
        }
    }
}

private struct VisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != material { nsView.material = material }
        if nsView.blendingMode != blendingMode { nsView.blendingMode = blendingMode }
    }
}

/// 统一空间归属标签：彩色形状图标 + 高对比度主文字/辅助文字，避免低对比度彩色小字。
struct SpaceIdentityTag: View {
    let space: AppSpace
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if compact {
                Circle()
                    .fill(space.tint)
                    .frame(width: 7, height: 7)
            } else {
                Image(systemName: space.iconName)
                    .meetIcon(.inline, weight: .semibold)
                    .foregroundStyle(space.tint)
            }
            Text(L.string(space.nameKey))
                .font(MeetTypography.secondary.weight(.medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L.string(space.nameKey))
    }
}

// MARK: - Interactive Card, Popover Option & Filter Chip Styles

/// 交互式卡片按钮样式：为工作台空态/快捷入口卡片提供清晰的悬停提亮、按压反馈与高对比度描边。
struct InteractiveCardButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        InteractiveCardBody(configuration: configuration, cornerRadius: cornerRadius)
    }

    private struct InteractiveCardBody: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        @State private var isHovered = false
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(overlayFill)
                        .allowsHitTesting(false)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: contrast == .increased ? 1.5 : 1)
                        .allowsHitTesting(false)
                )
                .opacity(configuration.isPressed ? 0.82 : 1)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { isHovered = $0 }
        }

        private var overlayFill: Color {
            if configuration.isPressed { return Color.primary.opacity(0.06) }
            if isHovered { return Color.primary.opacity(0.03) }
            return .clear
        }

        private var borderColor: Color {
            if isHovered { return Color.accentColor.opacity(contrast == .increased ? 0.75 : 0.45) }
            return Color(nsColor: .separatorColor).opacity(contrast == .increased ? 0.9 : 0.55)
        }
    }
}

/// 弹出式选项行样式（如权限弹窗）：补齐悬停圆角底色、按下反馈与高对比度选中描边。
struct PopoverOptionRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        PopoverOptionRowBody(configuration: configuration, isSelected: isSelected)
    }

    private struct PopoverOptionRowBody: View {
        let configuration: Configuration
        let isSelected: Bool
        @State private var isHovered = false
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            configuration.label
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: contrast == .increased ? 1.5 : 1)
                        .allowsHitTesting(false)
                )
                .opacity(configuration.isPressed ? 0.75 : 1)
                .onHover { isHovered = $0 }
        }

        private var backgroundColor: Color {
            if configuration.isPressed { return Color.primary.opacity(0.11) }
            if isSelected { return Color.accentColor.opacity(0.12) }
            if isHovered { return Color.primary.opacity(0.06) }
            return .clear
        }

        private var borderColor: Color {
            if isSelected { return Color.accentColor.opacity(contrast == .increased ? 0.8 : 0.28) }
            return .clear
        }
    }
}

/// 统一快筛胶囊按钮样式（会话侧栏 / 笔记侧栏共享）：带悬停、按压与高对比度选中态。
struct FilterChipButtonStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        FilterChipBody(configuration: configuration, isSelected: isSelected)
    }

    private struct FilterChipBody: View {
        let configuration: Configuration
        let isSelected: Bool
        @State private var isHovered = false
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            configuration.label
                .font(MeetTypography.caption.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(backgroundColor))
                .overlay(
                    Capsule()
                        .strokeBorder(borderColor, lineWidth: contrast == .increased ? 1.25 : 0.75)
                        .allowsHitTesting(false)
                )
                .foregroundStyle(isSelected ? Color.primary : NavigationAppearance.supportingText)
                .opacity(configuration.isPressed ? 0.72 : 1)
                .contentShape(Capsule())
                .onHover { isHovered = $0 }
        }

        private var backgroundColor: Color {
            if isSelected { return Color(nsColor: .unemphasizedSelectedContentBackgroundColor) }
            if configuration.isPressed { return Color.primary.opacity(0.12) }
            if isHovered { return Color.primary.opacity(0.08) }
            return Color.secondary.opacity(0.09)
        }

        private var borderColor: Color {
            if isSelected { return Color.accentColor.opacity(contrast == .increased ? 0.85 : 0.45) }
            return isHovered ? Color(nsColor: .separatorColor) : .clear
        }
    }
}

// MARK: - Secondary Sidebar Navigation

/// 与主侧栏窄栏（CompactSidebar / SettingsStyleRow）保持完全一致的按钮尺寸与间距规格，
/// 用于用量页、帮助页、设置页等二级分类侧栏。
enum SecondarySidebarMetrics {
    static let horizontalPadding: CGFloat = 10
    static let verticalPadding: CGFloat = 8
    static let itemSpacing: CGFloat = 4
    static let sectionSpacing: CGFloat = 12
    static let rowHorizontalPadding: CGFloat = 8
    static let rowVerticalPadding: CGFloat = 5
    static let iconTextSpacing: CGFloat = 10
}

/// 二级分类侧栏按钮：复用主侧栏（SidebarNavigationButton / SettingsStyleRow）的
/// 18pt 图标、28×28pt 图标框、8pt/5pt 内边距、7pt 圆角与选中/悬停/焦点视觉反馈。
struct SecondarySidebarNavButton: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    var lineLimit: Int = 1
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button(action: action) {
            HStack(spacing: SecondarySidebarMetrics.iconTextSpacing) {
                Image(systemName: systemImage)
                    .meetIcon(.navigation)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(isSelected ? Color.primary : NavigationAppearance.supportingText)
                    .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                Text(title)
                    .font(MeetTypography.navigation.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(Color.primary)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SecondarySidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, SecondarySidebarMetrics.rowVerticalPadding)
            .background(
                RoundedRectangle(cornerRadius: MeetIcon.railCornerRadius)
                    .fill(isSelected ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : Color.clear)
            )
            .background(
                RoundedRectangle(cornerRadius: MeetIcon.railCornerRadius)
                    .fill(isHovered && !isSelected ? Color.primary.opacity(0.06) : .clear)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: MeetIcon.railCornerRadius)
                        .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.65 : 0.14), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SecondarySidebarRowButtonStyle())
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .overlay {
            RoundedRectangle(cornerRadius: MeetIcon.railCornerRadius)
                .strokeBorder(isFocused ? Color(nsColor: .keyboardFocusIndicatorColor) : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct SecondarySidebarRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}
