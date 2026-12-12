import AppKit
import SwiftUI

// MARK: - Resizable Sheet Modifier

/// 让 SwiftUI Sheet 宿主窗口支持手动拖拽调整大小，并强制应用内容最小尺寸下限。
///
/// macOS 上 `.sheet` 宿主 `NSWindow` 默认不含 `.resizable`，仅设置 SwiftUI
/// `minWidth`/`idealWidth` 无法拖拽边缘。此修饰器统一完成：
/// 1. `frame(min:ideal:max:.infinity)`，保证窗口拉大时内容区同步撑满；
/// 2. 在挂载到窗口时补插 `.resizable` 并显式写入 `window.contentMinSize` 作为下限；
/// 3. 屏蔽主窗口与独立邮件撰写窗口，防止嵌入式复用视图误改宿主窗口约束。
public extension View {
    func resizableSheet(
        minWidth: CGFloat,
        idealWidth: CGFloat,
        minHeight: CGFloat,
        idealHeight: CGFloat
    ) -> some View {
        let clampedMinWidth = max(1, minWidth)
        let clampedMinHeight = max(1, minHeight)
        let resolvedIdealWidth = max(clampedMinWidth, idealWidth)
        let resolvedIdealHeight = max(clampedMinHeight, idealHeight)
        return self
            .frame(
                minWidth: clampedMinWidth,
                idealWidth: resolvedIdealWidth,
                maxWidth: .infinity,
                minHeight: clampedMinHeight,
                idealHeight: resolvedIdealHeight,
                maxHeight: .infinity
            )
            .background(
                SheetResizeEnabler(
                    minSize: NSSize(width: clampedMinWidth, height: clampedMinHeight)
                )
            )
    }

    @ViewBuilder
    func resizableSheet(
        enabled: Bool,
        minWidth: CGFloat,
        idealWidth: CGFloat,
        minHeight: CGFloat,
        idealHeight: CGFloat
    ) -> some View {
        if enabled {
            resizableSheet(
                minWidth: minWidth,
                idealWidth: idealWidth,
                minHeight: minHeight,
                idealHeight: idealHeight
            )
        } else {
            self
        }
    }
}

// MARK: - Sheet Resize Enabler

/// 让 SwiftUI Sheet 的宿主窗口支持手动拖拽调整大小并保持内容最小尺寸。
/// 只在挂载到窗口时（以及 minSize 实际变化后异步）配置窗口属性；
/// 绝不在 `layout()` 中改窗口样式或尺寸，避免 AppKit 布局期触发递归更新约束。
struct SheetResizeEnabler: NSViewRepresentable {
    var minSize: NSSize? = nil

    func makeNSView(context: Context) -> HookView {
        HookView(minSize: minSize)
    }

    func updateNSView(_ nsView: HookView, context: Context) {
        nsView.updateMinSize(minSize)
    }

    final class HookView: NSView {
        private var minSize: NSSize?

        init(minSize: NSSize?) {
            self.minSize = minSize
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        func updateMinSize(_ newValue: NSSize?) {
            guard minSize != newValue else { return }
            minSize = newValue
            DispatchQueue.main.async { [weak self] in
                self?.applyWindowSizing()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyWindowSizing()
            // SwiftUI 可能在内容挂载后才重置样式掩码或最小尺寸，延迟到当前布局周期结束再补一次
            DispatchQueue.main.async { [weak self] in
                self?.applyWindowSizing()
            }
        }

        private func applyWindowSizing() {
            guard let window else { return }
            // 绝不改写主窗口或独立撰写窗口的样式与下限
            if window.identifier == AgRoomWindowIdentifier.main ||
                window.identifier == AgRoomWindowIdentifier.mailCompose {
                return
            }
            if !window.styleMask.contains(.resizable) {
                window.styleMask.insert(.resizable)
            }
            if let minSize, minSize.width > 0, minSize.height > 0 {
                if window.contentMinSize != minSize {
                    window.contentMinSize = minSize
                }
            }
        }
    }
}
