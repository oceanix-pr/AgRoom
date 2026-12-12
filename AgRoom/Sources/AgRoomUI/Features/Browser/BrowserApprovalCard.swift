import SwiftUI
import AgRoomCore

/// Shows observed business facts; duration options come exclusively from the engine.
struct BrowserApprovalCard: View {
    let pending: PendingConfirmation
    let presentation: ToolApprovalPresentation
    let onDecision: (ConfirmationDecision) -> Void

    @State private var allowTask: Bool

    init(pending: PendingConfirmation, presentation: ToolApprovalPresentation,
         onDecision: @escaping (ConfirmationDecision) -> Void) {
        self.pending = pending
        self.presentation = presentation
        self.onDecision = onDecision
        _allowTask = State(initialValue: BrowserApprovalReason(rawValue: presentation.reasonCode)?.supportsTaskScope == true
            && pending.requirement?.availableApprovalDurations.contains(.round) == true)
    }

    private var requirement: ConfirmationRequirement {
        pending.requirement ?? .init(kind: .hard, scope: .tool)
    }

    private var supportsTaskScope: Bool {
        BrowserApprovalReason(rawValue: presentation.reasonCode)?.supportsTaskScope == true
            && requirement.availableApprovalDurations.contains(.round)
    }

    static func isHighRiskReason(_ reasonCode: String) -> Bool {
        BrowserApprovalReason(rawValue: reasonCode)?.supportsTaskScope != true
    }

    private var isHighRisk: Bool {
        Self.isHighRiskReason(presentation.reasonCode) || requirement.kind == .hard
    }

    private var cardTint: Color {
        isHighRisk ? .red : .orange
    }

    private var details: String {
        guard let action = presentation.browserAction else { return presentation.executionDetails.joined(separator: "\n") }
        var lines = [L.format("browser.approval.page", action.pageTitle),
                     L.format("browser.approval.site", action.origin ?? L.string("browser.approval.unknown_site"))]
        if let target = action.targetLabel { lines.append(L.format("browser.approval.target", target)) }
        if let destination = action.destination { lines.append(L.format("browser.approval.destination", destination)) }
        if BrowserApprovalReason(rawValue: presentation.reasonCode) == .fill { lines.append(L.format("browser.approval.fill_count", action.fields.count)) }
        lines += action.fields.map { "\($0.label): \($0.value)" }
        if action.formTruncated { lines.append(L.string("browser.approval.form_truncated")) }
        return lines.joined(separator: "\n")
    }

    private func riskBadge(icon: String, text: String, tint: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                L.string("browser.approval.title." + presentation.reasonCode),
                systemImage: isHighRisk ? "exclamationmark.shield.fill" : "globe.badge.chevron.backward"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(cardTint)

            HStack(spacing: 6) {
                riskBadge(
                    icon: "globe",
                    text: L.string("browser.approval.badge.browser"),
                    tint: cardTint
                )
                if isHighRisk {
                    riskBadge(
                        icon: "lock.shield",
                        text: L.string("chat.confirm.badge.hard"),
                        tint: .red
                    )
                }
                if let origin = presentation.browserAction?.origin, !origin.isEmpty {
                    riskBadge(
                        icon: "network",
                        text: origin,
                        tint: .secondary
                    )
                }
                Spacer(minLength: 0)
            }

            ScrollView {
                Text(details)
                    .readingBodyFont().textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 36, maxHeight: 220)
            Text(L.string("browser.approval.help." + presentation.reasonCode))
                .font(.caption).foregroundStyle(.secondary)

            if let reason = requirement.autoReviewReason {
                Text(ConfirmationCard.autoReviewReasonText(reason)).font(.caption).foregroundStyle(.secondary)
            }
            if supportsTaskScope {
                Toggle(L.string(BrowserApprovalReason(rawValue: presentation.reasonCode) == .query ? "browser.approval.allow_query"
                    : BrowserApprovalReason(rawValue: presentation.reasonCode) == .control ? "browser.approval.allow_control"
                    : "browser.approval.allow_navigation"), isOn: $allowTask)
                    .toggleStyle(.checkbox)
                Text(L.string("browser.approval.task_lifetime"))
                    .font(.caption).foregroundStyle(.secondary)
            }

            DisclosureGroup(L.string("product.confirm.details")) {
                ScrollView {
                    Text(pending.argumentsDisplay)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
            }
            HStack {
                Spacer()
                Button(L.string("chat.confirm.reject")) { onDecision(.reject) }
                    .keyboardShortcut(.cancelAction)
                // Consequential/unknown page actions intentionally have no default-return approval.
                Button(L.string(allowTask && supportsTaskScope
                    ? "browser.approval.approve_task" : "chat.confirm.approve_once")) {
                    onDecision(.init(approved: true,
                        allowRound: allowTask && supportsTaskScope, persistRule: false))
                }
                .buttonStyle(.borderedProminent)
                .tint(isHighRisk ? .red : nil)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(cardTint.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(cardTint.opacity(0.4)))
        .padding(.horizontal, 16).padding(.bottom, 6)
    }
}
