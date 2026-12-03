import AppKit
import SwiftUI
import AgRoomCore

/// AppKit owns divider positions; unrelated state updates must not reset the user's layout.
struct NativeAppSplitView: NSViewRepresentable {
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> SplitView {
        let view = SplitView()
        view.isVertical = node.configuration?.axis != "vertical"
        view.dividerStyle = .thin
        view.delegate = context.coordinator
        return view
    }
    func updateNSView(_ view: SplitView, context: Context) {
        let children = node.children ?? []
        if view.childIDs != children.map(\.id) {
            view.subviews.forEach { $0.removeFromSuperview() }
            for child in children {
                let host = NSHostingView(rootView: NativeAppNodeView(node: child, model: model, row: row))
                host.sizingOptions = []
                view.addSubview(host)
            }
            view.childIDs = children.map(\.id)
            view.initialized = false
        } else {
            for (index, child) in children.enumerated() {
                (view.subviews[index] as? NSHostingView<NativeAppNodeView>)?.rootView = NativeAppNodeView(node: child, model: model, row: row)
            }
        }
        view.needsLayout = true
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SplitView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 640, height: node.configuration?.height ?? 400)
    }
    static func dismantleNSView(_ view: SplitView, coordinator: Coordinator) { view.delegate = nil }

    @MainActor final class SplitView: NSSplitView {
        var childIDs: [String] = []
        var initialized = false
        override func layout() {
            if !initialized, !subviews.isEmpty, bounds.width > 0, bounds.height > 0 {
                initialized = true
                let count = CGFloat(subviews.count)
                let length = isVertical ? bounds.width : bounds.height
                let extent = max(0, (length - dividerThickness * (count - 1)) / count)
                for (index, child) in subviews.enumerated() {
                    let origin = CGFloat(index) * (extent + dividerThickness)
                    child.frame = isVertical
                        ? NSRect(x: origin, y: 0, width: extent, height: bounds.height)
                        : NSRect(x: 0, y: origin, width: bounds.width, height: extent)
                }
                adjustSubviews()
            }
            super.layout()
        }
    }
    @MainActor final class Coordinator: NSObject, NSSplitViewDelegate {
        private func minimum(_ view: NSSplitView) -> CGFloat {
            let length = view.isVertical ? view.bounds.width : view.bounds.height
            return min(view.isVertical ? 140 : 80, max(0, length / CGFloat(max(1, view.subviews.count)) * 0.8))
        }
        func splitView(_ view: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
            proposed + minimum(view)
        }
        func splitView(_ view: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
            proposed - minimum(view)
        }
    }
}
