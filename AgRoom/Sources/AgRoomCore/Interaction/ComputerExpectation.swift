import Foundation

public struct ComputerExpectation: Codable, Sendable, Equatable {
    public let identifier: String?
    public let role: String?
    public let title: String?
    public let checked: Bool?
    public let selected: Bool?
    public let expanded: Bool?

    public func validate() throws {
        func valid(_ value: String) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= InteractionLimits.label
        }
        if let identifier {
            guard valid(identifier), role.map(valid) ?? true, (title?.utf8.count ?? 0) <= InteractionLimits.label else {
                throw InteractionError.invalidPlan
            }
        } else {
            guard let role, let title, valid(role), valid(title) else { throw InteractionError.invalidPlan }
        }
    }

    public func matches(_ observation: ComputerObservation) -> Bool {
        // Select uniquely before testing state. A duplicate identifier cannot be
        // disambiguated by the expected title or by which control is checked.
        let nodes = observation.tree.nodes.filter { node in
            if let identifier { return node.identifier == identifier }
            guard let role, let title else { return false }
            return node.role == role && node.title == title
        }
        guard nodes.count == 1, let node = nodes.first else { return false }
        return (role == nil || role == node.role) && (title == nil || title == node.title)
            && (checked == nil || checked == node.state?.checked)
            && (selected == nil || selected == node.state?.selected) && (expanded == nil || expanded == node.state?.expanded)
    }
}
