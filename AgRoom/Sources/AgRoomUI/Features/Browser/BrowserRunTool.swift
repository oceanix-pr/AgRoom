import AgRoomCore
import Foundation

/// JSONSerialization returns immutable JSON objects. This value is created once per
/// invocation and never exposes mutable containers or caches authorization decisions.
struct BrowserArguments: @unchecked Sendable {
    @TaskLocal static var current: BrowserArguments?
    private let json: String
    private let values: [String: Any]

    init(_ json: String) {
        self.json = json
        values = ToolArguments.parse(json)
    }

    static func parse(_ json: String) -> [String: Any] {
        if let current, current.json.utf8.elementsEqual(json.utf8) { return current.values }
        return ToolArguments.parse(json)
    }
}

/// Binds existing browser tools to the dispatcher call. Policy, review and execution
/// all see the same run-private immutable observations, including during resumption.
struct BrowserRunTool: DispatcherTool {
    let base: any DispatcherTool
    let context: ForegroundInteractions
    private var tool: BrowserToolName? { BrowserToolName(rawValue: definition.name) }
    var definition: ToolDefinition { base.definition }
    var requiresConfirmation: Bool { base.requiresConfirmation }
    var confirmationScope: ConfirmationRequirement.Scope { base.confirmationScope }
    var permissionClass: PermissionClass { base.permissionClass }
    var sideEffectClass: ToolSideEffectClass { base.sideEffectClass }
    func sideEffectClass(argumentsJSON: String) -> ToolSideEffectClass {
        switch tool {
        case .list, .screenshot: return .readOnly
        case .read where BrowserArguments.parse(argumentsJSON)["documentation_id"] == nil: return .readOnly
        default: return scoped { base.sideEffectClass(argumentsJSON: argumentsJSON) }
        }
    }
    private func scoped<T>(_ body: () throws -> T) rethrows -> T {
        try ForegroundInteractions.$current.withValue(context, operation: body)
    }
    func modelResultCharacterLimit(argumentsJSON: String) -> Int {
        base.modelResultCharacterLimit(argumentsJSON: argumentsJSON)
    }
    func validateArguments(argumentsJSON: String) throws {
        try context.run.checkDesktop()
        try scoped { try base.validateArguments(argumentsJSON: argumentsJSON) }
        if tool == .evaluate, snapshot(argumentsJSON) == nil { throw InteractionError.staleObservation }
    }
    private func snapshot(_ json: String) -> BrowserInteractionSnapshot? {
        guard let id = UUID(uuidString: ToolArguments.string(BrowserArguments.parse(json), "tab_id")) else { return nil }
        return context.browser.snapshot(tabID: id, space: context.run.owner.space)
    }
    private func crossesOrigin(_ json: String) -> Bool {
        guard tool == .open, let source = context.browser.lastOrigin else { return false }
        let url = URL(string: ToolArguments.string(BrowserArguments.parse(json), "url"))
        return url.flatMap(BrowserInteractionSnapshot.origin) != source
    }
    func requiresConfirmation(argumentsJSON: String) -> Bool {
        scoped { base.requiresConfirmation(argumentsJSON: argumentsJSON) } || crossesOrigin(argumentsJSON)
    }
    func requiresHardConfirmation(argumentsJSON: String) -> Bool {
        scoped { base.requiresHardConfirmation(argumentsJSON: argumentsJSON) } || crossesOrigin(argumentsJSON)
    }
    func hardConfirmationReason(argumentsJSON: String) -> ConfirmationRequirement.HardReason {
        scoped { base.hardConfirmationReason(argumentsJSON: argumentsJSON) }
    }
    func permissionClass(argumentsJSON: String) -> PermissionClass {
        crossesOrigin(argumentsJSON) ? .externalEffect : scoped { base.permissionClass(argumentsJSON: argumentsJSON) }
    }
    func approvalRoute(argumentsJSON: String) -> ApprovalRoute {
        scoped { base.approvalRoute(argumentsJSON: argumentsJSON) }
    }
    func autoReviewEvidence(argumentsJSON: String) -> [String: String] {
        scoped { base.autoReviewEvidence(argumentsJSON: argumentsJSON) }
    }
    func roundAuthorizationKey(argumentsJSON: String) -> String? {
        scoped { base.roundAuthorizationKey(argumentsJSON: argumentsJSON) }
    }
    func executionAuthorizationKey(argumentsJSON: String) -> String? {
        if tool == .evaluate {
            return snapshot(argumentsJSON)?.executionKey(elements: [], values: [argumentsJSON])
        }
        if tool == .open {
            return InteractionEvidence.hash([context.run.generation.uuidString, String(context.run.controlRevision), context.browser.lastOrigin ?? "", argumentsJSON])
        }
        return scoped { base.executionAuthorizationKey(argumentsJSON: argumentsJSON) }
    }
    func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation? {
        scoped { base.approvalPresentation(argumentsJSON: argumentsJSON) }
    }

    func execute(argumentsJSON: String) async throws -> String { throw InteractionError.expired }
    func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String {
        let name = definition.name, run = context.run
        let limit = tool == .fill || tool == .read ? InteractionLimits.plan : InteractionLimits.navigation
        return try await run.perform(tool: name, timeout: limit) {
            try await BrowserArguments.$current.withValue(BrowserArguments(argumentsJSON)) {
                try await executeScoped(argumentsJSON, authorizationKey: authorizationKey)
            }
        }
    }

    private func executeScoped(_ argumentsJSON: String, authorizationKey: String?) async throws -> String {
        let run = context.run
        guard await context.isCurrent() else { throw InteractionError.expired }
        try validateArguments(argumentsJSON: argumentsJSON)
        if let expected = executionAuthorizationKey(argumentsJSON: argumentsJSON), expected != authorizationKey {
            throw InteractionError.changedTarget
        }
        let fields = BrowserArguments.parse(argumentsJSON)["fields"] as? [Any]
        try run.consume(fields?.count ?? 1)
        let result = try await ForegroundInteractions.$current.withValue(context) {
            // These two execution identities belong to this wrapper. The underlying
            // navigation and script tools have no reusable authorization key.
            if tool == .open || tool == .evaluate {
                try run.check()
                return try await base.execute(argumentsJSON: argumentsJSON)
            }
            return try await base.execute(argumentsJSON: argumentsJSON, authorizationKey: authorizationKey)
        }
        try run.check()
        return InteractionEvidence.boundary + result
    }
}
