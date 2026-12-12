import AppKit
import SwiftUI
import AgRoomCore

/// A resumable first task: choose an outcome, verify the configured model, select sources,
/// then run through the same chat, approval and artifact flow as every subsequent task.
struct OnboardingView: View {
    let scope: SpaceScope
    let onFinish: (FirstTaskRequest?) -> Void
    var onConfigureMail: (() -> Void)?
    @State private var setup: FirstTaskSetupModel
    @State private var showingProvider = false
    @State private var sourcePanel: NSOpenPanel?
    @State private var quickPreset: ProviderPreset = .deepseek
    @State private var quickAPIKey = ""
    @State private var quickModelOverride = ""
    @State private var quickSaving = false
    @State private var quickError: String?
    /// 渐进折叠引导：用户可随时点击「更改」展开任意已完成步骤；nil 时自动聚焦当前待办步骤。
    @State private var manualExpandedStep: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeStep: Int {
        if let manualExpandedStep { return manualExpandedStep }
        if !setup.connected { return 2 }
        if !setup.sourcesReady { return 3 }
        return 3
    }

    private var quickPresets: [ProviderPreset] {
        [.deepseek, .qwen, .glm, .kimi, .openai, .anthropic, .ollama, .lmstudio, .vllm]
    }

    init(scope: SpaceScope, onFinish: @escaping (FirstTaskRequest?) -> Void, onConfigureMail: (() -> Void)? = nil) {
        self.scope = scope
        self.onFinish = onFinish
        self.onConfigureMail = onConfigureMail
        self._setup = State(initialValue: FirstTaskSetupModel(scope: scope))
    }

    init(scope: SpaceScope, setup: FirstTaskSetupModel, onFinish: @escaping (FirstTaskRequest?) -> Void) {
        self.scope = scope
        self.onFinish = onFinish
        self._setup = State(initialValue: setup)
    }

    var body: some View {
        @Bindable var setup = setup
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 10) {
                Text(L.string("product.setup.title")).font(.title.bold())
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    SpaceIdentityTag(space: scope.space)
                    Text("· " + L.string("workspace.default.name"))
                        .font(MeetTypography.secondary)
                        .foregroundStyle(NavigationAppearance.supportingText)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(scope.space.tint.opacity(0.10), in: Capsule())
            }
            Text(L.string("product.setup.description")).foregroundStyle(NavigationAppearance.supportingText)
            Text(L.string("onboarding.space_isolation_hint"))
                .font(MeetTypography.secondary)
                .foregroundStyle(NavigationAppearance.supportingText)
            onboardingStepProgress
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 步骤 1：选择任务（默认已完成折叠为单行摘要，点击「更改」随时展开）
                    onboardingStepCard(
                        index: 1,
                        title: L.string("product.setup.task"),
                        summary: L.string("product.template.\(setup.template).title"),
                        done: setup.isLoaded,
                        expanded: activeStep == 1
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            Picker(L.string("product.setup.task"), selection: $setup.template) {
                                ForEach(["organize", "compare", "mail"], id: \.self) { value in
                                    Text(L.string("product.template.\(value).title")).tag(value)
                                }
                            }.pickerStyle(.segmented).labelsHidden()
                            Text(L.string("product.template.\(setup.template).description")).font(.callout)
                            Label(L.string("product.setup.output"), systemImage: "doc.badge.checkmark")
                                .font(MeetTypography.secondary)
                                .foregroundStyle(NavigationAppearance.supportingText)
                        }
                    }

                    // 步骤 2：验证模型连接（未连接时自动聚焦展开；连接成功后自动收起为绿勾摘要）
                    onboardingStepCard(
                        index: 2,
                        title: L.string("product.setup.model"),
                        summary: setup.provider?.chatDisplayName ?? L.string("settings.provider.test_ok"),
                        done: setup.connected,
                        expanded: activeStep == 2
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            if !setup.providers.isEmpty {
                                Picker(L.string("settings.providers"), selection: $setup.selectedProvider) {
                                    ForEach(setup.providers) { value in Text(value.chatDisplayName).tag(Optional(value.id)) }
                                }
                                HStack {
                                    Button(L.string("settings.provider.add")) { showingProvider = true }
                                    Button(L.string("common.refresh")) { setup.configurationChanged() }.disabled(setup.loadingProviders || !setup.isLoaded)
                                    if setup.provider != nil && !setup.connected {
                                        Button(L.string("product.setup.test")) { setup.testConnection() }
                                            .buttonStyle(.borderedProminent)
                                            .disabled(setup.testing || setup.loadingProviders || !setup.isLoaded)
                                    } else {
                                        Button(L.string("product.setup.test")) { setup.testConnection() }
                                            .disabled(setup.provider == nil || setup.testing || setup.loadingProviders || !setup.isLoaded)
                                    }
                                    if setup.testing || setup.loadingProviders { ProgressView().controlSize(.small) }
                                    if setup.connected { Text(L.string("settings.provider.test_ok")).foregroundStyle(.green).font(MeetTypography.secondary) }
                                }
                            } else if !setup.loadingProviders {
                                quickProviderConnectSection
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            Text(L.string("product.setup.test.help"))
                                .font(MeetTypography.secondary)
                                .foregroundStyle(NavigationAppearance.supportingText)
                        }
                    }

                    // 步骤 3：准备资料（模型就绪后自动聚焦展开）
                    onboardingStepCard(
                        index: 3,
                        title: L.string("product.setup.sources"),
                        summary: setup.template == "mail"
                            ? L.string("product.template.mail.title")
                            : (setup.useSample ? L.string("product.setup.sample") : setup.sourceNames.joined(separator: ", ")),
                        done: setup.sourcesReady,
                        expanded: activeStep == 3
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            if setup.template == "mail" {
                                Text(L.string("product.setup.mail.help")).font(.callout)
                                if setup.loadingMail { ProgressView().controlSize(.small) }
                                else if let sources = setup.mailSources, sources.enabledAccounts > 0, sources.syncedMessages > 0 {
                                    Text(L.format("product.setup.mail.ready", sources.enabledAccounts, sources.syncedMessages))
                                        .font(MeetTypography.secondary)
                                        .foregroundStyle(NavigationAppearance.supportingText)
                                } else { Text(L.string("product.setup.mail.required")).font(MeetTypography.secondary).foregroundStyle(.orange) }
                                HStack {
                                    Button(L.string("common.refresh")) { Task { await setup.refreshMailSources() } }.disabled(setup.loadingMail)
                                    Button(L.string("product.setup.mail.configure")) {
                                        Task { if await setup.saveForNavigation() { onConfigureMail?() } }
                                    }.disabled(!setup.isLoaded || setup.starting)
                                }
                            } else {
                                Toggle(L.string("product.setup.sample"), isOn: $setup.useSample)
                                if !setup.useSample {
                                    Button(L.string("chat.attach.add")) { selectFiles() }.disabled(sourcePanel != nil)
                                    ForEach(Array(setup.sourceNames.enumerated()), id: \.offset) { index, name in
                                        HStack {
                                            Text(name).font(MeetTypography.secondary)
                                                .help(setup.files.indices.contains(index) ? setup.files[index].path : name)
                                            Spacer()
                                            Button { setup.removeFile(at: index) } label: { Image(systemName: "xmark.circle") }
                                                .buttonStyle(IconActionButtonStyle(.compact))
                                                .accessibilityLabel(L.string("product.setup.sources.remove"))
                                        }
                                    }
                                    if setup.needsSourceReselection { Text(L.string("product.setup.sources.reselect")).font(MeetTypography.secondary).foregroundStyle(.orange) }
                                    else if !setup.sourcesReady { Text(L.string("product.setup.sources.required")).font(MeetTypography.secondary).foregroundStyle(.orange) }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(L.string("onboarding.privacy"))
                        Text(L.string("product.setup.approvals"))
                    }
                    .font(MeetTypography.secondary)
                    .foregroundStyle(NavigationAppearance.supportingText)
                }
            }
            .onChange(of: setup.connected) { _, connected in
                if connected && manualExpandedStep == 2 {
                    manualExpandedStep = nil
                }
            }
            if let errorText = setup.errorText { Text(errorText).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack(spacing: 12) {
                Button(L.string(setup.connected ? "onboarding.start_chat_directly" : "onboarding.skip")) {
                    onFinish(nil)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(setup.connected ? "onboarding.start_chat_directly" : "onboarding.skip")
                Spacer()
                if let blocker = onboardingBlockerText {
                    Text(blocker)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Button(L.string("product.setup.begin")) {
                    Task { if let request = await setup.request() { onFinish(request) } }
                }.buttonStyle(.borderedProminent).disabled(!setup.canStart)
            }
        }.padding(24).resizableSheet(minWidth: 620, idealWidth: 720, minHeight: 540, idealHeight: 680)
        .task { await setup.load() }
        .task(id: setup.isLoaded ? setup.template : "") {
            if setup.template == "mail" { await setup.refreshMailSources() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProviderConfigService.configurationDidChange)) { _ in
            setup.configurationChanged()
        }
        .sheet(isPresented: $showingProvider) {
            ProviderFormSheet(spaceScope: scope, provider: nil) {
                showingProvider = false
                setup.configurationChanged()
            }
        }
        .onDisappear {
            setup.cancel()
            if let panel = sourcePanel, panel.isVisible { panel.cancel(nil) }
            sourcePanel = nil
        }
    }

    private func onboardingStepCard<Content: View>(
        index: Int,
        title: String,
        summary: String,
        done: Bool,
        expanded: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let iconTint: Color = done ? .green : (expanded ? .accentColor : NavigationAppearance.supportingText)
        return VStack(alignment: .leading, spacing: expanded ? 12 : 0) {
            HStack(spacing: 8) {
                Image(systemName: done ? "checkmark.circle.fill" : (expanded ? "\(index).circle.fill" : "\(index).circle"))
                    .meetIcon(.navigation, weight: .semibold)
                    .foregroundStyle(iconTint)
                Text("\(index). \(title)")
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                if !expanded, done, !summary.isEmpty {
                    Text("· \(summary)")
                        .font(MeetTypography.secondary)
                        .foregroundStyle(NavigationAppearance.supportingText)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if !expanded {
                    Button(L.string("onboarding.step.edit")) {
                        withAccessibleAnimation(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                            manualExpandedStep = index
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            if expanded {
                content()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    expanded ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.18),
                    lineWidth: expanded ? 1.5 : 1
                )
        )
    }

    private var onboardingStepProgress: some View {
        HStack(spacing: 10) {
            stepBadge(index: 1, title: L.string("product.setup.task"), done: setup.isLoaded, active: activeStep == 1)
            Image(systemName: "chevron.right").meetIcon(.micro, weight: .regular).foregroundStyle(.secondary)
            stepBadge(index: 2, title: L.string("product.setup.model"), done: setup.connected, active: activeStep == 2)
            Image(systemName: "chevron.right").meetIcon(.micro, weight: .regular).foregroundStyle(.secondary)
            stepBadge(index: 3, title: L.string("product.setup.sources"), done: setup.sourcesReady, active: activeStep == 3)
            Spacer()
        }
    }

    private func stepBadge(index: Int, title: String, done: Bool, active: Bool) -> some View {
        let tint: Color = done ? .green : (active ? .accentColor : .secondary)
        return HStack(spacing: 5) {
            Image(systemName: done ? "checkmark.circle.fill" : (active ? "\(index).circle.fill" : "\(index).circle"))
                .foregroundStyle(tint)
            Text(title)
                .font(.caption.weight((done || active) ? .semibold : .regular))
                .foregroundStyle((done || active) ? Color.primary : Color.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(active ? 0.14 : 0.09), in: Capsule())
    }

    private var onboardingBlockerText: String? {
        guard setup.isLoaded, !setup.canStart, !setup.starting else { return nil }
        if setup.testing || setup.loadingProviders || setup.loadingMail { return nil }
        if setup.providers.isEmpty { return L.string("chat.model.missing.title") }
        if !setup.connected { return L.string("product.setup.blocker.connect") }
        if !setup.sourcesReady {
            return L.string(setup.template == "mail" ? "product.setup.mail.required" : "product.setup.sources.required")
        }
        return nil
    }

    private var quickProviderConnectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L.string("onboarding.provider.quick_title"))
                .font(.subheadline.weight(.medium))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickPresets, id: \.self) { preset in
                        let selected = quickPreset == preset
                        Button {
                            quickPreset = preset
                            quickError = nil
                            quickModelOverride = preset.defaultModel
                        } label: {
                            Text(preset.displayName)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.09))
                                )
                                .overlay(
                                    Capsule().strokeBorder(selected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                                )
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Text(quickPreset.endpoint)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 8) {
                if quickPreset.needsAPIKey {
                    SecureField(L.string("settings.provider.apikey"), text: $quickAPIKey)
                        .textFieldStyle(.roundedBorder)
                } else {
                    TextField(L.string("settings.provider.model"), text: $quickModelOverride)
                        .textFieldStyle(.roundedBorder)
                }
                Button {
                    saveQuickPreset()
                } label: {
                    if quickSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L.string("onboarding.provider.quick_connect_and_test"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(quickSaving || (quickPreset.needsAPIKey && quickAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            if let quickError {
                Text(quickError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button(L.string("onboarding.provider.manual_more")) { showingProvider = true }
                    .buttonStyle(.link)
                    .font(.caption)
                Button(L.string("common.refresh")) { setup.configurationChanged() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(setup.loadingProviders || !setup.isLoaded)
            }
        }
        .onAppear {
            if quickModelOverride.isEmpty { quickModelOverride = quickPreset.defaultModel }
        }
    }

    private func saveQuickPreset() {
        guard !quickSaving else { return }
        let preset = quickPreset
        let key = quickAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.needsAPIKey && key.isEmpty {
            quickError = L.string("settings.provider.quickaccess.needkey")
            return
        }
        quickSaving = true
        quickError = nil
        let manualModel = quickModelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let originSpace = scope.space
        Task {
            defer { quickSaving = false }
            do {
                guard let service = scope.providerService else { throw SpaceServiceError.encodingFailed }
                var resolvedModel = manualModel.isEmpty ? preset.defaultModel : manualModel
                var config = LLMProviderConfig(
                    name: preset.displayName,
                    endpoint: preset.endpoint,
                    model: resolvedModel,
                    isEnabled: true
                )
                if resolvedModel.isEmpty || preset == .kimi {
                    let models = try await CloudProvider(config: config, apiKey: key).listModels()
                    if let selected = preset.availableDefault(in: models) {
                        resolvedModel = selected
                        config.model = selected
                    }
                }
                guard !config.model.isEmpty else {
                    quickError = L.string("settings.provider.fetchmodels.empty")
                    return
                }
                try await service.save(config, apiKey: preset.needsAPIKey ? key : nil)
                guard scope.isCurrent, scope.space == originSpace else { return }
                quickAPIKey = ""
                setup.selectedProvider = config.id
                setup.configurationChangedAndTest(preferredID: config.id)
            } catch {
                guard scope.isCurrent, scope.space == originSpace else { return }
                quickError = L.actionableError(error, fallbackKey: "error.actionable.provider_connection")
            }
        }
    }

    private func selectFiles() {
        guard sourcePanel == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        sourcePanel = panel
        panel.begin { response in
            guard sourcePanel === panel else { return }
            if response == .OK { setup.selectFiles(panel.urls) }
            sourcePanel = nil
        }
    }
}
