import Foundation

/// Bounded, non-sensitive control facts. Capabilities are observations, never authorization.
public struct ComputerControlState: Codable, Sendable, Equatable {
    public var checked: Bool?
    public var selected: Bool?
    public var expanded: Bool?
    public var number: Double?
    public var minimum: Double?
    public var maximum: Double?
    public var value: String?
    public var valueDigest: String?
    public var selectionDigest: String?
    public var backgroundActions: [ComputerAction.Kind]
    public init(checked: Bool? = nil, selected: Bool? = nil, expanded: Bool? = nil,
                number: Double? = nil, minimum: Double? = nil, maximum: Double? = nil,
                value: String? = nil, valueDigest: String? = nil, selectionDigest: String? = nil,
                backgroundActions: [ComputerAction.Kind] = []) {
        self.checked = checked; self.selected = selected; self.expanded = expanded
        self.number = number; self.minimum = minimum; self.maximum = maximum
        self.value = value.map { String($0.prefix(InteractionLimits.label)) }
        self.valueDigest = valueDigest; self.selectionDigest = selectionDigest
        self.backgroundActions = backgroundActions
    }

    public func satisfies(_ action: ComputerAction) -> Bool {
        switch action.kind {
        case .setChecked: checked == action.flag
        case .setSelected: selected == action.flag
        case .setExpanded: expanded == action.flag
        case .setNumber: number == action.number
        case .setValue: action.text.map { valueDigest == InteractionEvidence.textHash($0) } ?? false
        default: false
        }
    }
}
