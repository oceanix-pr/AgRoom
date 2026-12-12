import Foundation
import GRDB

// MARK: - Errors

public enum CategoryTreeError: String, Error, LocalizedError, Sendable {
    case emptyName
    case invalidName
    case duplicateName
    case categoryMissing
    case cycle
    case maxDepthExceeded
    case invalidItem
    case capacity
    case changed

    public var localizationKey: String {
        "category.error.\(rawValue)"
    }

    public var errorDescription: String? {
        switch self {
        case .emptyName: "Enter a category name before saving."
        case .invalidName: "Category names cannot contain control characters or exceed 80 bytes."
        case .duplicateName: "A category with this name already exists at the same level."
        case .categoryMissing: "The category no longer exists. Refresh and try again."
        case .cycle: "A category cannot be moved into itself or one of its subcategories."
        case .maxDepthExceeded: "Categories can be nested up to \(LogicalCategoryTree.maxDepth) levels deep."
        case .invalidItem: "The selected item identifier is invalid."
        case .capacity: "The category limit has been reached."
        case .changed: "Categories were updated elsewhere. Refresh and try again."
        }
    }
}

// MARK: - Category Node

public struct LogicalCategory: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var parentId: UUID?
    public var sortOrder: Int

    public init(id: UUID = UUID(), name: String, parentId: UUID? = nil, sortOrder: Int = 0) {
        self.id = id
        self.name = name
        self.parentId = parentId
        self.sortOrder = sortOrder
    }
}

// MARK: - Key Validation & Domain Registry

public enum LogicalCategoryKeyRule: Sendable, Equatable {
    case uuid
    case skillSlug
    case nonEmptyIdentifier

    public func isValid(_ raw: String) -> Bool {
        switch self {
        case .uuid:
            return UUID(uuidString: raw) != nil
        case .skillSlug:
            return Skill.isValidName(raw)
        case .nonEmptyIdentifier:
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty
                && trimmed == raw
                && raw.utf8.count <= 128
                && raw.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
}

public enum LogicalCategoryDomain: String, CaseIterable, Sendable {
    case agents
    case notes
    case apps
    case scheduled
    case artifacts

    public var categoriesPreferenceKey: String {
        "\(rawValue).categories"
    }

    public var presentationPreferenceKey: String {
        "\(rawValue).list.presentation"
    }

    public var keyRule: LogicalCategoryKeyRule {
        switch self {
        case .agents, .notes, .scheduled, .artifacts:
            return .uuid
        case .apps:
            return .nonEmptyIdentifier
        }
    }

    public var maxAssignments: Int {
        switch self {
        case .notes, .artifacts:
            return 20_000
        case .agents, .apps, .scheduled:
            return 5_000
        }
    }

    public var maxPayloadBytes: Int {
        switch self {
        case .notes, .artifacts:
            return 4 * 1024 * 1024
        case .agents, .apps, .scheduled:
            return 1 * 1024 * 1024
        }
    }
}

// MARK: - Tree Row Projection

public enum LogicalTreeRowID: Hashable, Sendable {
    case category(UUID)
    case uncategorized
    case monthHeader(categoryID: UUID?, month: Date)
    case item(String)
}

public enum LogicalTreeRowKind<Item: Equatable & Sendable>: Equatable, Sendable {
    case category(LogicalCategory, itemCount: Int, isExpanded: Bool, hasChildren: Bool)
    case uncategorized(itemCount: Int, isExpanded: Bool)
    case monthHeader(Date, itemCount: Int)
    case item(Item)
}

public struct LogicalTreeRow<Item: Equatable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: LogicalTreeRowID
    public let depth: Int
    public let kind: LogicalTreeRowKind<Item>

    public init(id: LogicalTreeRowID, depth: Int, kind: LogicalTreeRowKind<Item>) {
        self.id = id
        self.depth = depth
        self.kind = kind
    }
}

// MARK: - List Presentations

public enum CategoryListViewMode: String, Codable, Equatable, Sendable, CaseIterable {
    case tree
    case flat
}

public struct CategoryListPresentation: Codable, Equatable, Sendable {
    public static let maxPayloadBytes = 4 * 1024

    public var viewMode: CategoryListViewMode

    public init(viewMode: CategoryListViewMode = .tree) {
        self.viewMode = viewMode
    }

    public func validate() throws {}
}

public enum NotesListGroupingMode: String, Codable, Equatable, Sendable, CaseIterable {
    case byMonth
    case byCategory
}

public struct NotesListPresentation: Codable, Equatable, Sendable {
    public static let preferenceKey = LogicalCategoryDomain.notes.presentationPreferenceKey
    public static let maxPayloadBytes = 4 * 1024

    public var groupingMode: NotesListGroupingMode
    public var groupByMonthWithinCategory: Bool

    public init(
        groupingMode: NotesListGroupingMode = .byMonth,
        groupByMonthWithinCategory: Bool = false
    ) {
        self.groupingMode = groupingMode
        self.groupByMonthWithinCategory = groupByMonthWithinCategory
    }

    enum CodingKeys: String, CodingKey {
        case groupingMode, groupByMonthWithinCategory
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groupingMode = try c.decodeIfPresent(NotesListGroupingMode.self, forKey: .groupingMode) ?? .byMonth
        groupByMonthWithinCategory = try c.decodeIfPresent(Bool.self, forKey: .groupByMonthWithinCategory) ?? false
    }

    public func validate() throws {}
}

public enum MemoryListGroupingMode: String, Codable, Equatable, Sendable, CaseIterable {
    case flat
    case byCategory
    case byScope
}

public struct MemoryListPresentation: Codable, Equatable, Sendable {
    public static let preferenceKey = "memory.list.presentation"
    public static let maxPayloadBytes = 4 * 1024

    public var groupingMode: MemoryListGroupingMode

    public init(groupingMode: MemoryListGroupingMode = .flat) {
        self.groupingMode = groupingMode
    }

    public func validate() throws {}
}

// MARK: - Logical Category Tree

/// 空间内通用逻辑分类树：不改动底层实体表结构或磁盘目录，
/// 仅维护分组层级与 `itemKey → category.id` 的映射。
public struct LogicalCategoryTree: Codable, Equatable, Sendable {
    public static let maxDepth = 5
    public static let maxCategories = 200
    public static let maxNameUTF8Bytes = 80

    public var categories: [LogicalCategory]
    public var assignments: [String: UUID]

    public init(categories: [LogicalCategory] = [], assignments: [String: UUID] = [:]) {
        self.categories = categories
        self.assignments = assignments
    }

    // MARK: Validation

    public func validate(
        keyRule: LogicalCategoryKeyRule = .nonEmptyIdentifier,
        maxAssignments: Int = 5_000
    ) throws {
        guard categories.count <= Self.maxCategories,
              assignments.count <= maxAssignments else {
            throw CategoryTreeError.capacity
        }
        var byID: [UUID: LogicalCategory] = [:]
        byID.reserveCapacity(categories.count)
        for category in categories {
            guard byID.updateValue(category, forKey: category.id) == nil else {
                throw CategoryTreeError.invalidName
            }
            _ = try Self.normalizedName(category.name)
        }
        var siblingKeys = Set<String>()
        for category in categories {
            if let parentId = category.parentId, byID[parentId] == nil {
                throw CategoryTreeError.categoryMissing
            }
            let key = Self.siblingNameKey(parentId: category.parentId, name: category.name)
            guard siblingKeys.insert(key).inserted else {
                throw CategoryTreeError.duplicateName
            }
        }
        for category in categories {
            var visited: Set<UUID> = [category.id]
            var cursor = category.parentId
            var level = 1
            while let parent = cursor {
                guard visited.insert(parent).inserted else {
                    throw CategoryTreeError.cycle
                }
                level += 1
                guard level <= Self.maxDepth else {
                    throw CategoryTreeError.maxDepthExceeded
                }
                cursor = byID[parent]?.parentId
            }
        }
        for (itemKey, categoryID) in assignments {
            guard keyRule.isValid(itemKey) else {
                throw CategoryTreeError.invalidItem
            }
            guard byID[categoryID] != nil else {
                throw CategoryTreeError.categoryMissing
            }
        }
    }

    public func validate(for domain: LogicalCategoryDomain) throws {
        try validate(keyRule: domain.keyRule, maxAssignments: domain.maxAssignments)
    }

    // MARK: Queries

    public func categoriesByID() -> [UUID: LogicalCategory] {
        Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
    }

    public func children(of parentId: UUID?) -> [LogicalCategory] {
        categories
            .filter { $0.parentId == parentId }
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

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

    public func ancestors(of categoryID: UUID) -> [LogicalCategory] {
        let byID = categoriesByID()
        var path: [LogicalCategory] = []
        var visited = Set<UUID>()
        var cursor: UUID? = categoryID
        while let id = cursor, let category = byID[id], visited.insert(id).inserted {
            path.append(category)
            cursor = category.parentId
        }
        return path.reversed()
    }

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

    public func orderedEntries() -> [(category: LogicalCategory, depth: Int)] {
        var result: [(LogicalCategory, Int)] = []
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

    public func categoryID(for itemKey: String) -> UUID? {
        guard let id = assignments[itemKey],
              categories.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    public func categoryID(for uuid: UUID) -> UUID? {
        categoryID(for: uuid.uuidString)
    }

    public func itemKeys(in categoryID: UUID, from universe: Set<String>, recursive: Bool = true) -> Set<String> {
        let targets: Set<UUID> = recursive ? descendantIDs(of: categoryID) : [categoryID]
        return Set(universe.filter { key in
            guard let assigned = assignments[key] else { return false }
            return targets.contains(assigned)
        })
    }

    public func uncategorizedKeys(from universe: Set<String>) -> Set<String> {
        let validCategories = Set(categories.map(\.id))
        return Set(universe.filter { key in
            guard let assigned = assignments[key] else { return true }
            return !validCategories.contains(assigned)
        })
    }

    public func itemCount(in categoryID: UUID, itemKeys: some Sequence<String>, recursive: Bool = true) -> Int {
        let targets: Set<UUID> = recursive ? descendantIDs(of: categoryID) : [categoryID]
        return itemKeys.reduce(into: 0) { count, key in
            if let assigned = assignments[key], targets.contains(assigned) {
                count += 1
            }
        }
    }

    /// Builds visible rows for any entity list.
    /// - When `categories` is empty and `showFlatWhenNoCategories` is true, returns flat item rows at depth 0.
    /// - When `searchQuery` is non-empty or `isFiltered` is true, matching branches auto-expand without mutating `collapsedCategories`.
    /// - `overrideCounts` / `overrideUncategorizedCount` allow paginated stores (e.g. Notes) to show exact totals even before loading every page.
    /// - `monthBucket` (optional) inserts month sub-headers inside each category/uncategorized bucket when non-nil.
    public func visibleRows<Item: Equatable & Sendable>(
        items: [Item],
        itemKey: (Item) -> String,
        collapsedCategories: Set<UUID>,
        isUncategorizedCollapsed: Bool,
        searchQuery: String,
        isFiltered: Bool = false,
        matchesSearch: (Item, String) -> Bool,
        sort: (Item, Item) -> Bool,
        overrideCounts: [UUID: Int]? = nil,
        overrideUncategorizedCount: Int? = nil,
        monthBucket: ((Item) -> Date)? = nil,
        showFlatWhenNoCategories: Bool = true
    ) -> [LogicalTreeRow<Item>] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty
        let byID = categoriesByID()

        if categories.isEmpty && showFlatWhenNoCategories {
            let matching = isSearching ? items.filter { matchesSearch($0, query) } : items
            return matching.sorted(by: sort).map {
                LogicalTreeRow(id: .item(itemKey($0)), depth: 0, kind: .item($0))
            }
        }

        var directItems: [UUID: [Item]] = [:]
        var uncategorized: [Item] = []
        for item in items {
            let key = itemKey(item)
            if let assigned = assignments[key], byID[assigned] != nil {
                directItems[assigned, default: []].append(item)
            } else {
                uncategorized.append(item)
            }
        }
        for key in directItems.keys {
            directItems[key]?.sort(by: sort)
        }
        uncategorized.sort(by: sort)

        func appendItemRows(
            _ bucketItems: [Item],
            categoryID: UUID?,
            depth: Int,
            into target: inout [LogicalTreeRow<Item>]
        ) {
            guard let monthBucket, !bucketItems.isEmpty else {
                for item in bucketItems {
                    target.append(LogicalTreeRow(id: .item(itemKey(item)), depth: depth, kind: .item(item)))
                }
                return
            }
            let grouped = Dictionary(grouping: bucketItems, by: monthBucket)
            for month in grouped.keys.sorted(by: >) {
                let monthItems = (grouped[month] ?? []).sorted(by: sort)
                target.append(LogicalTreeRow(
                    id: .monthHeader(categoryID: categoryID, month: month),
                    depth: depth,
                    kind: .monthHeader(month, itemCount: monthItems.count)
                ))
                for item in monthItems {
                    target.append(LogicalTreeRow(id: .item(itemKey(item)), depth: depth, kind: .item(item)))
                }
            }
        }

        var rows: [LogicalTreeRow<Item>] = []
        var visited = Set<UUID>()
        let allLoadedKeys = items.map(itemKey)

        if !isSearching && !isFiltered {
            func appendCategory(_ category: LogicalCategory, depth: Int) {
                guard visited.insert(category.id).inserted else { return }
                let childCategories = children(of: category.id)
                let ownItems = directItems[category.id] ?? []
                let totalCount = overrideCounts?[category.id]
                    ?? itemCount(in: category.id, itemKeys: allLoadedKeys, recursive: true)
                let isExpanded = !collapsedCategories.contains(category.id)
                let hasChildren = !childCategories.isEmpty || !ownItems.isEmpty || totalCount > 0
                rows.append(LogicalTreeRow(
                    id: .category(category.id),
                    depth: depth,
                    kind: .category(category, itemCount: totalCount, isExpanded: isExpanded, hasChildren: hasChildren)
                ))
                guard isExpanded else { return }
                for child in childCategories {
                    appendCategory(child, depth: depth + 1)
                }
                appendItemRows(ownItems, categoryID: category.id, depth: depth + 1, into: &rows)
            }

            for root in children(of: nil) {
                appendCategory(root, depth: 0)
            }

            let uncategorizedCount = overrideUncategorizedCount ?? uncategorized.count
            let uncategorizedExpanded = !isUncategorizedCollapsed
            rows.append(LogicalTreeRow(
                id: .uncategorized,
                depth: 0,
                kind: .uncategorized(itemCount: uncategorizedCount, isExpanded: uncategorizedExpanded)
            ))
            if uncategorizedExpanded {
                appendItemRows(uncategorized, categoryID: nil, depth: 1, into: &rows)
            }
            return rows
        }

        // Searching or quick-filtering: include matching branches and auto-expand without mutating collapsedCategories.
        func collectFilteredBranch(
            _ category: LogicalCategory,
            depth: Int,
            ancestorMatched: Bool
        ) -> (rows: [LogicalTreeRow<Item>], matchedCount: Int)? {
            guard visited.insert(category.id).inserted else { return nil }
            let selfMatched = isSearching && (ancestorMatched || category.name.localizedCaseInsensitiveContains(query))
            var childRows: [LogicalTreeRow<Item>] = []
            var matchedCount = 0
            for child in children(of: category.id) {
                if let sub = collectFilteredBranch(child, depth: depth + 1, ancestorMatched: selfMatched) {
                    childRows.append(contentsOf: sub.rows)
                    matchedCount += sub.matchedCount
                }
            }
            let ownItems: [Item]
            if isSearching {
                ownItems = (directItems[category.id] ?? []).filter { selfMatched || matchesSearch($0, query) }
            } else {
                ownItems = directItems[category.id] ?? []
            }
            matchedCount += ownItems.count
            guard selfMatched || !childRows.isEmpty || !ownItems.isEmpty else { return nil }
            let header = LogicalTreeRow<Item>(
                id: .category(category.id),
                depth: depth,
                kind: .category(category, itemCount: matchedCount, isExpanded: true, hasChildren: !childRows.isEmpty || !ownItems.isEmpty)
            )
            var branch: [LogicalTreeRow<Item>] = [header]
            branch.append(contentsOf: childRows)
            appendItemRows(ownItems, categoryID: category.id, depth: depth + 1, into: &branch)
            return (branch, matchedCount)
        }

        for root in children(of: nil) {
            if let branch = collectFilteredBranch(root, depth: 0, ancestorMatched: false) {
                rows.append(contentsOf: branch.rows)
            }
        }

        let matchingUncategorized = isSearching ? uncategorized.filter { matchesSearch($0, query) } : uncategorized
        if !matchingUncategorized.isEmpty {
            rows.append(LogicalTreeRow(
                id: .uncategorized,
                depth: 0,
                kind: .uncategorized(itemCount: matchingUncategorized.count, isExpanded: true)
            ))
            appendItemRows(matchingUncategorized, categoryID: nil, depth: 1, into: &rows)
        }

        return rows
    }

    // MARK: Mutations

    @discardableResult
    public mutating func createCategory(name: String, parentId: UUID? = nil) throws -> LogicalCategory {
        guard categories.count < Self.maxCategories else { throw CategoryTreeError.capacity }
        let cleanName = try Self.normalizedName(name)
        if let parentId {
            guard categories.contains(where: { $0.id == parentId }) else {
                throw CategoryTreeError.categoryMissing
            }
            guard depth(of: parentId) < Self.maxDepth else {
                throw CategoryTreeError.maxDepthExceeded
            }
        }
        try ensureUniqueSiblingName(cleanName, parentId: parentId, excluding: nil)
        let nextOrder = (children(of: parentId).map(\.sortOrder).max() ?? -1) + 1
        let category = LogicalCategory(id: UUID(), name: cleanName, parentId: parentId, sortOrder: nextOrder)
        categories.append(category)
        normalizeSiblingOrder(parentId: parentId)
        return category
    }

    public mutating func renameCategory(id: UUID, name: String) throws {
        guard let index = categories.firstIndex(where: { $0.id == id }) else {
            throw CategoryTreeError.categoryMissing
        }
        let cleanName = try Self.normalizedName(name)
        try ensureUniqueSiblingName(cleanName, parentId: categories[index].parentId, excluding: id)
        categories[index].name = cleanName
    }

    public mutating func moveCategory(id: UUID, toParent newParentId: UUID?) throws {
        guard let index = categories.firstIndex(where: { $0.id == id }) else {
            throw CategoryTreeError.categoryMissing
        }
        let oldParentId = categories[index].parentId
        if oldParentId == newParentId { return }
        if let newParentId {
            guard categories.contains(where: { $0.id == newParentId }) else {
                throw CategoryTreeError.categoryMissing
            }
            guard !descendantIDs(of: id).contains(newParentId) else {
                throw CategoryTreeError.cycle
            }
            guard depth(of: newParentId) + subtreeHeight(of: id) <= Self.maxDepth else {
                throw CategoryTreeError.maxDepthExceeded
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
            throw CategoryTreeError.categoryMissing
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

    /// Deletes a category and its subcategories without deleting underlying items.
    /// Assigned items move up to the deleted category's parent (or uncategorized).
    public mutating func deleteCategory(id: UUID) throws {
        guard let target = categories.first(where: { $0.id == id }) else {
            throw CategoryTreeError.categoryMissing
        }
        let fallbackParent = target.parentId
        let removedIDs = descendantIDs(of: id)
        categories.removeAll { removedIDs.contains($0.id) }
        for (itemKey, assignedID) in assignments where removedIDs.contains(assignedID) {
            if let fallbackParent {
                assignments[itemKey] = fallbackParent
            } else {
                assignments.removeValue(forKey: itemKey)
            }
        }
        normalizeSiblingOrder(parentId: fallbackParent)
    }

    public mutating func assign(
        _ itemKey: String,
        to categoryID: UUID?,
        keyRule: LogicalCategoryKeyRule = .nonEmptyIdentifier,
        maxAssignments: Int = 5_000
    ) throws {
        guard keyRule.isValid(itemKey) else { throw CategoryTreeError.invalidItem }
        guard let categoryID else {
            assignments.removeValue(forKey: itemKey)
            return
        }
        guard categories.contains(where: { $0.id == categoryID }) else {
            throw CategoryTreeError.categoryMissing
        }
        if assignments[itemKey] == nil, assignments.count >= maxAssignments {
            throw CategoryTreeError.capacity
        }
        assignments[itemKey] = categoryID
    }

    public mutating func assign(
        _ itemKey: String,
        to categoryID: UUID?,
        for domain: LogicalCategoryDomain
    ) throws {
        try assign(itemKey, to: categoryID, keyRule: domain.keyRule, maxAssignments: domain.maxAssignments)
    }

    public mutating func assignMany(
        _ itemKeys: some Sequence<String>,
        to categoryID: UUID?,
        for domain: LogicalCategoryDomain
    ) throws {
        for key in itemKeys {
            try assign(key, to: categoryID, for: domain)
        }
    }

    @discardableResult
    public mutating func removeAssignment(_ itemKey: String) -> Bool {
        assignments.removeValue(forKey: itemKey) != nil
    }

    @discardableResult
    public mutating func pruneMissing(existingKeys: Set<String>) -> Bool {
        let before = assignments.count
        assignments = assignments.filter { existingKeys.contains($0.key) }
        return assignments.count != before
    }

    // MARK: Helpers

    private static func normalizedName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CategoryTreeError.emptyName }
        guard trimmed.utf8.count <= maxNameUTF8Bytes,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CategoryTreeError.invalidName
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
        if duplicate { throw CategoryTreeError.duplicateName }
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
    public func categoryTree(for domain: LogicalCategoryDomain) async throws -> LogicalCategoryTree {
        try await databaseQueue.read { db in
            try Self.loadCategoryTree(from: db, domain: domain)
        }
    }

    @discardableResult
    public func mutateCategoryTree(
        for domain: LogicalCategoryDomain,
        _ mutate: @Sendable (inout LogicalCategoryTree) throws -> Void
    ) async throws -> LogicalCategoryTree {
        let updated: LogicalCategoryTree = try await databaseQueue.maintenanceWrite { db in
            var tree = try Self.loadCategoryTree(from: db, domain: domain)
            try mutate(&tree)
            try tree.validate(for: domain)
            let data = try JSONEncoder().encode(tree)
            guard data.count <= domain.maxPayloadBytes else { throw CategoryTreeError.capacity }
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [domain.categoriesPreferenceKey, data, Date()]
            )
            return tree
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        return updated
    }

    public func listPresentation(for domain: LogicalCategoryDomain) async throws -> CategoryListPresentation {
        try await databaseQueue.read { db in
            guard let data = try Data.fetchOne(
                db,
                sql: "SELECT value FROM product_preferences WHERE key = ?",
                arguments: [domain.presentationPreferenceKey]
            ) else { return CategoryListPresentation() }
            guard data.count <= CategoryListPresentation.maxPayloadBytes else { throw CategoryTreeError.capacity }
            let value = try JSONDecoder().decode(CategoryListPresentation.self, from: data)
            try value.validate()
            return value
        }
    }

    public func saveListPresentation(_ presentation: CategoryListPresentation, for domain: LogicalCategoryDomain) async throws {
        try presentation.validate()
        let data = try JSONEncoder().encode(presentation)
        guard data.count <= CategoryListPresentation.maxPayloadBytes else { throw CategoryTreeError.capacity }
        try await databaseQueue.maintenanceWrite { db in
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [domain.presentationPreferenceKey, data, Date()]
            )
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    public func notesListPresentation() async throws -> NotesListPresentation {
        try await databaseQueue.read { db in
            guard let data = try Data.fetchOne(
                db,
                sql: "SELECT value FROM product_preferences WHERE key = ?",
                arguments: [NotesListPresentation.preferenceKey]
            ) else { return NotesListPresentation() }
            guard data.count <= NotesListPresentation.maxPayloadBytes else { throw CategoryTreeError.capacity }
            let value = try JSONDecoder().decode(NotesListPresentation.self, from: data)
            try value.validate()
            return value
        }
    }

    public func saveNotesListPresentation(_ presentation: NotesListPresentation) async throws {
        try presentation.validate()
        let data = try JSONEncoder().encode(presentation)
        guard data.count <= NotesListPresentation.maxPayloadBytes else { throw CategoryTreeError.capacity }
        try await databaseQueue.maintenanceWrite { db in
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [NotesListPresentation.preferenceKey, data, Date()]
            )
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    public func memoryListPresentation() async throws -> MemoryListPresentation {
        try await databaseQueue.read { db in
            guard let data = try Data.fetchOne(
                db,
                sql: "SELECT value FROM product_preferences WHERE key = ?",
                arguments: [MemoryListPresentation.preferenceKey]
            ) else { return MemoryListPresentation() }
            guard data.count <= MemoryListPresentation.maxPayloadBytes else { throw CategoryTreeError.capacity }
            let value = try JSONDecoder().decode(MemoryListPresentation.self, from: data)
            try value.validate()
            return value
        }
    }

    public func saveMemoryListPresentation(_ presentation: MemoryListPresentation) async throws {
        try presentation.validate()
        let data = try JSONEncoder().encode(presentation)
        guard data.count <= MemoryListPresentation.maxPayloadBytes else { throw CategoryTreeError.capacity }
        try await databaseQueue.maintenanceWrite { db in
            try db.execute(
                sql: "INSERT INTO product_preferences (key, value, updatedAt) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt",
                arguments: [MemoryListPresentation.preferenceKey, data, Date()]
            )
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private static func loadCategoryTree(from db: Database, domain: LogicalCategoryDomain) throws -> LogicalCategoryTree {
        guard let data = try Data.fetchOne(
            db,
            sql: "SELECT value FROM product_preferences WHERE key = ?",
            arguments: [domain.categoriesPreferenceKey]
        ) else { return LogicalCategoryTree() }
        guard data.count <= domain.maxPayloadBytes else { throw CategoryTreeError.capacity }
        let tree = try JSONDecoder().decode(LogicalCategoryTree.self, from: data)
        try tree.validate(for: domain)
        return tree
    }
}
