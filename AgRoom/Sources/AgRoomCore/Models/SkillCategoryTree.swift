import Foundation
import GRDB

// MARK: - Errors

public enum SkillCategoryError: String, Error, LocalizedError, Sendable {
    case emptyName
    case invalidName
    case duplicateName
    case categoryMissing
    case cycle
    case maxDepthExceeded
    case invalidSkill
    case capacity
    case changed

    public var localizationKey: String {
        "skills.category.error.\(rawValue)"
    }

    public var errorDescription: String? {
        switch self {
        case .emptyName: "Enter a category name before saving."
        case .invalidName: "Category names cannot contain control characters or exceed 80 bytes."
        case .duplicateName: "A category with this name already exists at the same level."
        case .categoryMissing: "The category no longer exists. Refresh and try again."
        case .cycle: "A category cannot be moved into itself or one of its subcategories."
        case .maxDepthExceeded: "Categories can be nested up to \(SkillCategoryTree.maxDepth) levels deep."
        case .invalidSkill: "The selected skill name is invalid."
        case .capacity: "The skill category limit has been reached."
        case .changed: "Categories were updated elsewhere. Refresh and try again."
        }
    }
}

// MARK: - Category Model

public typealias SkillCategory = LogicalCategory

// MARK: - Tree Row Projection

public enum SkillTreeRowID: Hashable, Sendable {
    case category(UUID)
    case uncategorized
    case skill(String)
}

public enum SkillTreeRowKind: Equatable, Sendable {
    case category(SkillCategory, skillCount: Int, isExpanded: Bool, hasChildren: Bool)
    case uncategorized(skillCount: Int, isExpanded: Bool)
    case skill(Skill)
}

public struct SkillTreeRow: Identifiable, Equatable, Sendable {
    public let id: SkillTreeRowID
    public let depth: Int
    public let kind: SkillTreeRowKind

    public init(id: SkillTreeRowID, depth: Int, kind: SkillTreeRowKind) {
        self.id = id
        self.depth = depth
        self.kind = kind
    }
}

// MARK: - Presentation Preference

public enum SkillListViewMode: String, Codable, Equatable, Sendable, CaseIterable {
    case tree
    case flat
}

public struct SkillListPresentation: Codable, Equatable, Sendable {
    public static let preferenceKey = "skills.list.presentation"
    public static let maxPayloadBytes = 4 * 1024

    public var viewMode: SkillListViewMode

    public init(viewMode: SkillListViewMode = .tree) {
        self.viewMode = viewMode
    }

    public func validate() throws {
        // Enum decoding already guarantees a valid viewMode.
    }
}

// MARK: - Category Tree

/// 空间内技能逻辑分类树：不改动磁盘上的 `<space>/skills/<slug>/` 扁平目录结构，
/// 仅维护分组层级与 `skill.name → category.id` 的映射。
public struct SkillCategoryTree: Codable, Equatable, Sendable {
    public static let preferenceKey = "skills.categories"
    public static let maxDepth = 5
    public static let maxCategories = 200
    public static let maxAssignments = 5_000
    public static let maxNameUTF8Bytes = 80
    public static let maxPayloadBytes = 1 * 1024 * 1024

    public var categories: [SkillCategory]
    public var assignments: [String: UUID]

    public init(categories: [SkillCategory] = [], assignments: [String: UUID] = [:]) {
        self.categories = categories
        self.assignments = assignments
    }

    // MARK: Validation

    public func validate() throws {
        guard categories.count <= Self.maxCategories,
              assignments.count <= Self.maxAssignments else {
            throw SkillCategoryError.capacity
        }
        var byID: [UUID: SkillCategory] = [:]
        byID.reserveCapacity(categories.count)
        for category in categories {
            guard byID.updateValue(category, forKey: category.id) == nil else {
                throw SkillCategoryError.invalidName
            }
            _ = try Self.normalizedName(category.name)
        }
        var siblingKeys = Set<String>()
        for category in categories {
            if let parentId = category.parentId, byID[parentId] == nil {
                throw SkillCategoryError.categoryMissing
            }
            let key = Self.siblingNameKey(parentId: category.parentId, name: category.name)
            guard siblingKeys.insert(key).inserted else {
                throw SkillCategoryError.duplicateName
            }
        }
        for category in categories {
            var visited: Set<UUID> = [category.id]
            var cursor = category.parentId
            var level = 1
            while let parent = cursor {
                guard visited.insert(parent).inserted else {
                    throw SkillCategoryError.cycle
                }
                level += 1
                guard level <= Self.maxDepth else {
                    throw SkillCategoryError.maxDepthExceeded
                }
                cursor = byID[parent]?.parentId
            }
        }
        for (skillName, categoryID) in assignments {
            guard Skill.isValidName(skillName) else {
                throw SkillCategoryError.invalidSkill
            }
            guard byID[categoryID] != nil else {
                throw SkillCategoryError.categoryMissing
            }
        }
    }

    // MARK: Queries

    public func categoriesByID() -> [UUID: SkillCategory] {
        Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
    }

    public func children(of parentId: UUID?) -> [SkillCategory] {
        categories
            .filter { $0.parentId == parentId }
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    /// 1-based depth (root category = 1; missing = 0). Cycle-safe.
    public func depth(of categoryID: UUID) -> Int {
        let byID = categoriesByID()
        guard byID[categoryID] != nil else { return 0 }
        var visited: Set<UUID> = [categoryID]
        var cursor = byID[categoryID]?.parentId
        var level = 1
        while let parent = cursor, byID[parent] != nil, visited.insert(parent).inserted {
            level += 1
            cursor = byID[parent]?.parentId
        }
        return level
    }

    /// Height of the subtree rooted at `categoryID` (leaf = 1). Cycle-safe.
    public func subtreeHeight(of categoryID: UUID) -> Int {
        let byID = categoriesByID()
        guard byID[categoryID] != nil else { return 0 }
        let grouped = Dictionary(grouping: categories, by: \.parentId)
        func height(_ id: UUID, visited: Set<UUID>) -> Int {
            let kids = grouped[id] ?? []
            var maxChild = 0
            for child in kids where !visited.contains(child.id) {
                var next = visited
                next.insert(child.id)
                maxChild = max(maxChild, height(child.id, visited: next))
            }
            return 1 + maxChild
        }
        return height(categoryID, visited: [categoryID])
    }

    /// Ancestor chain from root to `categoryID` (inclusive).
    public func ancestors(of categoryID: UUID) -> [SkillCategory] {
        let byID = categoriesByID()
        var path: [SkillCategory] = []
        var visited = Set<UUID>()
        var cursor: UUID? = categoryID
        while let id = cursor, let category = byID[id], visited.insert(id).inserted {
            path.append(category)
            cursor = category.parentId
        }
        return path.reversed()
    }

    /// Set of `categoryID` and all of its descendants.
    public func descendantIDs(of categoryID: UUID) -> Set<UUID> {
        let byID = categoriesByID()
        guard byID[categoryID] != nil else { return [] }
        let grouped = Dictionary(grouping: categories, by: \.parentId)
        var result: Set<UUID> = [categoryID]
        var frontier = [categoryID]
        while let current = frontier.popLast() {
            for child in grouped[current] ?? [] where result.insert(child.id).inserted {
                frontier.append(child.id)
            }
        }
        return result
    }

    public func breadcrumb(of categoryID: UUID, separator: String = " / ") -> String {
        ancestors(of: categoryID).map(\.name).joined(separator: separator)
    }

    /// All categories in depth-first tree order with 0-based depth for menus/pickers.
    public func orderedEntries() -> [(category: SkillCategory, depth: Int)] {
        var result: [(SkillCategory, Int)] = []
        var visited = Set<UUID>()
        func visit(parentId: UUID?, depth: Int) {
            for child in children(of: parentId) where visited.insert(child.id).inserted {
                result.append((child, depth))
                visit(parentId: child.id, depth: depth + 1)
            }
        }
        visit(parentId: nil, depth: 0)
        return result
    }

    public func categoryID(for skillName: String) -> UUID? {
        guard let id = assignments[skillName],
              categories.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    public func skillCount(in categoryID: UUID, skills: [Skill], recursive: Bool = true) -> Int {
        let targets: Set<UUID> = recursive ? descendantIDs(of: categoryID) : [categoryID]
        return skills.reduce(into: 0) { count, skill in
            if let assigned = assignments[skill.name], targets.contains(assigned) {
                count += 1
            }
        }
    }

    /// Builds visible rows for the skill tree list.
    /// - When no categories exist, returns flat skill rows at depth 0.
    /// - When `searchQuery` is non-empty, matching branches auto-expand without mutating `collapsedCategories`.
    public func visibleRows(
        skills: [Skill],
        collapsedCategories: Set<UUID>,
        isUncategorizedCollapsed: Bool,
        searchQuery: String,
        sort: (Skill, Skill) -> Bool
    ) -> [SkillTreeRow] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty
        let byID = categoriesByID()

        func skillMatchesText(_ skill: Skill) -> Bool {
            skill.name.localizedCaseInsensitiveContains(query)
                || skill.alias.localizedCaseInsensitiveContains(query)
                || skill.description.localizedCaseInsensitiveContains(query)
        }

        if categories.isEmpty {
            let matching = isSearching ? skills.filter(skillMatchesText) : skills
            return matching.sorted(by: sort).map {
                SkillTreeRow(id: .skill($0.name), depth: 0, kind: .skill($0))
            }
        }

        // Partition skills into valid categories and uncategorized.
        var directSkills: [UUID: [Skill]] = [:]
        var uncategorized: [Skill] = []
        for skill in skills {
            if let assigned = assignments[skill.name], byID[assigned] != nil {
                directSkills[assigned, default: []].append(skill)
            } else {
                uncategorized.append(skill)
            }
        }
        for key in directSkills.keys {
            directSkills[key]?.sort(by: sort)
        }
        uncategorized.sort(by: sort)

        var rows: [SkillTreeRow] = []
        var visited = Set<UUID>()

        if !isSearching {
            func appendCategory(_ category: SkillCategory, depth: Int) {
                guard visited.insert(category.id).inserted else { return }
                let childCategories = children(of: category.id)
                let ownSkills = directSkills[category.id] ?? []
                let totalCount = skillCount(in: category.id, skills: skills, recursive: true)
                let isExpanded = !collapsedCategories.contains(category.id)
                let hasChildren = !childCategories.isEmpty || !ownSkills.isEmpty
                rows.append(SkillTreeRow(
                    id: .category(category.id),
                    depth: depth,
                    kind: .category(category, skillCount: totalCount, isExpanded: isExpanded, hasChildren: hasChildren)
                ))
                guard isExpanded else { return }
                for child in childCategories {
                    appendCategory(child, depth: depth + 1)
                }
                for skill in ownSkills {
                    rows.append(SkillTreeRow(id: .skill(skill.name), depth: depth + 1, kind: .skill(skill)))
                }
            }

            for root in children(of: nil) {
                appendCategory(root, depth: 0)
            }

            let uncategorizedExpanded = !isUncategorizedCollapsed
            rows.append(SkillTreeRow(
                id: .uncategorized,
                depth: 0,
                kind: .uncategorized(skillCount: uncategorized.count, isExpanded: uncategorizedExpanded)
            ))
            if uncategorizedExpanded {
                for skill in uncategorized {
                    rows.append(SkillTreeRow(id: .skill(skill.name), depth: 1, kind: .skill(skill)))
                }
            }
            return rows
        }

        // Searching: include any category whose own name matches OR that contains a matching descendant/skill.
        // If a category name matches, all skills inside that category are included so users can search by category.
        func collectSearchBranch(_ category: SkillCategory, depth: Int, ancestorMatched: Bool) -> (rows: [SkillTreeRow], matchedSkillCount: Int)? {
            guard visited.insert(category.id).inserted else { return nil }
            let selfMatched = ancestorMatched || category.name.localizedCaseInsensitiveContains(query)
            var childRows: [SkillTreeRow] = []
            var matchedCount = 0
            for child in children(of: category.id) {
                if let sub = collectSearchBranch(child, depth: depth + 1, ancestorMatched: selfMatched) {
                    childRows.append(contentsOf: sub.rows)
                    matchedCount += sub.matchedSkillCount
                }
            }
            let ownSkills = (directSkills[category.id] ?? []).filter { selfMatched || skillMatchesText($0) }
            matchedCount += ownSkills.count
            guard selfMatched || !childRows.isEmpty || !ownSkills.isEmpty else { return nil }
            let header = SkillTreeRow(
                id: .category(category.id),
                depth: depth,
                kind: .category(category, skillCount: matchedCount, isExpanded: true, hasChildren: !childRows.isEmpty || !ownSkills.isEmpty)
            )
            var branch: [SkillTreeRow] = [header]
            branch.append(contentsOf: childRows)
            for skill in ownSkills {
                branch.append(SkillTreeRow(id: .skill(skill.name), depth: depth + 1, kind: .skill(skill)))
            }
            return (branch, matchedCount)
        }

        for root in children(of: nil) {
            if let branch = collectSearchBranch(root, depth: 0, ancestorMatched: false) {
                rows.append(contentsOf: branch.rows)
            }
        }

        let matchingUncategorized = uncategorized.filter(skillMatchesText)
        if !matchingUncategorized.isEmpty {
            rows.append(SkillTreeRow(
                id: .uncategorized,
                depth: 0,
                kind: .uncategorized(skillCount: matchingUncategorized.count, isExpanded: true)
            ))
            for skill in matchingUncategorized {
                rows.append(SkillTreeRow(id: .skill(skill.name), depth: 1, kind: .skill(skill)))
            }
        }

        return rows
    }

    // MARK: Mutations

    @discardableResult
    public mutating func createCategory(name: String, parentId: UUID? = nil) throws -> SkillCategory {
        guard categories.count < Self.maxCategories else { throw SkillCategoryError.capacity }
        let cleanName = try Self.normalizedName(name)
        if let parentId {
            guard categories.contains(where: { $0.id == parentId }) else {
                throw SkillCategoryError.categoryMissing
            }
            guard depth(of: parentId) < Self.maxDepth else {
                throw SkillCategoryError.maxDepthExceeded
            }
        }
        try ensureUniqueSiblingName(cleanName, parentId: parentId, excluding: nil)
        let nextOrder = (children(of: parentId).map(\.sortOrder).max() ?? -1) + 1
        let category = SkillCategory(id: UUID(), name: cleanName, parentId: parentId, sortOrder: nextOrder)
        categories.append(category)
        normalizeSiblingOrder(parentId: parentId)
        return category
    }

    public mutating func renameCategory(id: UUID, name: String) throws {
        guard let index = categories.firstIndex(where: { $0.id == id }) else {
            throw SkillCategoryError.categoryMissing
        }
        let cleanName = try Self.normalizedName(name)
        try ensureUniqueSiblingName(cleanName, parentId: categories[index].parentId, excluding: id)
        categories[index].name = cleanName
    }

    public mutating func moveCategory(id: UUID, toParent newParentId: UUID?) throws {
        guard let index = categories.firstIndex(where: { $0.id == id }) else {
            throw SkillCategoryError.categoryMissing
        }
        let oldParentId = categories[index].parentId
        if oldParentId == newParentId { return }
        if let newParentId {
            guard categories.contains(where: { $0.id == newParentId }) else {
                throw SkillCategoryError.categoryMissing
            }
            guard !descendantIDs(of: id).contains(newParentId) else {
                throw SkillCategoryError.cycle
            }
            guard depth(of: newParentId) + subtreeHeight(of: id) <= Self.maxDepth else {
                throw SkillCategoryError.maxDepthExceeded
            }
        }
        try ensureUniqueSiblingName(categories[index].name, parentId: newParentId, excluding: id)
        let nextOrder = (children(of: newParentId).map(\.sortOrder).max() ?? -1) + 1
        categories[index].parentId = newParentId
        categories[index].sortOrder = nextOrder
        normalizeSiblingOrder(parentId: oldParentId)
        normalizeSiblingOrder(parentId: newParentId)
    }

    public mutating func reorderCategory(id: UUID, earlier: Bool) throws {
        guard let current = categories.first(where: { $0.id == id }) else {
            throw SkillCategoryError.categoryMissing
        }
        var siblings = children(of: current.parentId)
        guard let position = siblings.firstIndex(where: { $0.id == id }) else { return }
        let target = earlier ? position - 1 : position + 1
        guard siblings.indices.contains(target) else { return }
        siblings.swapAt(position, target)
        for (order, sibling) in siblings.enumerated() {
            if let idx = categories.firstIndex(where: { $0.id == sibling.id }) {
                categories[idx].sortOrder = order
            }
        }
    }

    /// Deletes a category and its subcategories without deleting any skill packages.
    /// Skills assigned to the deleted subtree move up to the deleted category's parent
    /// (or to uncategorized when deleting a root category).
    public mutating func deleteCategory(id: UUID) throws {
        guard let target = categories.first(where: { $0.id == id }) else {
            throw SkillCategoryError.categoryMissing
        }
        let fallbackParent = target.parentId
        let removedIDs = descendantIDs(of: id)
        categories.removeAll { removedIDs.contains($0.id) }
        for (skillName, assignedID) in assignments where removedIDs.contains(assignedID) {
            if let fallbackParent {
                assignments[skillName] = fallbackParent
            } else {
                assignments.removeValue(forKey: skillName)
            }
        }
        normalizeSiblingOrder(parentId: fallbackParent)
    }

    public mutating func assignSkill(_ skillName: String, to categoryID: UUID?) throws {
        guard Skill.isValidName(skillName) else { throw SkillCategoryError.invalidSkill }
        guard let categoryID else {
            assignments.removeValue(forKey: skillName)
            return
        }
        guard categories.contains(where: { $0.id == categoryID }) else {
            throw SkillCategoryError.categoryMissing
        }
        if assignments[skillName] == nil, assignments.count >= Self.maxAssignments {
            throw SkillCategoryError.capacity
        }
        assignments[skillName] = categoryID
    }

    @discardableResult
    public mutating func removeSkillAssignment(_ skillName: String) -> Bool {
        assignments.removeValue(forKey: skillName) != nil
    }

    @discardableResult
    public mutating func pruneMissingSkills(existingNames: Set<String>) -> Bool {
        let before = assignments.count
        assignments = assignments.filter { existingNames.contains($0.key) }
        return assignments.count != before
    }

    // MARK: Helpers

    private static func normalizedName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SkillCategoryError.emptyName }
        guard trimmed.utf8.count <= maxNameUTF8Bytes,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SkillCategoryError.invalidName
        }
        return trimmed
    }

    private static func siblingNameKey(parentId: UUID?, name: String) -> String {
        let folded = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return (parentId?.uuidString ?? "root") + ":" + folded
    }

    private func ensureUniqueSiblingName(_ name: String, parentId: UUID?, excluding excludedID: UUID?) throws {
        let key = Self.siblingNameKey(parentId: parentId, name: name)
        let duplicate = categories.contains { category in
            category.id != excludedID && Self.siblingNameKey(parentId: category.parentId, name: category.name) == key
        }
        if duplicate { throw SkillCategoryError.duplicateName }
    }

    private mutating func normalizeSiblingOrder(parentId: UUID?) {
        let ordered = children(of: parentId)
        for (order, sibling) in ordered.enumerated() {
            if let idx = categories.firstIndex(where: { $0.id == sibling.id }) {
                categories[idx].sortOrder = order
            }
        }
    }
}

// MARK: - ProductPreferencesService Persistence

extension ProductPreferencesService {
    public func skillCategoryTree() async throws -> SkillCategoryTree {
        try await databaseQueue.read { db in
            try Self.loadSkillCategoryTree(from: db)
        }
    }

    public func saveSkillCategoryTree(_ tree: SkillCategoryTree, replacing expected: SkillCategoryTree) async throws -> SkillCategoryTree {
        try tree.validate()
        let data = try JSONEncoder().encode(tree)
        guard data.count <= SkillCategoryTree.maxPayloadBytes else { throw SkillCategoryError.capacity }
        try await databaseQueue.maintenanceWrite { db in
            guard try Self.loadSkillCategoryTree(from: db) == expected else {
                throw SkillCategoryError.changed
            }
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [SkillCategoryTree.preferenceKey, data, Date()]
            )
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        return tree
    }

    @discardableResult
    public func mutateSkillCategoryTree(_ mutate: @Sendable (inout SkillCategoryTree) throws -> Void) async throws -> SkillCategoryTree {
        let updated: SkillCategoryTree = try await databaseQueue.maintenanceWrite { db in
            var tree = try Self.loadSkillCategoryTree(from: db)
            try mutate(&tree)
            try tree.validate()
            let data = try JSONEncoder().encode(tree)
            guard data.count <= SkillCategoryTree.maxPayloadBytes else { throw SkillCategoryError.capacity }
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [SkillCategoryTree.preferenceKey, data, Date()]
            )
            return tree
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        return updated
    }

    public func skillListPresentation() async throws -> SkillListPresentation {
        try await databaseQueue.read { db in
            guard let data = try Data.fetchOne(
                db,
                sql: "SELECT value FROM product_preferences WHERE key = ?",
                arguments: [SkillListPresentation.preferenceKey]
            ) else { return SkillListPresentation() }
            guard data.count <= SkillListPresentation.maxPayloadBytes else { throw SkillCategoryError.capacity }
            let value = try JSONDecoder().decode(SkillListPresentation.self, from: data)
            try value.validate()
            return value
        }
    }

    public func saveSkillListPresentation(_ presentation: SkillListPresentation) async throws {
        try presentation.validate()
        let data = try JSONEncoder().encode(presentation)
        guard data.count <= SkillListPresentation.maxPayloadBytes else { throw SkillCategoryError.capacity }
        try await databaseQueue.maintenanceWrite { db in
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [SkillListPresentation.preferenceKey, data, Date()]
            )
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private static func loadSkillCategoryTree(from db: Database) throws -> SkillCategoryTree {
        guard let data = try Data.fetchOne(
            db,
            sql: "SELECT value FROM product_preferences WHERE key = ?",
            arguments: [SkillCategoryTree.preferenceKey]
        ) else { return SkillCategoryTree() }
        guard data.count <= SkillCategoryTree.maxPayloadBytes else { throw SkillCategoryError.capacity }
        let tree = try JSONDecoder().decode(SkillCategoryTree.self, from: data)
        try tree.validate()
        return tree
    }
}
