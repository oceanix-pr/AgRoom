import SwiftUI
import AppKit
import Observation
import AgRoomUI
import AgRoomCore

// MARK: - App Delegate

/// 应用代理：菜单栏状态项常驻 + 窗口重开处理
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updates = AppUpdateService()
    private var statusItem: NSStatusItem?
    private var pinnedAppsMenuItem: NSMenuItem?
    private var hotkeyHintMenuItem: NSMenuItem?
    private var pinnedAppsObserver: NSObjectProtocol?
    private var hotkeyPreferencesObserver: NSObjectProtocol?
    private var menuBarRobot: MenuBarRobotController?
    private weak var menuBarHub: Hub?
    var createMainWindow: (@MainActor () -> Void)?
    /// 退出确认中：避免 `applicationShouldTerminate` 重入再次弹窗。
    private var isResolvingTermination = false

    /// 主窗口只按显式标识查找，不能回落到邮件或小应用窗口。
    ///
    /// 加入邮件撰写独立窗口后，`NSApp.windows.first` 可能选中编辑器；菜单、快捷键、
    /// Dock 重开与设置入口都必须用同一个查找规则。
    private var mainWindow: NSWindow? { NSApp.agRoomMainWindow }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for space in AppSpace.allCases { SpaceTemporaryImages().discardOrphanFrames(space: space) }
        // 外观偏好（设置页持久化；nil = 跟随系统）
        let saved = UserDefaults.standard.string(forKey: "agroom.appearance") ?? ""
        AppAppearance.apply(AppAppearance(rawValue: saved) ?? .system)
        setupStatusItem()
        setupGlobalHotkey()
        // 守护进程监督：遗留移交补拉续跑 + 完成通知刷新（后台任务接续入口）
        ChatRunRegistry.shared.sweepConversationAttachments()
        Task { await sweepTemporaryImages() }
        DaemonSupervisor.shared.start()
        // 定时任务：App 内调度，关闭窗口后仍驻留菜单栏执行
        ScheduledTaskCenter.shared.start()
        updates.start()
        // 允许通过背景区域拖动窗口（默认标题栏下保留，拖拽体验不变）
        for window in NSApp.windows {
            window.isMovableByWindowBackground = true
        }
    }

    /// 退出前移交：仍在流式运行的对话轮写入移交文件并拉起守护进程，
    /// 只要电脑不进入休眠，任务即可执行完毕；守护进程全部完成后自动退出
    ///
    /// 加入邮件撰写窗口后还要处理两件事：把未落盘的草稿保存到各自空间，以及在有邮件
    /// 正在投递时让用户明确选择「稍后退出」或「立即退出」（投递是已发生的外部副作用）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isResolvingTermination { return .terminateLater }
        if updates.installationRequested && !updates.canInstall() { return .terminateCancel }
        if MailComposeLifecycle.hasInFlightSends {
            isResolvingTermination = true
            presentSendInFlightAlert()
            return .terminateLater
        }
        isResolvingTermination = true
        Task { @MainActor in
            await self.finishTermination()
        }
        return .terminateLater
    }

    /// 有邮件正在投递时的退出确认。
    private func presentSendInFlightAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L.string("mail.exit.sending.title")
        alert.informativeText = L.string("mail.exit.sending.message")
        alert.addButton(withTitle: L.string("mail.exit.sending.wait"))
        let quitButton = alert.addButton(withTitle: L.string("mail.exit.sending.quit"))
        quitButton.hasDestructiveAction = true
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.isResolvingTermination = false
                guard response == .alertSecondButtonReturn else {
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
                self.isResolvingTermination = true
                await self.finishTermination()
            }
        }
        if let window = mainWindow ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    private func finishTermination() async {
        let installingUpdate = updates.installationRequested
        let canQuit = await AppQuitSequence.shouldQuit(
            markdown: { true },
            mail: {
                guard await MailComposeLifecycle.saveAllDrafts() else {
                    self.presentTerminationBlockedAlert(messageKey: "mail.exit.draft_failed", titleKey: "mail.compose.saveDraftFailed")
                    return false
                }
                return true
            },
            nativeApps: {
                if await NativeAppLifecycle.saveAll() { return true }
                if installingUpdate {
                    self.presentTerminationBlockedAlert(messageKey: "updates.busy.detail", titleKey: "updates.busy.title")
                    return false
                }
                return self.confirmDiscard(title: "apps.close.failed", message: "apps.exit.failed")
            },
            prepareNotes: {
                guard await NotesLifecycle.prepareForTermination() else {
                    self.presentTerminationBlockedAlert(messageKey: "notes.exit.failed")
                    return false
                }
                return true
            },
            handoff: {
                // Never launch the old relay daemon while replacing the app bundle.
                if installingUpdate {
                    await self.sweepTemporaryImages()
                    return self.updates.canInstall()
                }
                return await self.performTerminationHandoff()
            },
            resumeNotes: { NotesLifecycle.resumeAfterCancelledExit() },
            resumeApps: { NativeAppLifecycle.resumeVisible() }
        )
        if !canQuit { isResolvingTermination = false }
        if canQuit && !installingUpdate { await sweepTemporaryImages() }
        NSApp.reply(toApplicationShouldTerminate: canQuit)
    }

    private func confirmDiscard(title: String, message: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L.string(title)
        alert.informativeText = L.string(message)
        alert.addButton(withTitle: L.string("common.cancel"))
        let discardButton = alert.addButton(withTitle: L.string("apps.close.discard"))
        discardButton.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func performTerminationHandoff() async -> Bool {
        let result = await ChatRunRegistry.shared.prepareForQuit(
            confirmStop: { details in
                self.confirmQuit(message: "app.exit.active.message", action: "app.exit.stop", details: details)
            },
            confirmUnfinished: {
                self.confirmQuit(message: "app.exit.unfinished.message", action: "app.exit.anyway")
            },
            ensureRelay: { handedOff in
                // A previous READY failure can leave records even with no new handoffs.
                guard handedOff > 0 || DaemonHandoffStore.standard.hasActionableRecords || NoteBackgroundHandoff.hasRequests
                else { return true }
                return await DaemonController.spawnRelayDaemon()
            }
        )
        switch result {
        case .ready: return true
        case .cancelled: return false
        case .relayFailed: presentTerminationBlockedAlert(messageKey: "app.exit.relay_failed.message")
        case .uncertainHandoff: presentTerminationBlockedAlert(messageKey: "app.exit.uncertain.message")
        }
        return false
    }

    private func confirmQuit(message: String, action: String, details: [String] = []) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L.string("app.exit.tasks.title")
        alert.informativeText = ([L.string(message)] + details.prefix(6)).joined(separator: "\n")
        alert.addButton(withTitle: L.string("common.cancel")).keyEquivalent = "\r"
        alert.addButton(withTitle: L.string(action)).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func presentTerminationBlockedAlert(
        messageKey: String,
        titleKey: String = "app.exit.active.title"
    ) {
        let alert = NSAlert()
        alert.messageText = L.string(titleKey)
        alert.informativeText = L.string(messageKey)
        alert.addButton(withTitle: L.string("common.ok"))
        _ = alert.runModal()
    }

    private func sweepTemporaryImages() async {
        let sources = AppSpace.allCases.compactMap { space in
            ChatRunRegistry.shared.temporaryImageReferences(in: space).map { (space, $0.names, $0.snapshots) }
        }
        await Task.detached(priority: .utility) {
            let handoffs = DaemonHandoffStore.standard
            let ownership = handoffs.ownershipSnapshot()
            guard !ownership.hasUnattributedQuarantine else { return }
            for (space, drafts, snapshots) in sources where !ownership.unattributedSpaces.contains(space)
                && ownership.ambiguousRunIDsBySpace[space, default: []].isEmpty {
                do {
                    var retained = drafts
                    for snapshot in snapshots { retained.formUnion(try SpaceTemporaryImages.referencedNames(in: snapshot)) }
                    for record in handoffs.records(in: space) where record.record.state.isActionable {
                        retained.formUnion(try SpaceTemporaryImages.referencedNames(in: record.record))
                    }
                    SpaceTemporaryImages().prune(space: space, retaining: retained)
                } catch {
                    HubLogger.shared.warning("Temporary image sweep deferred: \(HubLogger.safeErrorSummary(error))")
                }
            }
        }.value
    }

    func applicationWillTerminate(_ notification: Notification) {
        for space in AppSpace.allCases { SpaceTemporaryImages().discardOrphanFrames(space: space) }
        ScopedHTTPTransportPool.shared.invalidateAll()
        ManagedSubprocessLifetime.shutdownAllWorkers()
        SourceKitLSPTransport.invalidateAll()
        menuBarRobot?.stop()
        HotkeyManager.shared.unregister()
        ScheduledTaskCenter.shared.stop()
    }

    // MARK: - Global Hotkey

    private func setupGlobalHotkey() {
        HotkeyManager.shared.onToggle = { [weak self] in
            self?.toggleMainWindow()
        }
        HotkeyManager.shared.onCaptureNote = { [weak self] in
            self?.openMainWindow(page: .notes)
            AppNavigation.shared.performInCurrentSpace(.noteScreenshot)
        }
        HotkeyManager.shared.register()
    }

    /// 全局快捷键行为：主窗口可见且在前台时隐藏，否则唤起
    private func toggleMainWindow() {
        let window = mainWindow
        if NSApp.isActive, let window, window.isVisible {
            window.orderOut(nil)
            NSApp.hide(nil)
        } else {
            showMainWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag || mainWindow?.isVisible != true || mainWindow?.isMiniaturized == true {
            showMainWindow()
        }
        for window in NSApp.windows {
            window.isMovableByWindowBackground = true
        }
        return true
    }

    // MARK: - Status Item

    private func setupStatusItem() {
        // 所有表情共用固定宽度，双手与鼾睡标记不会挤动旁边的菜单栏项目。
        let item = NSStatusBar.system.statusItem(withLength: 28)

        let menu = NSMenu()

        let showItem = NSMenuItem(
            title: L.string("menu.show_app"),
            action: #selector(showMainWindow),
            keyEquivalent: ""
        )
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())

        // 菜单栏直切工作空间 / 生活空间，保留双空间心智并支持就地切换
        for space in AppSpace.allCases {
            let spaceItem = NSMenuItem(
                title: L.string(space.nameKey),
                action: #selector(switchSpaceFromMenuBar(_:)),
                keyEquivalent: ""
            )
            spaceItem.target = self
            spaceItem.representedObject = space
            spaceItem.state = (menuBarHub?.spaceStore.current == space) ? .on : .off
            menu.addItem(spaceItem)
        }
        menu.addItem(.separator())

        for command in [AppMenuCommand.quickCapture, .newChat, .search, .taskCenter, .artifactLibrary, .noteRecording, .noteScreenshot, .notePaste] {
            let entry = NSMenuItem(title: L.string(command.labelKey), action: #selector(performMenuCommand(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = command.rawValue
            menu.addItem(entry)
        }
        menu.addItem(.separator())

        let pinnedItem = NSMenuItem(title: L.string("apps.menubar.section"), action: nil, keyEquivalent: "")
        pinnedItem.submenu = NSMenu()
        pinnedItem.isHidden = true
        menu.addItem(pinnedItem)
        pinnedAppsMenuItem = pinnedItem

        let appsItem = NSMenuItem(title: L.string("nav.apps"), action: #selector(openApps), keyEquivalent: "")
        appsItem.target = self
        menu.addItem(appsItem)

        // 设置 / 帮助：唤起主窗口并切到对应功能页（与应用菜单同一入口）
        let settingsItem = NSMenuItem(
            title: L.string("nav.settings"),
            action: #selector(openSettings),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let helpItem = NSMenuItem(
            title: L.string("nav.help"),
            action: #selector(openHelp),
            keyEquivalent: ""
        )
        helpItem.target = self
        menu.addItem(helpItem)

        // 全局快捷键提示（动态跟随用户配置的全局热键）
        let hintItem = NSMenuItem(title: GlobalHotkeyPreferences.formattedToggleShortcut(), action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)
        hotkeyHintMenuItem = hintItem
        if hotkeyPreferencesObserver == nil {
            hotkeyPreferencesObserver = NotificationCenter.default.addObserver(
                forName: GlobalHotkeyPreferences.didChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.hotkeyHintMenuItem?.title = GlobalHotkeyPreferences.formattedToggleShortcut()
                }
            }
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L.string("menu.quit"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
        if let button = item.button {
            let robot = MenuBarRobotController(button: button)
            menuBarRobot = robot
            menu.delegate = robot
            if let hub = menuBarHub { robot.bind(hub: hub) }
            installMenuBarDropTarget(on: button)
        }
    }

    /// 菜单栏图标拖放接收：拖入 Finder 文件、截图或文本时直接唤起悬浮快问/速记栏。
    private func installMenuBarDropTarget(on button: NSStatusBarButton) {
        let overlay = MenuBarDropOverlayView(frame: button.bounds) { [weak self] urls, text in
            guard let self, let hub = self.menuBarHub else { return }
            QuickCapturePanelController.shared.show(
                hub: hub,
                initialText: text ?? "",
                initialFileURLs: urls,
                initialMode: urls.isEmpty ? .ask : .note,
                onOpenMainWindow: { [weak self] in self?.showMainWindow() }
            )
        }
        overlay.autoresizingMask = [.width, .height]
        button.addSubview(overlay)
    }

    func bindMenuBar(to hub: Hub) {
        menuBarHub = hub
        menuBarRobot?.bind(hub: hub)
        if pinnedAppsObserver == nil {
            pinnedAppsObserver = NotificationCenter.default.addObserver(
                forName: MenuBarPinnedApps.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshPinnedAppsMenu() }
            }
        }
        refreshSpaceMenuState()
    }

    func refreshSpaceMenuState() {
        guard let menu = statusItem?.menu, let current = menuBarHub?.spaceStore.current else { return }
        for item in menu.items {
            if let space = item.representedObject as? AppSpace {
                item.title = L.string(space.nameKey)
                item.state = (space == current) ? .on : .off
            }
        }
        refreshPinnedAppsMenu()
    }

    private func refreshPinnedAppsMenu() {
        guard let pinnedAppsMenuItem, let hub = menuBarHub else { return }
        pinnedAppsMenuItem.title = L.string("apps.menubar.section")
        let space = hub.spaceStore.current
        Task {
            let items = await MenuBarPinnedApps.pinnedItems(hub: hub, space: space)
            guard self.menuBarHub?.spaceStore.current == space else { return }
            let submenu = NSMenu()
            for entry in items {
                let menuItem = NSMenuItem(title: entry.title, action: #selector(openPinnedMiniApp(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = entry.id
                submenu.addItem(menuItem)
            }
            pinnedAppsMenuItem.submenu = submenu
            pinnedAppsMenuItem.isHidden = items.isEmpty
        }
    }

    @objc private func openPinnedMiniApp(_ sender: NSMenuItem) {
        guard let appID = sender.representedObject as? String, let hub = menuBarHub else { return }
        MenuBarPinnedApps.openPinned(appID: appID, hub: hub, space: hub.spaceStore.current)
    }

    @objc private func switchSpaceFromMenuBar(_ sender: NSMenuItem) {
        guard let space = sender.representedObject as? AppSpace, let hub = menuBarHub else { return }
        hub.spaceStore.switchTo(space)
        refreshSpaceMenuState()
        showMainWindow()
    }

    func refreshMenuTitles() {
        guard let menu = statusItem?.menu else { return }
        refreshSpaceMenuState()
        for item in menu.items {
            if let raw = item.representedObject as? String, let command = AppMenuCommand(rawValue: raw) {
                item.title = L.string(command.labelKey)
            }
        }
        for (action, key) in [
            (#selector(showMainWindow), "menu.show_app"), (#selector(openApps), "nav.apps"),
            (#selector(openSettings), "nav.settings"), (#selector(openHelp), "nav.help"),
            (#selector(NSApplication.terminate(_:)), "menu.quit")
        ] {
            menu.items.first { $0.action == action }?.title = L.string(key)
        }
    }

    @objc private func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow {
            if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
            mainWindow.makeKeyAndOrderFront(nil)
        } else { createMainWindow?() }
    }

    @objc private func openApps() { openMainWindow(page: .apps) }

    @objc private func performMenuCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = AppMenuCommand(rawValue: raw) else { return }
        perform(command)
    }

    func perform(_ command: AppMenuCommand) {
        guard let hub = menuBarHub else { return }
        if command == .quickCapture {
            QuickCapturePanelController.shared.toggle(hub: hub) { [weak self] in
                self?.showMainWindow()
            }
            return
        }
        showMainWindow()
        AppNavigation.shared.perform(command, space: hub.spaceStore.current)
    }

    /// 状态项「设置」：唤起主窗口并切到设置页
    @objc private func openSettings() {
        openMainWindow(page: .settings)
    }

    /// 状态项「帮助」：唤起主窗口并切到帮助页
    @objc private func openHelp() {
        openMainWindow(page: .help)
    }

    /// 唤起主窗口并跳转到指定功能页
    func openMainWindow(page: HubNavItem) {
        showMainWindow()
        AppNavigation.shared.open(page: page)
    }
}

// MARK: - AgRoom App

/// 主窗口查找：仅接受显式身份，关闭后由 Window scene 重建。
///
/// 撰写窗口有自己的标识，因此不会在「显示阿吉屋」等入口里被误当作主窗口。
extension NSApplication {
    var agRoomMainWindow: NSWindow? {
        windows.first { $0.identifier == AgRoomWindowIdentifier.main }
    }
}

@main
struct AgRoom: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var hub = Hub()
    @State private var languageManager = LanguageManager.shared

    var body: some Scene {
        Window(L.string("app.name"), id: "agroom.main") {
            RootView(hub: hub)
                .environment(languageManager)
                .environment(\.appUpdateActions, appDelegate.updates.actions)
                .environment(\.locale, Locale(identifier: languageManager.activeLanguageCode))
                .environment(\.layoutDirection, languageManager.layoutDirection)
                .id(languageManager.version)
                .background(MainWindowConfiguration())
                .background(MainWindowRegistration(appDelegate: appDelegate))
                .task { appDelegate.bindMenuBar(to: hub) }
        }
        // 使用全窗口统一工具栏，隐藏可见应用名，保留 Window 的语义标题。
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1200, height: 760)
        .commands {
            ReadingTextCommands()
            AppMenuCommands(openPage: openMainWindow, perform: appDelegate.perform, currentSpace: { hub.spaceStore.current })
            CommandGroup(after: .appInfo) {
                if let updates = appDelegate.updates.actions {
                    Button(L.string("updates.check"), action: updates.check)
                        .disabled(!updates.canCheck)
                } else if let url = AppUpdateActions.releasesURL {
                    Link(L.string("updates.releases"), destination: url)
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button(L.string("nav.settings")) {
                    openMainWindow(page: .settings)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button(L.string("nav.help")) {
                    openMainWindow(page: .help)
                }
            }
        }
    }

    /// 唤起主窗口并跳转到指定功能页
    private func openMainWindow(page: HubNavItem) {
        appDelegate.openMainWindow(page: page)
    }
}

private struct MainWindowRegistration: View {
    let appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var languageManager = LanguageManager.shared
    var body: some View {
        Color.clear.onAppear { appDelegate.createMainWindow = { openWindow(id: "agroom.main") } }
            .onChange(of: languageManager.version) { _, _ in appDelegate.refreshMenuTitles() }
    }
}

/// 按主窗口挂载配置身份与标题栏，覆盖新建窗口和根视图重建。
@MainActor
private struct MainWindowConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowView {
        WindowView()
    }

    func updateNSView(_ nsView: WindowView, context: Context) {
        nsView.applyConfiguration()
    }

    static func dismantleNSView(_ nsView: WindowView, coordinator: ()) {
        nsView.removeDoubleClickMonitor()
    }

    final class WindowView: NSView {
        private var doubleClickMonitor: Any?
        private var consumingDoubleClick = false

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            removeDoubleClickMonitor()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyConfiguration()
        }

        func applyConfiguration() {
            guard let window else { return }
            // 主窗口显式标识：撰写窗口有自己的标识，二者不能互相误认
            if window.identifier == nil { window.identifier = AgRoomWindowIdentifier.main }
            // 根视图重建后仍隐藏可见标题；窗口标题本身保留给窗口菜单等系统入口。
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            // RootView 在整个分栏顶边画常驻细线，关闭系统分隔效果以免重复。
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }

            if doubleClickMonitor == nil {
                doubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                    let handled = MainActor.assumeIsolated {
                        self?.handleTitlebarDoubleClick(event) ?? false
                    }
                    return handled ? nil : event
                }
            }
        }

        func removeDoubleClickMonitor() {
            if let doubleClickMonitor { NSEvent.removeMonitor(doubleClickMonitor) }
            doubleClickMonitor = nil
            consumingDoubleClick = false
        }

        private func handleTitlebarDoubleClick(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            if event.type == .leftMouseUp {
                guard consumingDoubleClick else { return false }
                consumingDoubleClick = false
                return true
            }
            consumingDoubleClick = false
            guard event.clickCount == 2,
                  !window.styleMask.contains(.fullScreen), window.attachedSheet == nil,
                  isTitlebarBackground(at: event.locationInWindow, in: window) else { return false }

            // 使用 AppKit 的标准缩放来保留原窗口大小；吞掉这次双击，避免系统再执行一次。
            consumingDoubleClick = true
            window.performZoom(nil)
            return true
        }

        private func isTitlebarBackground(at point: NSPoint, in window: NSWindow) -> Bool {
            guard point.y >= window.contentLayoutRect.maxY,
                  let frameView = window.contentView?.superview,
                  let hitView = frameView.hitTest(frameView.convert(point, from: nil)) else { return false }

            // SwiftUI 工具栏按钮的宿主不是 NSControl，需按实际视图范围排除。
            for item in window.toolbar?.items ?? [] {
                guard let view = item.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
                if view.convert(view.bounds, to: nil).contains(point) { return false }
            }
            // 交通灯、原生搜索框及其内部宿主保持各自的双击行为。
            var ancestor: NSView? = hitView
            while let view = ancestor {
                if view is NSControl || !view.mouseDownCanMoveWindow { return false }
                ancestor = view.superview
            }
            return true
        }
    }
}

/// 菜单栏状态项拖放透明覆盖层：不拦截正常点击，仅在拖入文件或文本时高亮并触发快问/速记栏。
@MainActor
private final class MenuBarDropOverlayView: NSView {
    private let onDrop: @MainActor ([URL], String?) -> Void
    private var isDragHighlighted = false {
        didSet { needsDisplay = true }
    }

    init(frame: NSRect, onDrop: @escaping @MainActor ([URL], String?) -> Void) {
        self.onDrop = onDrop
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseDown(with event: NSEvent) {
        superview?.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        superview?.rightMouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isDragHighlighted else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 4, yRadius: 4).fill()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canAccept(sender.draggingPasteboard) else { return [] }
        isDragHighlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragHighlighted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        canAccept(sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragHighlighted = false
        let pasteboard = sender.draggingPasteboard
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let text = urls.isEmpty ? pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        guard !urls.isEmpty || (text?.isEmpty == false) else { return false }
        onDrop(urls, text)
        return true
    }

    private func canAccept(_ pasteboard: NSPasteboard) -> Bool {
        if let types = pasteboard.types {
            return types.contains(.fileURL) || types.contains(.string)
        }
        return false
    }
}
