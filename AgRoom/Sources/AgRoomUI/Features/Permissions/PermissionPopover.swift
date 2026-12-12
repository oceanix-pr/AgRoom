import SwiftUI
import AgRoomCore

/// One preset selector shared by the composer, session page and defaults.
/// The host owns persistence; this view only submits a confirmed catalog entry
/// or an orthogonal capability-mode + auto-review pair.
struct PermissionControl: View {
    private struct PendingConfirmation: Equatable {
        let acknowledgementPreset: PermissionPreset
        let targetConfiguration: PermissionConfiguration
        let fallbackPreset: PermissionPreset?
    }

    let configuration: PermissionConfiguration
    var isReviewing = false
    var isSaving = false
    var canSwitch = true
    var options: [PermissionPreset] = PermissionPreset.sessionOptions
    let onSelectPreset: @MainActor (PermissionPreset) -> Void
    var onSelectConfiguration: (@MainActor (PermissionConfiguration) -> Void)?
    var onOpenPermissions: (@MainActor () -> Void)?
    var dataPolicy: TaskDataPolicy?
    var hasConversationHistory = false
    var onSelectDataPolicy: (@MainActor (TaskDataPolicy) -> Void)?
    var allowsHostExecution: Bool?
    var onSelectHostExecution: (@MainActor (Bool) -> Void)?
    var isRemoteModelSelected: Bool = false

    @State private var showingPopover = false
    @State private var pendingConfirmation: PendingConfirmation?
    @State private var pendingDataPolicy: TaskDataPolicy?

    private var locked: Bool { !canSwitch || isSaving }
    private var supportsAutoReview: Bool { options.contains(.autoReview) }

    private var helpText: String {
        if isSaving {
            return L.string("chat.permission.preset.saving")
        }
        if !canSwitch {
            return L.string("chat.permission.locked")
        }
        return configuration.displayDescription
    }

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            buttonLabel
        }
        .buttonStyle(ToolbarActionButtonStyle())
        .fixedSize()
        .disabled(locked)
        .help(helpText)
        .accessibilityLabel(L.format("chat.permission.a11y", configuration.displayName))
        .popover(isPresented: $showingPopover, arrowEdge: .top) {
            popoverContent
        }
        .alert(L.string("permissions.data.expand.title"), isPresented: Binding(
            get: { pendingDataPolicy != nil },
            set: { if !$0 { pendingDataPolicy = nil } }
        ), presenting: pendingDataPolicy) { policy in
            Button(L.string("permissions.data.expand.confirm")) {
                if !locked { onSelectDataPolicy?(policy) }
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { policy in
            Text(L.string(policy == .configuredServices ? "permissions.data.expand.services" : "permissions.data.expand.model"))
        }
        .sheet(isPresented: Binding(
            get: { pendingConfirmation != nil },
            set: { if !$0 { pendingConfirmation = nil } }
        )) {
            confirmationSheet
        }
        .onChange(of: locked) { _, value in
            if value { showingPopover = false; pendingConfirmation = nil }
        }
        .onChange(of: configuration) { _, _ in
            showingPopover = false
            pendingConfirmation = nil
        }
    }

    @ViewBuilder
    private var buttonLabel: some View {
        HStack(spacing: 5) {
            if isSaving || isReviewing {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: configuration.displayIconName)
            }
            Text(configuration.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
            if let dataPolicy, dataPolicy != .configuredServices {
                HStack(spacing: 3) {
                    if dataPolicy == .localOnly {
                        Image(systemName: "network.slash")
                            .meetIcon(.micro, weight: .regular)
                    }
                    Text(L.string("permissions.data." + dataPolicy.rawValue))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.12), in: Capsule())
                .accessibilityLabel(L.string("permissions.data." + dataPolicy.rawValue))
            }
            Image(systemName: "chevron.down")
                .meetIcon(.micro, weight: .semibold)
        }
    }

    private var popoverContent: some View {
        let autoReviewHandler: (@MainActor (Bool) -> Void)?
        if supportsAutoReview {
            autoReviewHandler = { toggleAutoReview($0) }
        } else {
            autoReviewHandler = nil
        }
        let openPermissionsHandler: (@MainActor () -> Void)?
        if let onOpenPermissions {
            openPermissionsHandler = {
                showingPopover = false
                onOpenPermissions()
            }
        } else {
            openPermissionsHandler = nil
        }
        let dataPolicyHandler: (@MainActor (TaskDataPolicy) -> Void)?
        if let onSelectDataPolicy {
            dataPolicyHandler = { policy in
                showingPopover = false
                if hasConversationHistory, dataPolicy?.constraints.isStrictSuperset(of: policy.constraints) == true {
                    pendingDataPolicy = policy
                } else {
                    onSelectDataPolicy(policy)
                }
            }
        } else {
            dataPolicyHandler = nil
        }
        return PermissionPopover(
            configuration: configuration,
            options: options,
            onSelectMode: { chooseMode($0) },
            onToggleAutoReview: autoReviewHandler,
            onOpenPermissions: openPermissionsHandler,
            dataPolicy: dataPolicy,
            onSelectDataPolicy: dataPolicyHandler,
            allowsHostExecution: configuration.mode == .dangerFullAccess ? allowsHostExecution : nil,
            onSelectHostExecution: onSelectHostExecution,
            isRemoteModelSelected: isRemoteModelSelected
        )
    }

    @ViewBuilder
    private var confirmationSheet: some View {
        if let pending = pendingConfirmation {
            PermissionPresetConfirmation(preset: pending.acknowledgementPreset, disabled: locked) {
                guard !locked, options.contains(pending.acknowledgementPreset) else { return }
                self.pendingConfirmation = nil
                commit(pending.targetConfiguration, fallbackPreset: pending.fallbackPreset)
            } onCancel: {
                self.pendingConfirmation = nil
            }
        }
    }

    private func chooseMode(_ candidate: PermissionPreset) {
        guard !locked,
              options.contains(candidate),
              let base = candidate.configuration,
              candidate != configuration.modePreset else { return }
        let keepAutoReview = supportsAutoReview && onSelectConfiguration != nil
            && base.mode != .readOnly && configuration.autoReviewEnabled
        let target = PermissionConfiguration(mode: base.mode, autoReviewEnabled: keepAutoReview)
        showingPopover = false
        if candidate.requiresAcknowledgement {
            pendingConfirmation = PendingConfirmation(
                acknowledgementPreset: candidate,
                targetConfiguration: target,
                fallbackPreset: candidate
            )
        } else {
            commit(target, fallbackPreset: candidate)
        }
    }

    private func toggleAutoReview(_ enabled: Bool) {
        guard !locked,
              supportsAutoReview,
              configuration.mode != .readOnly,
              enabled != configuration.autoReviewEnabled else { return }
        let target = PermissionConfiguration(mode: configuration.mode, autoReviewEnabled: enabled)
        let fallbackPreset: PermissionPreset? = {
            if enabled { return configuration.mode == .workspaceWrite ? .autoReview : nil }
            return configuration.modePreset
        }()
        showingPopover = false
        if enabled {
            pendingConfirmation = PendingConfirmation(
                acknowledgementPreset: .autoReview,
                targetConfiguration: target,
                fallbackPreset: fallbackPreset
            )
        } else {
            commit(target, fallbackPreset: fallbackPreset)
        }
    }

    private func commit(_ target: PermissionConfiguration, fallbackPreset: PermissionPreset?) {
        if let onSelectConfiguration {
            onSelectConfiguration(target)
        } else if let fallbackPreset {
            onSelectPreset(fallbackPreset)
        }
    }
}

/// A compact catalog separating capability tiers from the session auto-review
/// toggle, so extended access and auto-review can be combined orthogonally.
struct PermissionPopover: View {
    let configuration: PermissionConfiguration
    var options: [PermissionPreset] = PermissionPreset.sessionOptions
    let onSelectMode: @MainActor (PermissionPreset) -> Void
    var onToggleAutoReview: (@MainActor (Bool) -> Void)?
    var onOpenPermissions: (@MainActor () -> Void)?
    var dataPolicy: TaskDataPolicy?
    var onSelectDataPolicy: (@MainActor (TaskDataPolicy) -> Void)?
    var allowsHostExecution: Bool?
    var onSelectHostExecution: (@MainActor (Bool) -> Void)?
    var isRemoteModelSelected: Bool = false

    init(
        configuration: PermissionConfiguration,
        options: [PermissionPreset] = PermissionPreset.sessionOptions,
        onSelectMode: @escaping @MainActor (PermissionPreset) -> Void,
        onToggleAutoReview: (@MainActor (Bool) -> Void)? = nil,
        onOpenPermissions: (@MainActor () -> Void)? = nil,
        dataPolicy: TaskDataPolicy? = nil,
        onSelectDataPolicy: (@MainActor (TaskDataPolicy) -> Void)? = nil,
        allowsHostExecution: Bool? = nil,
        onSelectHostExecution: (@MainActor (Bool) -> Void)? = nil,
        isRemoteModelSelected: Bool = false
    ) {
        self.configuration = configuration
        self.options = options
        self.onSelectMode = onSelectMode
        self.onToggleAutoReview = onToggleAutoReview
        self.onOpenPermissions = onOpenPermissions
        self.dataPolicy = dataPolicy
        self.onSelectDataPolicy = onSelectDataPolicy
        self.allowsHostExecution = allowsHostExecution
        self.onSelectHostExecution = onSelectHostExecution
        self.isRemoteModelSelected = isRemoteModelSelected
    }

    /// Backward-compatible initializer used by snapshot tests and preset-only callers.
    init(
        selected: PermissionPreset,
        options: [PermissionPreset] = PermissionPreset.sessionOptions,
        onSelect: @escaping @MainActor (PermissionPreset) -> Void,
        onOpenPermissions: (@MainActor () -> Void)? = nil,
        dataPolicy: TaskDataPolicy? = nil,
        onSelectDataPolicy: (@MainActor (TaskDataPolicy) -> Void)? = nil,
        allowsHostExecution: Bool? = nil,
        onSelectHostExecution: (@MainActor (Bool) -> Void)? = nil,
        isRemoteModelSelected: Bool = false
    ) {
        let config = selected.configuration ?? PermissionConfiguration(mode: .workspaceWrite, autoReviewEnabled: false)
        let toggleAutoReview: (@MainActor (Bool) -> Void)?
        if options.contains(.autoReview) {
            toggleAutoReview = { enabled in
                onSelect(enabled ? .autoReview : .workspaceWrite)
            }
        } else {
            toggleAutoReview = nil
        }
        self.init(
            configuration: config,
            options: options,
            onSelectMode: onSelect,
            onToggleAutoReview: toggleAutoReview,
            onOpenPermissions: onOpenPermissions,
            dataPolicy: dataPolicy,
            onSelectDataPolicy: onSelectDataPolicy,
            allowsHostExecution: allowsHostExecution,
            onSelectHostExecution: onSelectHostExecution,
            isRemoteModelSelected: isRemoteModelSelected
        )
    }

    static func dataPolicyIcon(_ policy: TaskDataPolicy) -> String {
        switch policy {
        case .configuredServices: return "globe"
        case .modelOnly: return "cpu"
        case .localOnly: return "network.slash"
        }
    }

    static func dataPolicyDescriptionKey(_ policy: TaskDataPolicy) -> String {
        switch policy {
        case .configuredServices: return "permissions.data.configuredServices.desc"
        case .modelOnly: return "permissions.data.configuredModelOnly.desc"
        case .localOnly: return "permissions.data.localOnly.desc"
        }
    }

    private var modeOptions: [PermissionPreset] {
        options.filter { $0 != .autoReview && $0 != .custom }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let dataPolicy {
                HStack(spacing: 6) {
                    Image(systemName: configuration.displayIconName)
                        .meetIcon(.micro, weight: .regular)
                        .foregroundStyle(Color.accentColor)
                    Text(L.format(
                        "permissions.effective.summary",
                        configuration.displayName,
                        L.string("permissions.data." + dataPolicy.rawValue)
                    ))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                .padding(.horizontal, 6)
                .padding(.top, 2)
                .padding(.bottom, 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(L.string("chat.permission.preset.section_numbered"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                Text(L.string("chat.permission.preset.section_desc"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            ForEach(modeOptions, id: \.self) { candidate in
                let isSelected = candidate == configuration.modePreset
                Button { onSelectMode(candidate) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: candidate.iconName)
                            .frame(width: 18)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.string(candidate.nameKey))
                                .font(MeetTypography.control.weight(isSelected ? .medium : .regular))
                            Text(L.string(candidate.descriptionKey))
                                .font(MeetTypography.secondary)
                                .foregroundStyle(NavigationAppearance.supportingText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .meetIcon(.inline, weight: .semibold)
                                .foregroundStyle(Color.accentColor)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .buttonStyle(PopoverOptionRowStyle(isSelected: isSelected))
                .help(L.string(candidate.descriptionKey))
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }

            if options.contains(.autoReview), let onToggleAutoReview {
                let canUseAutoReview = configuration.mode != .readOnly
                let isAutoReviewOn = canUseAutoReview && configuration.autoReviewEnabled
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: PermissionPreset.autoReview.iconName)
                        .frame(width: 18)
                        .padding(.top, 2)
                        .foregroundStyle(isAutoReviewOn ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(L.string(PermissionPreset.autoReview.nameKey))
                                .font(MeetTypography.control.weight(isAutoReviewOn ? .medium : .regular))
                            Text(L.string("chat.permission.preset.experimental"))
                                .font(MeetTypography.caption)
                                .foregroundStyle(NavigationAppearance.supportingText)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }
                        Text(L.string(canUseAutoReview
                            ? PermissionPreset.autoReview.descriptionKey
                            : "chat.permission.autoReviewDisabled"))
                            .font(MeetTypography.secondary)
                            .foregroundStyle(NavigationAppearance.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle(
                        L.string(PermissionPreset.autoReview.nameKey),
                        isOn: Binding(
                            get: { isAutoReviewOn },
                            set: { onToggleAutoReview($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!canUseAutoReview)
                    .padding(.top, 2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isAutoReviewOn ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(
                            isAutoReviewOn ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.08),
                            lineWidth: 1
                        )
                )
                .opacity(canUseAutoReview ? 1 : 0.6)
                .padding(.top, 4)
                .help(L.string(canUseAutoReview
                    ? PermissionPreset.autoReview.descriptionKey
                    : "chat.permission.autoReviewDisabled"))
            }

            if let dataPolicy, let onSelectDataPolicy {
                Divider().padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L.string("permissions.data.section_numbered"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                    Text(L.string("permissions.data.section_hint"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 2)
                    ForEach(TaskDataPolicy.allCases, id: \.self) { policy in
                        let isSelected = dataPolicy == policy
                        Button {
                            if !isSelected { onSelectDataPolicy(policy) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: Self.dataPolicyIcon(policy))
                                    .frame(width: 18)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L.string("permissions.data." + policy.rawValue))
                                        .font(MeetTypography.control.weight(isSelected ? .medium : .regular))
                                    Text(L.string(Self.dataPolicyDescriptionKey(policy)))
                                        .font(MeetTypography.secondary)
                                        .foregroundStyle(NavigationAppearance.supportingText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .meetIcon(.inline, weight: .semibold)
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.top, 2)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(PopoverOptionRowStyle(isSelected: isSelected))
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                    if dataPolicy == .localOnly && isRemoteModelSelected {
                        Label(L.string("permissions.data.local_remote_conflict"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.top, 4)
                    }
                }
            }

            if let allowsHostExecution, let onSelectHostExecution {
                let hostEligible = dataPolicy == .configuredServices
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(L.string("permissions.host.requests"), isOn: Binding(get: { hostEligible && allowsHostExecution }, set: { onSelectHostExecution($0) }))
                        .disabled(!hostEligible)
                    if !hostEligible {
                        Text(L.string("permissions.host.requires_services"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
            }

            if let onOpenPermissions {
                Divider().padding(.vertical, 4)
                Button(action: onOpenPermissions) {
                    HStack {
                        Text(L.string("chat.permission.popover.open"))
                        Spacer()
                        Image(systemName: "arrow.up.right")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .frame(width: 310)
    }
}

/// Both Auto and extended access require an explicit acknowledgement on every
/// switch, including from settings. Cancel and Return never grant permission.
struct PermissionPresetConfirmation: View {
    let preset: PermissionPreset
    var disabled = false
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @State private var acknowledged = false

    private var key: String {
        preset == .autoReview ? "chat.permission.preset.auto.confirm" : "chat.permission.preset.extended.confirm"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: preset.iconName)
                .meetIcon(.prominent)
                .foregroundColor(.orange)
            Text(L.string("\(key).title"))
                .font(.title3.weight(.semibold))
            Text(L.string("\(key).message"))
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(L.string("\(key).acknowledge"), isOn: $acknowledged)
                .toggleStyle(.checkbox)
                .font(.callout)
            HStack {
                Spacer()
                Button(L.string("common.cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(L.string("\(key).enable")) {
                    guard acknowledged, !disabled else { return }
                    onConfirm()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(!acknowledged || disabled)
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}
