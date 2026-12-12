import AgRoomCore

/// 权限模式的展示元数据：Core 只负责能力语义，标签/图标/说明由 UI 层按三语资源提供。
extension PermissionMode {
    var nameKey: String {
        switch self {
        case .readOnly: "chat.permission.readOnly"
        case .workspaceWrite: "chat.permission.workspaceWrite"
        case .dangerFullAccess: "chat.permission.fullAccess"
        }
    }

    var descriptionKey: String {
        switch self {
        case .readOnly: "chat.permission.readOnly.desc"
        case .workspaceWrite: "chat.permission.workspaceWrite.desc"
        case .dangerFullAccess: "chat.permission.fullAccess.desc"
        }
    }

    var iconName: String {
        switch self {
        case .readOnly: "eye"
        case .workspaceWrite: "folder.badge.gearshape"
        case .dangerFullAccess: "exclamationmark.shield"
        }
    }
}

extension PermissionPreset {
    var nameKey: String { "chat.permission.preset.\(rawValue)" }
    var descriptionKey: String { "\(nameKey).desc" }

    var iconName: String {
        switch self {
        case .readOnly: "eye"
        case .workspaceWrite: "folder"
        case .extendedAccess: "exclamationmark.shield"
        case .autoReview: "sparkles"
        case .custom: "slider.horizontal.3"
        }
    }
}

extension PermissionConfiguration {
    /// Capability tier represented as a selectable mode preset.
    var modePreset: PermissionPreset {
        switch mode {
        case .readOnly: .readOnly
        case .workspaceWrite: .workspaceWrite
        case .dangerFullAccess: .extendedAccess
        }
    }

    var displayIconName: String {
        if mode == .workspaceWrite && autoReviewEnabled {
            return PermissionPreset.autoReview.iconName
        }
        return modePreset.iconName
    }

    @MainActor
    var displayName: String {
        let base = L.string(modePreset.nameKey)
        if autoReviewEnabled && mode != .readOnly {
            return "\(base) · \(L.string(PermissionPreset.autoReview.nameKey))"
        }
        return base
    }

    @MainActor
    var displayDescription: String {
        if autoReviewEnabled && mode != .readOnly {
            return "\(L.string(modePreset.descriptionKey)) \(L.string(PermissionPreset.autoReview.descriptionKey))"
        }
        return L.string(modePreset.descriptionKey)
    }
}
