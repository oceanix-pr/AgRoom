import AgRoomCore
import AppKit
import ApplicationServices

extension ComputerAccessibility {
    func writable(_ item: AXUIElement, _ attribute: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(item, attribute as CFString, &result) == .success && result.boolValue
    }

    func controlState(_ item: AXUIElement, attributes: Attributes, actions: [String]) -> ComputerControlState {
        func finiteNumber(_ name: String) -> Double? {
            guard let number = (attributes[name] as? NSNumber)?.doubleValue, number.isFinite else { return nil }
            return number
        }
        let role = attributes.role
        let number = finiteNumber("AXValue"), low = finiteNumber("AXMinValue"), high = finiteNumber("AXMaxValue")
        let text = attributes["AXValue"] as? String
        let selected = attributes["AXSelected"] as? Bool, expanded = attributes["AXExpanded"] as? Bool
        let editable = ["AXTextField", "AXTextArea", "AXSearchField"].contains(role)
        let toggle = ["AXCheckBox", "AXRadioButton", "AXSwitch"].contains(role)
        let checked = toggle && (number == 0 || number == 1) ? number == 1 : nil
        var selectedRange: String?
        if let raw = attributes["AXSelectedTextRange"], CFGetTypeID(raw) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &range) { selectedRange = "\(range.location):\(range.length)" }
        }
        var kinds: [ComputerAction.Kind] = []
        if ["AXButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXLink", "AXPopUpButton", "AXGroup"].contains(role),
           actions.contains("AXPress") { kinds.append(.click) }
        if checked != nil, actions.contains("AXPress") { kinds.append(.setChecked) }
        if selected != nil, writable(item, "AXSelected") { kinds.append(.setSelected) }
        if expanded != nil, writable(item, "AXExpanded") { kinds.append(.setExpanded) }
        if editable, text != nil {
            if writable(item, "AXValue") { kinds.append(.setValue) }
            if selectedRange != nil, writable(item, "AXSelectedText") { kinds.append(.replaceSelection) }
        }
        if ["AXSlider", "AXScrollBar", "AXValueIndicator"].contains(role),
           number != nil, let low, let high, low < high, writable(item, "AXValue") {
            kinds.append(.setNumber)
            if role == "AXScrollBar" { kinds.append(.scroll) }
        }
        if actions.contains("AXIncrement") { kinds.append(.increment) }
        if actions.contains("AXDecrement") { kinds.append(.decrement) }
        if actions.contains("AXShowMenu") { kinds.append(.showMenu) }
        return ComputerControlState(checked: checked, selected: selected,
            expanded: expanded, number: number,
            minimum: low, maximum: high,
            value: editable ? text : nil, valueDigest: editable ? text.map { InteractionEvidence.textHash($0) } : nil,
            selectionDigest: selectedRange.map { InteractionEvidence.hash([$0]) }, backgroundActions: kinds)
    }

    func applySemantic(_ action: ComputerAction, item: AXUIElement, node: InteractionNode, run: InteractionRun) throws {
        var attributes = Attributes()
        let read: Attributes.Reader = { AXUIElementCopyMultipleAttributeValues(item, $0, [], &$1) }
        try attributes.load(Attributes.safety, using: read)
        guard !Self.secure({ attributes[$0] }), attributes.role == node.role, !attributes.passive else {
            throw ComputerDiagnostic(.elementChanged, stage: .beforeAction)
        }
        try attributes.load(Attributes.details, using: read)
        let state = controlState(item, attributes: attributes, actions: actionNames(item))
        guard state.backgroundActions.contains(action.kind), node.state == nil || node.state == state else {
            throw ComputerDiagnostic(.backgroundUnsupported, stage: .beforeAction)
        }
        if state.satisfies(action) { return }
        let attribute: String
        let payload: CFTypeRef
        switch action.kind {
        case .setValue: attribute = "AXValue"; payload = (action.text ?? "") as CFString
        case .replaceSelection: attribute = "AXSelectedText"; payload = (action.text ?? "") as CFString
        case .setSelected: attribute = "AXSelected"; payload = NSNumber(value: action.flag == true)
        case .setExpanded: attribute = "AXExpanded"; payload = NSNumber(value: action.flag == true)
        case .setNumber, .scroll:
            guard let low = state.minimum, let high = state.maximum else { throw InteractionError.invalidPlan }
            let number = action.number ?? ((state.number ?? low) + Double(action.delta ?? 0) * (high - low) / 100)
            guard number.isFinite, action.kind == .scroll || (low...high).contains(number) else {
                throw InteractionError.invalidPlan
            }
            attribute = "AXValue"; payload = NSNumber(value: min(high, max(low, number)))
        default:
            let name: String = switch action.kind {
            case .increment: "AXIncrement"
            case .decrement: "AXDecrement"
            case .showMenu: "AXShowMenu"
            default: "AXPress"
            }
            try run.checkDesktop()
            ComputerExecution.markDispatched()
            let result = AXUIElementPerformAction(item, name as CFString)
            guard result == .success else { throw Self.axFailure(result, operation: name, stage: .afterAction) }
            return
        }
        try run.checkDesktop()
        ComputerExecution.markDispatched()
        let result = AXUIElementSetAttributeValue(item, attribute as CFString, payload)
        guard result == .success else { throw Self.axFailure(result, operation: attribute, stage: .afterAction) }
    }
}
