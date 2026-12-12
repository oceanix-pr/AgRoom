import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AgRoomCore

// MARK: - Quick Capture Mode

public enum QuickCaptureMode: String, CaseIterable, Identifiable, Sendable {
    case ask
    case note
    case search

    public var id: String { rawValue }

    var icon: String {
        switch self {
        case .ask: return "bubble.left.and.bubble.right"
        case .note: return "note.text.badge.plus"
        case .search: return "magnifyingglass"
        }
    }

    /// 悬浮面板主模式收敛为「快问 / 速记」，避免在悬浮窗内再做一次中转搜索。
    static let panelModes: [QuickCaptureMode] = [.ask, .note]

    var titleKey: String { "quickcapture.mode.\(rawValue)" }
    var placeholderKey: String { "quickcapture.placeholder.\(rawValue)" }
    var actionKey: String { "quickcapture.action.\(rawValue)" }
}

// MARK: - Floating Keyable Panel

/// Spotlight 风格悬浮窗口：无标题栏但允许在展开态接收键盘焦点，浮于常规窗口之上。
private final class QuickCapturePanel: NSPanel {
    var allowsKeyFocus: Bool = true
    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }
}

/// 轻量悬浮快问 / 速记控制器：不持有或缓存空间业务服务，每次提交均按当前空间现取现建。
@MainActor
public final class QuickCapturePanelController: NSObject, NSWindowDelegate {
    public static let shared = QuickCapturePanelController()
    static let panelSize = NSSize(width: 580, height: 242)
    static let minimizedSize = NSSize(width: 52, height: 52)

    public enum PresentationState: Equatable, Sendable {
        case hidden
        case expanded
        case minimized
    }

    private enum PositionDefaultsKey {
        static let expandedX = "agroom.quickcapture.expandedOriginX"
        static let expandedY = "agroom.quickcapture.expandedOriginY"
        static let minimizedX = "agroom.quickcapture.minimizedOriginX"
        static let minimizedY = "agroom.quickcapture.minimizedOriginY"
    }

    struct SavedDraft: Equatable {
        var mode: QuickCaptureMode
        var text: String
        var attachedFiles: [URL]
        var pastedImageData: Data?
        var pastedImageName: String
        var appendToActiveSession: Bool
    }

    struct Ticket: Equatable {
        let space: AppSpace
        let selection: UInt64
        let panel: UUID
        let revision: UInt64
    }

    private(set) var presentationID = UUID()
    private var revisions: [AppSpace: UInt64] = [:]
    private var failedRoutes: [AppSpace: UInt64] = [:]

    func routeFailed(_ ticket: Ticket) {
        if revisions[ticket.space, default: 0] == ticket.revision {
            failedRoutes[ticket.space] = ticket.revision
        }
    }

    func routeError(for space: AppSpace) -> String? {
        guard let failed = failedRoutes[space], failed == revisions[space] else { return nil }
        return L.string("quickcapture.route.failed")
    }

    func ticket(for space: AppSpace, selection: UInt64) -> Ticket {
        Ticket(space: space, selection: selection, panel: presentationID, revision: revisions[space, default: 0])
    }

    func acknowledge(_ ticket: Ticket) {
        guard revisions[ticket.space, default: 0] == ticket.revision else { return }
        clearDraft(for: ticket.space)
    }

    private var panel: QuickCapturePanel?
    private var hostingView: NSHostingView<AnyView>?
    private weak var lastHub: Hub?
    private var lastOnOpenMainWindow: (@MainActor () -> Void)?
    private var isProgrammaticMove = false
    /// 标记当前展开是否源自缩小态悬浮球：若是，失焦时自动缩回小机器人而非彻底隐藏。
    private var returnToMinimizedOnResign = false
    /// 按空间独立暂存未提交草稿，失焦或临时切窗口复制资料后重开不丢失，绝不跨空间共享。
    private var draftsBySpace: [AppSpace: SavedDraft] = [:]

    public private(set) var presentationState: PresentationState = .hidden

    private override init() { super.init() }

    public var isVisible: Bool { panel?.isVisible == true }
    var hostedPanel: NSPanel? { panel }

    func savedDraft(for space: AppSpace) -> SavedDraft? {
        draftsBySpace[space]
    }

    func hasSavedDraft(for space: AppSpace) -> Bool {
        draftsBySpace[space] != nil
    }

    func saveDraft(_ draft: SavedDraft, for space: AppSpace) {
        let isEmpty = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.attachedFiles.isEmpty
            && draft.pastedImageData == nil
        let next = isEmpty ? nil : draft
        guard draftsBySpace[space] != next else { return }
        revisions[space, default: 0] &+= 1
        draftsBySpace[space] = next
    }

    func clearDraft(for space: AppSpace) {
        revisions[space, default: 0] &+= 1
        draftsBySpace.removeValue(forKey: space)
    }

    public func toggle(hub: Hub, onOpenMainWindow: @escaping @MainActor () -> Void) {
        if let panel, panel.isVisible, presentationState == .expanded {
            if returnToMinimizedOnResign {
                minimize()
            } else {
                close()
            }
            return
        }
        show(hub: hub, onOpenMainWindow: onOpenMainWindow)
    }

    public func show(
        hub: Hub,
        initialText: String = "",
        initialFileURLs: [URL] = [],
        initialMode: QuickCaptureMode? = nil,
        onOpenMainWindow: @escaping @MainActor () -> Void
    ) {
        presentationID = UUID()
        lastHub = hub
        lastOnOpenMainWindow = onOpenMainWindow
        let wasMinimized = presentationState == .minimized && panel?.isVisible == true
        if wasMinimized {
            returnToMinimizedOnResign = true
        }

        let languageManager = LanguageManager.shared
        let activeSpace = hub.spaceStore.current
        let hasExplicitInitial = !initialText.isEmpty || !initialFileURLs.isEmpty || initialMode != nil
        let restored = hasExplicitInitial ? nil : draftsBySpace[activeSpace]
        let rootView = QuickCaptureBarView(
            hub: hub,
            initialText: restored?.text ?? initialText,
            initialFileURLs: restored?.attachedFiles ?? initialFileURLs,
            initialMode: restored?.mode ?? initialMode,
            initialPastedImageData: restored?.pastedImageData,
            initialPastedImageName: restored?.pastedImageName ?? "",
            initialAppendToActiveSession: restored?.appendToActiveSession ?? true,
            onOpenMainWindow: onOpenMainWindow,
            onMinimize: { [weak self] in self?.minimize() },
            onClose: { [weak self] in self?.close() }
        )
        .id(presentationID)
        .environment(languageManager)
        .environment(\.locale, Locale(identifier: languageManager.activeLanguageCode))
        .environment(\.layoutDirection, languageManager.layoutDirection)

        let targetPanel = ensurePanel(rootView: AnyView(rootView), initialSize: Self.panelSize)
        targetPanel.allowsKeyFocus = true
        targetPanel.isMovableByWindowBackground = true

        let targetOrigin: NSPoint
        if wasMinimized {
            let orbFrame = targetPanel.frame
            let anchored = NSPoint(
                x: orbFrame.maxX - Self.panelSize.width,
                y: orbFrame.maxY - Self.panelSize.height
            )
            targetOrigin = clampOrigin(anchored, size: Self.panelSize, preferredScreen: targetPanel.screen)
        } else if let savedOrigin = loadSavedOrigin(xKey: PositionDefaultsKey.expandedX, yKey: PositionDefaultsKey.expandedY),
                  let screen = screenContaining(point: NSPoint(x: savedOrigin.x + Self.panelSize.width / 2, y: savedOrigin.y + Self.panelSize.height / 2)) {
            targetOrigin = clampOrigin(savedOrigin, size: Self.panelSize, preferredScreen: screen)
        } else {
            targetOrigin = centeredOriginOnActiveScreen(for: Self.panelSize)
        }

        let targetFrame = NSRect(origin: targetOrigin, size: Self.panelSize)
        presentationState = .expanded
        applyPanelFrame(targetPanel, frame: targetFrame, animated: wasMinimized)

        NSApp.activate(ignoringOtherApps: true)
        targetPanel.makeKeyAndOrderFront(nil)
    }

    public func minimize() {
        guard let hub = lastHub, lastOnOpenMainWindow != nil else {
            close()
            return
        }
        presentationID = UUID()
        let wasExpanded = presentationState == .expanded && panel?.isVisible == true
        returnToMinimizedOnResign = true

        let languageManager = LanguageManager.shared
        let orbView = QuickCaptureMinimizedOrbView(
            hub: hub,
            onExpand: { [weak self] in
                guard let self, let hub = self.lastHub, let openMain = self.lastOnOpenMainWindow else { return }
                self.show(hub: hub, onOpenMainWindow: openMain)
            },
            onDropFiles: { [weak self] urls in
                guard let self, let hub = self.lastHub, let openMain = self.lastOnOpenMainWindow else { return }
                self.show(hub: hub, initialFileURLs: urls, onOpenMainWindow: openMain)
            },
            onSwitchSpace: { [weak self] in
                guard let self, let hub = self.lastHub else { return }
                let next: AppSpace = hub.spaceStore.current == .work ? .personal : .work
                hub.spaceStore.switchTo(next)
                self.refreshMinimizedOrb()
            },
            onOpenMainWindow: { [weak self] in
                self?.lastOnOpenMainWindow?()
            },
            onClose: { [weak self] in
                self?.close()
            },
            onDragFinished: { [weak self] origin in
                self?.handleMinimizedOrbDragFinished(origin)
            }
        )
        .environment(languageManager)
        .environment(\.locale, Locale(identifier: languageManager.activeLanguageCode))
        .environment(\.layoutDirection, languageManager.layoutDirection)

        let targetPanel = ensurePanel(rootView: AnyView(orbView), initialSize: Self.minimizedSize)
        targetPanel.allowsKeyFocus = false
        targetPanel.isMovableByWindowBackground = false

        let targetOrigin: NSPoint
        if wasExpanded {
            let currentFrame = targetPanel.frame
            let anchored = NSPoint(
                x: currentFrame.maxX - Self.minimizedSize.width,
                y: currentFrame.maxY - Self.minimizedSize.height
            )
            targetOrigin = clampOrigin(anchored, size: Self.minimizedSize, preferredScreen: targetPanel.screen)
        } else if let savedOrigin = loadSavedOrigin(xKey: PositionDefaultsKey.minimizedX, yKey: PositionDefaultsKey.minimizedY),
                  let screen = screenContaining(point: NSPoint(x: savedOrigin.x + Self.minimizedSize.width / 2, y: savedOrigin.y + Self.minimizedSize.height / 2)) {
            targetOrigin = clampOrigin(savedOrigin, size: Self.minimizedSize, preferredScreen: screen)
        } else {
            let centered = centeredOriginOnActiveScreen(for: Self.panelSize)
            let fallback = NSPoint(
                x: centered.x + Self.panelSize.width - Self.minimizedSize.width,
                y: centered.y + Self.panelSize.height - Self.minimizedSize.height
            )
            targetOrigin = clampOrigin(fallback, size: Self.minimizedSize, preferredScreen: nil)
        }

        let targetFrame = NSRect(origin: targetOrigin, size: Self.minimizedSize)
        presentationState = .minimized
        applyPanelFrame(targetPanel, frame: targetFrame, animated: wasExpanded)
        saveOrigin(targetOrigin, xKey: PositionDefaultsKey.minimizedX, yKey: PositionDefaultsKey.minimizedY)
        targetPanel.orderFrontRegardless()
    }

    public func close() {
        presentationID = UUID()
        returnToMinimizedOnResign = false
        presentationState = .hidden
        panel?.orderOut(nil)
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard presentationState == .expanded else { return }
        if returnToMinimizedOnResign {
            minimize()
        } else {
            close()
        }
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticMove, let panel else { return }
        switch presentationState {
        case .expanded:
            saveOrigin(panel.frame.origin, xKey: PositionDefaultsKey.expandedX, yKey: PositionDefaultsKey.expandedY)
        case .minimized:
            saveOrigin(panel.frame.origin, xKey: PositionDefaultsKey.minimizedX, yKey: PositionDefaultsKey.minimizedY)
        case .hidden:
            break
        }
    }

    // MARK: - Panel Construction & Geometry

    private func ensurePanel(rootView: AnyView, initialSize: NSSize) -> QuickCapturePanel {
        // 禁用 SwiftUI 自动回写窗口尺寸，避免无标题栏 NSPanel 在
        // windowDidLayout -> updateAnimatedWindowSize -> _setFrameCommon -> displayIfNeeded
        // 之间与 AppKit 约束测量形成无限递归栈溢出。
        let targetHostingView: NSHostingView<AnyView>
        if let existing = hostingView {
            existing.rootView = rootView
            targetHostingView = existing
        } else {
            let createdView = NSHostingView(rootView: rootView)
            createdView.sizingOptions = []
            createdView.frame = NSRect(origin: .zero, size: initialSize)
            createdView.autoresizingMask = [.width, .height]
            hostingView = createdView
            targetHostingView = createdView
        }

        if let existing = panel {
            return existing
        }
        let created = QuickCapturePanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.delegate = self
        created.contentView = targetHostingView
        panel = created
        return created
    }

    private func refreshMinimizedOrb() {
        guard presentationState == .minimized else { return }
        minimize()
    }

    private func handleMinimizedOrbDragFinished(_ origin: NSPoint) {
        guard let panel, presentationState == .minimized else { return }
        let clamped = clampOrigin(origin, size: Self.minimizedSize, preferredScreen: panel.screen)
        if clamped != origin {
            applyPanelFrame(panel, frame: NSRect(origin: clamped, size: Self.minimizedSize), animated: true)
        }
        saveOrigin(clamped, xKey: PositionDefaultsKey.minimizedX, yKey: PositionDefaultsKey.minimizedY)
    }

    private func applyPanelFrame(_ targetPanel: QuickCapturePanel, frame: NSRect, animated: Bool) {
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        isProgrammaticMove = true
        targetPanel.setFrame(frame, display: true, animate: shouldAnimate)
        isProgrammaticMove = false
    }

    private func centeredOriginOnActiveScreen(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visibleFrame = screen?.visibleFrame else {
            return NSPoint(x: 200, y: 200)
        }
        let x = visibleFrame.midX - size.width / 2
        let y = visibleFrame.maxY - size.height - max(96, visibleFrame.height * 0.16)
        return NSPoint(x: x, y: y)
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.contains(point) }
    }

    private func clampOrigin(_ origin: NSPoint, size: NSSize, preferredScreen: NSScreen?) -> NSPoint {
        let center = NSPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let screen = screenContaining(point: center)
            ?? preferredScreen
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return origin }
        let margin: CGFloat = 8
        let minX = visible.minX + margin
        let maxX = max(minX, visible.maxX - size.width - margin)
        let minY = visible.minY + margin
        let maxY = max(minY, visible.maxY - size.height - margin)
        return NSPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    private func saveOrigin(_ origin: NSPoint, xKey: String, yKey: String) {
        let defaults = UserDefaults.standard
        defaults.set(Double(origin.x), forKey: xKey)
        defaults.set(Double(origin.y), forKey: yKey)
    }

    private func loadSavedOrigin(xKey: String, yKey: String) -> NSPoint? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: xKey) != nil, defaults.object(forKey: yKey) != nil else {
            return nil
        }
        return NSPoint(x: defaults.double(forKey: xKey), y: defaults.double(forKey: yKey))
    }
}

/// The sender retains the paste until exactly one chat model accepts the complete draft.
@MainActor
final class QuickCaptureTransfer {
    let space: AppSpace
    private let staging: SpaceTemporaryImages
    private(set) var image: URL?
    private var completion: ((Bool) -> Void)?
    private var claimed = false

    init(space: AppSpace, image: Data?, staging: SpaceTemporaryImages = .init(),
         completion: @escaping (Bool) -> Void) throws {
        self.space = space
        self.staging = staging
        self.image = try image.map { try staging.write($0, kind: .paste, space: space) }
        self.completion = completion
    }

    func deliver(_ route: ProductRoute) {
        // A newly opened window may still be mounting its notification receiver.
        Task {
            for _ in 0..<20 {
                ProductRoute.post(route)
                if claimed || completion == nil { return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
            reject()
        }
    }

    func claim(for owner: AppSpace) -> Bool {
        guard owner == space, !claimed, completion != nil else { return false }
        claimed = true
        return true
    }

    func accept(by model: ChatViewModel, files: [URL]) {
        guard claimed, completion != nil, model.space == space, model.spaceScope.isCurrent else { reject(); return }
        if let image { model.managedPastes.insert(image) }
        model.addAttachments((image.map { [$0] } ?? []) + files)
        image = nil
        finish(true)
    }

    func reject() {
        if let image { staging.discardPaste(image, space: space) }
        image = nil
        finish(false)
    }

    private func finish(_ accepted: Bool) {
        let callback = completion
        completion = nil
        callback?(accepted)
    }
}

// MARK: - Quick Capture View

struct QuickCaptureBarView: View {
    let hub: Hub
    let onOpenMainWindow: @MainActor () -> Void
    let onMinimize: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    @State private var draftSpace: AppSpace
    private let panelID: UUID
    @State private var mode: QuickCaptureMode
    @State private var text: String
    @State private var attachedFiles: [URL]
    @State private var pastedImageData: Data?
    @State private var pastedImageName = ""
    @State private var appendToActiveSession = true
    @State private var isDropTargeted = false
    @State private var isSubmitting = false
    @State private var savedNoteSpace: AppSpace?
    @State private var errorMessage: String?
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(
        hub: Hub,
        initialText: String = "",
        initialFileURLs: [URL] = [],
        initialMode: QuickCaptureMode? = nil,
        initialPastedImageData: Data? = nil,
        initialPastedImageName: String = "",
        initialAppendToActiveSession: Bool = true,
        onOpenMainWindow: @escaping @MainActor () -> Void,
        onMinimize: @escaping @MainActor () -> Void = {},
        onClose: @escaping @MainActor () -> Void
    ) {
        self.hub = hub
        panelID = QuickCapturePanelController.shared.presentationID
        _draftSpace = State(initialValue: hub.spaceStore.current)
        self.onOpenMainWindow = onOpenMainWindow
        self.onMinimize = onMinimize
        self.onClose = onClose
        let sanitizedFiles = Array(initialFileURLs.filter(\.isFileURL).prefix(8))
        _mode = State(initialValue: initialMode ?? (sanitizedFiles.isEmpty && initialPastedImageData == nil ? .ask : .note))
        _text = State(initialValue: initialText)
        _attachedFiles = State(initialValue: sanitizedFiles)
        _pastedImageData = State(initialValue: initialPastedImageData)
        _pastedImageName = State(initialValue: initialPastedImageName)
        _appendToActiveSession = State(initialValue: initialAppendToActiveSession)
    }

    private var draft: QuickCapturePanelController.SavedDraft {
        .init(mode: mode, text: text, attachedFiles: attachedFiles, pastedImageData: pastedImageData,
              pastedImageName: pastedImageName, appendToActiveSession: appendToActiveSession)
    }

    private var controller: QuickCapturePanelController { .shared }

    private func persistCurrentDraft() {
        guard panelID == controller.presentationID else { return }
        controller.saveDraft(draft, for: draftSpace)
    }

    private func changeSpace(to next: AppSpace) {
        guard next != draftSpace, panelID == controller.presentationID else { return }
        persistCurrentDraft()
        draftSpace = next
        restoreDraft(for: next)
        savedNoteSpace = nil
        errorMessage = controller.routeError(for: next)
    }

    private var ticket: QuickCapturePanelController.Ticket {
        controller.ticket(for: draftSpace, selection: hub.spaceStore.selectionGeneration)
    }

    private func matches(_ submitted: QuickCapturePanelController.Ticket,
                         _ snapshot: QuickCapturePanelController.SavedDraft) -> Bool {
        panelID == controller.presentationID && currentSpace == draftSpace && submitted == ticket && draft == snapshot
    }

    private func restoreDraft(for space: AppSpace) {
        if let saved = QuickCapturePanelController.shared.savedDraft(for: space) {
            mode = saved.mode
            text = saved.text
            attachedFiles = saved.attachedFiles
            pastedImageData = saved.pastedImageData
            pastedImageName = saved.pastedImageName
            appendToActiveSession = saved.appendToActiveSession
        } else {
            text = ""
            attachedFiles = []
            pastedImageData = nil
            pastedImageName = ""
        }
    }

    private var currentSpace: AppSpace { hub.spaceStore.current }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if mode == .search { return hasText }
        return hasText || pastedImageData != nil || !attachedFiles.isEmpty
    }

    private var hasAttachments: Bool {
        pastedImageData != nil || !attachedFiles.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            inputArea
            if hasAttachments {
                attachmentsRow
            }
            Spacer(minLength: 0)
            footerRow
        }
        .padding(16)
        .frame(
            width: QuickCapturePanelController.panelSize.width,
            height: QuickCapturePanelController.panelSize.height,
            alignment: .topLeading
        )
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                        : AnyShapeStyle(.regularMaterial)
                )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(currentSpace.tint.opacity(0.65))
                .frame(height: 2.5)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? currentSpace.tint : currentSpace.tint.opacity(0.35),
                    lineWidth: isDropTargeted ? 2 : 1
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .onPasteCommand(of: [.png, .tiff, .image]) { _ in
            pasteImageFromClipboard()
        }
        .onAppear {
            savedNoteSpace = nil
            persistCurrentDraft()
            errorMessage = controller.routeError(for: draftSpace)
            inputFocused = true
        }
        .onChange(of: draft) { _, _ in persistCurrentDraft() }
        .onChange(of: currentSpace) { _, next in changeSpace(to: next) }
        .onExitCommand { onClose() }
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            // 双空间锚点：清晰标识当前落盘空间，一键切换防串台（切换时各自保留独立草稿）
            Button {
                let previous = currentSpace
                let next: AppSpace = previous == .work ? .personal : .work
                changeSpace(to: next)
                hub.spaceStore.switchTo(next)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: currentSpace.iconName)
                        .foregroundStyle(currentSpace.tint)
                    Text(L.string(currentSpace.nameKey))
                        .font(.caption.weight(.semibold))
                    Image(systemName: "arrow.left.arrow.right")
                        .meetIcon(.micro, weight: .regular)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(currentSpace.tint.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(L.string("space.switch"))
            .accessibilityIdentifier("quickcapture.space.switch")

            Picker("", selection: $mode) {
                ForEach(QuickCaptureMode.panelModes) { item in
                    Label(L.string(item.titleKey), systemImage: item.icon).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: mode) { _, _ in
                savedNoteSpace = nil
                errorMessage = nil
            }

            Spacer(minLength: 4)

            Button { onMinimize() } label: {
                Image(systemName: "minus.circle.fill")
                    .meetIcon(.navigation)
            }
            .buttonStyle(IconActionButtonStyle())
            .help(L.string("quickcapture.minimize"))
            .accessibilityLabel(L.string("quickcapture.minimize"))
            .accessibilityIdentifier("quickcapture.minimize")

            Button { onClose() } label: {
                Image(systemName: "xmark.circle.fill")
                    .meetIcon(.navigation)
            }
            .buttonStyle(IconActionButtonStyle())
            .help(L.string("common.close"))
            .accessibilityLabel(L.string("common.close"))
        }
    }

    private var inputArea: some View {
        TextField(L.string(mode.placeholderKey), text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .lineLimit(hasAttachments ? 2...3 : 3...4)
            .focused($inputFocused)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .onSubmit { submit() }
            .accessibilityIdentifier("quickcapture.input")
    }

    private var attachmentsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if pastedImageData != nil {
                    attachmentChip(
                        icon: "photo",
                        title: L.string("quickcapture.attachment.clipboard_image")
                    ) {
                        pastedImageData = nil
                        pastedImageName = ""
                    }
                }
                ForEach(attachedFiles, id: \.self) { url in
                    attachmentChip(
                        icon: Self.isImageURL(url) ? "photo" : "doc",
                        title: url.lastPathComponent
                    ) {
                        attachedFiles.removeAll { $0 == url }
                    }
                }
            }
        }
    }

    private func attachmentChip(icon: String, title: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .meetIcon(.micro, weight: .regular)
                .foregroundStyle(currentSpace.tint)
            Text(title)
                .font(.caption)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .meetIcon(.micro, weight: .regular)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    private var footerRow: some View {
        HStack(spacing: 10) {
            if let savedSpace = savedNoteSpace {
                Label(
                    L.format("quickcapture.note.saved", L.string(savedSpace.nameKey)),
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)

                Button(L.string("quickcapture.note.open")) {
                    onClose()
                    onOpenMainWindow()
                    ProductRoute.open(space: savedSpace, page: "notes")
                }
                .buttonStyle(.link)
                .font(.caption)
            } else if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            } else {
                Text(L.string("quickcapture.hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if mode == .ask {
                Toggle(L.string("quickcapture.ask.append_current"), isOn: $appendToActiveSession)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help(L.string("quickcapture.ask.append_current.help"))
            }

            if mode != .search {
                Button {
                    pasteImageFromClipboard()
                } label: {
                    Image(systemName: "photo.on.rectangle.angled")
                        .meetIcon(.control)
                }
                .buttonStyle(.borderless)
                .help(L.string("quickcapture.paste_image"))
                .disabled(isSubmitting)
            }

            if isSubmitting {
                ProgressView().controlSize(.small)
            }

            Button(L.string(mode.actionKey)) { submit() }
                .buttonStyle(.borderedProminent)
                .tint(currentSpace.tint)
                .disabled(!canSubmit)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("quickcapture.submit")
        }
    }

    private func pasteImageFromClipboard() {
        let pasteboard = NSPasteboard.general
        if let data = pasteboard.data(forType: .png) {
            pastedImageData = data
            pastedImageName = "clipboard.png"
            savedNoteSpace = nil
            errorMessage = nil
            return
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            pastedImageData = png
            pastedImageName = "clipboard.png"
            savedNoteSpace = nil
            errorMessage = nil
        } else {
            errorMessage = L.string("quickcapture.paste_image.empty")
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard currentSpace == draftSpace else { return false }
        persistCurrentDraft()
        let submitted = ticket, snapshot = draft
        return QuickCaptureDrop.load(providers) { urls in
            guard matches(submitted, snapshot) else { return }
            for url in urls where !attachedFiles.contains(url) && attachedFiles.count < 8 {
                attachedFiles.append(url)
            }
            persistCurrentDraft()
            savedNoteSpace = nil
            errorMessage = nil
        }
    }

    private func submit() {
        guard canSubmit, currentSpace == draftSpace, panelID == controller.presentationID else { return }
        persistCurrentDraft()
        let submitted = ticket, snapshot = draft
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetSpace = currentSpace
        savedNoteSpace = nil
        errorMessage = nil

        switch mode {
        case .ask:
            do {
                let transfer = try QuickCaptureTransfer(space: targetSpace, image: pastedImageData) { accepted in
                    isSubmitting = false
                    if accepted {
                        if matches(submitted, snapshot) {
                            controller.acknowledge(submitted)
                            clearInput()
                            onClose()
                        } else if currentSpace != targetSpace || controller.presentationState != .expanded {
                            controller.acknowledge(submitted)
                        }
                    } else {
                        controller.routeFailed(submitted)
                        if matches(submitted, snapshot) { errorMessage = L.string("quickcapture.route.failed") }
                    }
                }
                isSubmitting = true
                let route = ProductRoute(space: targetSpace, page: "chat", draft: trimmed,
                    attachmentURLs: attachedFiles, appendToActiveSession: appendToActiveSession, quickCapture: transfer)
                onOpenMainWindow()
                transfer.deliver(route)
            } catch {
                errorMessage = L.string("chat.attach.paste_failed")
            }

        case .search:
            guard !trimmed.isEmpty else { return }
            clearInput()
            QuickCapturePanelController.shared.clearDraft(for: targetSpace)
            onClose()
            onOpenMainWindow()
            ProductRoute.post(.init(space: targetSpace, page: "search", searchQuery: trimmed))

        case .note:
            let filesSnapshot = attachedFiles
            let pastedSnapshot = pastedImageData
            let pastedNameSnapshot = pastedImageName
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                await hub.prepare(targetSpace)
                guard let store = hub.makeNoteStore(for: targetSpace) else {
                    if matches(submitted, snapshot) { errorMessage = L.string("error.database") }
                    return
                }
                var imageData: Data? = pastedSnapshot
                var imageName = pastedNameSnapshot
                var imageTitle = ""
                var remainingFiles = filesSnapshot

                if imageData == nil, let imageIndex = remainingFiles.firstIndex(where: Self.isImageURL) {
                    let imageURL = remainingFiles[imageIndex]
                    if let loaded = await Task.detached(priority: .userInitiated, operation: { try? Data(contentsOf: imageURL) }).value, !loaded.isEmpty {
                        imageData = loaded
                        imageName = imageURL.lastPathComponent
                        imageTitle = imageURL.deletingPathExtension().lastPathComponent
                        remainingFiles.remove(at: imageIndex)
                    }
                }
                if imageData != nil {
                    imageTitle = Self.resolvedImageTitle(imageTitle)
                }

                var noteParts: [String] = []
                if !trimmed.isEmpty { noteParts.append(trimmed) }
                if !remainingFiles.isEmpty {
                    let list = remainingFiles.map { "- `\($0.path)`" }.joined(separator: "\n")
                    noteParts.append(list)
                }
                let finalText = noteParts.joined(separator: "\n\n")
                do {
                    _ = try await store.createQuickNote(
                        text: finalText,
                        image: imageData,
                        imageName: imageName,
                        imageTitle: imageTitle
                    )
                    guard matches(submitted, snapshot) else {
                        if currentSpace != targetSpace || controller.presentationState != .expanded {
                            controller.acknowledge(submitted)
                        }
                        return
                    }
                    controller.acknowledge(submitted)
                    clearInput()
                    savedNoteSpace = targetSpace
                    inputFocused = true
                } catch {
                    if matches(submitted, snapshot) { errorMessage = L.actionableError(error, fallbackKey: "error.database") }
                }
            }
        }
    }

    private func clearInput() {
        text = ""
        attachedFiles = []
        pastedImageData = nil
        pastedImageName = ""
    }

    static func resolvedImageTitle(_ candidate: String, date: Date = .now) -> String {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return L.format("notes.capture.imageTitle", date.formatted(date: .abbreviated, time: .shortened))
    }

    private static func isImageURL(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }
}

// MARK: - Minimized Robot Orb

/// 缩小态悬浮小机器人圆球：支持单指自由拖动、单击展开、拖入文件直达面板及右键快捷菜单。
private struct QuickCaptureMinimizedOrbView: View {
    let hub: Hub
    let onExpand: @MainActor () -> Void
    let onDropFiles: @MainActor ([URL]) -> Void
    let onSwitchSpace: @MainActor () -> Void
    let onOpenMainWindow: @MainActor () -> Void
    let onClose: @MainActor () -> Void
    let onDragFinished: @MainActor (NSPoint) -> Void

    @State private var isHovered = false
    @State private var isDropTargeted = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var currentSpace: AppSpace { hub.spaceStore.current }
    private var hasDraft: Bool { QuickCapturePanelController.shared.hasSavedDraft(for: currentSpace) }

    private var robotImage: NSImage {
        MenuBarRobotDrawing.image(state: .ready, frame: 0, targetSize: NSSize(width: 28, height: 24))
    }

    var body: some View {
        let size = QuickCapturePanelController.minimizedSize
        ZStack {
            Circle()
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                        : AnyShapeStyle(.regularMaterial)
                )
                .overlay {
                    Circle()
                        .fill(currentSpace.tint.opacity(isDropTargeted ? 0.22 : (isHovered ? 0.14 : 0.08)))
                }
                .overlay {
                    Circle()
                        .strokeBorder(
                            isDropTargeted ? currentSpace.tint : currentSpace.tint.opacity(isHovered ? 0.72 : 0.42),
                            lineWidth: isDropTargeted ? 2.5 : 1.5
                        )
                }

            Image(nsImage: robotImage)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 28, height: 24)
                .foregroundStyle(Color.primary)
                .offset(y: -0.5)

            if hasDraft {
                Circle()
                    .fill(currentSpace.tint)
                    .frame(width: 8, height: 8)
                    .overlay {
                        Circle()
                            .stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(6)
            }

            QuickCaptureOrbInteractionOverlay(
                onClick: onExpand,
                onDragFinished: onDragFinished,
                onSwitchSpace: onSwitchSpace,
                onOpenMainWindow: onOpenMainWindow,
                onClose: onClose
            )
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(isHovered && !reduceMotion ? 1.03 : 1.0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
        .contentShape(Circle())
        .onHover { isHovered = $0 }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleOrbFileDrop(providers)
        }
        .help("\(L.string("quickcapture.orb.expand")) · \(L.string(currentSpace.nameKey))")
        .accessibilityLabel(Text(L.string("quickcapture.orb.expand")))
        .accessibilityIdentifier("quickcapture.orb")
    }

    private func handleOrbFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let controller = QuickCapturePanelController.shared
        let ticket = controller.ticket(for: currentSpace, selection: hub.spaceStore.selectionGeneration)
        return QuickCaptureDrop.load(providers) { urls in
            guard controller.ticket(for: currentSpace, selection: hub.spaceStore.selectionGeneration) == ticket else { return }
            onDropFiles(urls)
        }
    }
}

private enum QuickCaptureDrop {
    static func load(_ providers: [NSItemProvider], apply: @escaping @MainActor @Sendable ([URL]) -> Void) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }
        final class CollectedURLs: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                if !items.contains(url), items.count < 8 { items.append(url) }
                lock.unlock()
            }
            func snapshot() -> [URL] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }
        let collected = CollectedURLs()
        let group = DispatchGroup()
        for provider in matching {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                if let url, url.isFileURL {
                    collected.append(url)
                }
            }
        }
        group.notify(queue: .main) {
            let urls = collected.snapshot()
            if !urls.isEmpty {
                Task { @MainActor in apply(urls) }
            }
        }
        return true
    }
}

/// 使用 AppKit 鼠标事件精确区分悬浮球的“拖拽移动”与“单击展开”，并支持未激活状态首次点击即响应。
private struct QuickCaptureOrbInteractionOverlay: NSViewRepresentable {
    let onClick: @MainActor () -> Void
    let onDragFinished: @MainActor (NSPoint) -> Void
    let onSwitchSpace: @MainActor () -> Void
    let onOpenMainWindow: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    func makeNSView(context: Context) -> OrbInteractionNSView {
        let view = OrbInteractionNSView()
        updateCallbacks(on: view)
        return view
    }

    func updateNSView(_ nsView: OrbInteractionNSView, context: Context) {
        updateCallbacks(on: nsView)
    }

    private func updateCallbacks(on view: OrbInteractionNSView) {
        view.onClick = onClick
        view.onDragFinished = onDragFinished
        view.onSwitchSpace = onSwitchSpace
        view.onOpenMainWindow = onOpenMainWindow
        view.onClose = onClose
    }
}

@MainActor
private final class OrbInteractionNSView: NSView {
    var onClick: (@MainActor () -> Void)?
    var onDragFinished: (@MainActor (NSPoint) -> Void)?
    var onSwitchSpace: (@MainActor () -> Void)?
    var onOpenMainWindow: (@MainActor () -> Void)?
    var onClose: (@MainActor () -> Void)?

    private var mouseDownScreenPoint: NSPoint?
    private var initialWindowOrigin: NSPoint?
    private var didDrag = false
    private let dragThreshold: CGFloat = 4

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        mouseDownScreenPoint = NSEvent.mouseLocation
        initialWindowOrigin = window.frame.origin
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let downPoint = mouseDownScreenPoint, let startOrigin = initialWindowOrigin else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - downPoint.x
        let dy = current.y - downPoint.y
        if !didDrag && hypot(dx, dy) > dragThreshold {
            didDrag = true
        }
        if didDrag {
            window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            mouseDownScreenPoint = nil
            initialWindowOrigin = nil
            didDrag = false
        }
        if didDrag {
            if let origin = window?.frame.origin {
                onDragFinished?(origin)
            }
        } else {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        let expandItem = NSMenuItem(title: L.string("quickcapture.orb.expand"), action: #selector(handleExpand), keyEquivalent: "")
        expandItem.target = self
        menu.addItem(expandItem)

        let switchItem = NSMenuItem(title: L.string("space.switch"), action: #selector(handleSwitchSpace), keyEquivalent: "")
        switchItem.target = self
        menu.addItem(switchItem)

        let openMainItem = NSMenuItem(title: L.string("quickcapture.orb.open_main"), action: #selector(handleOpenMainWindow), keyEquivalent: "")
        openMainItem.target = self
        menu.addItem(openMainItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: L.string("common.close"), action: #selector(handleClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func handleExpand() { onClick?() }
    @objc private func handleSwitchSpace() { onSwitchSpace?() }
    @objc private func handleOpenMainWindow() { onOpenMainWindow?() }
    @objc private func handleClose() { onClose?() }
}
