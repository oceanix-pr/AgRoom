import Foundation
import GRDB
import Testing
@testable import AgRoomCore

@Suite("Skill category tree")
struct SkillCategoryTreeTests {
    private func makeSpaceQueue() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        return queue
    }

    @Test("CRUD, sibling uniqueness, cycle detection and max depth enforcement")
    func treeMutationInvariants() throws {
        var tree = SkillCategoryTree()

        // Name validation
        #expect(throws: SkillCategoryError.emptyName) {
            _ = try tree.createCategory(name: "   ")
        }
        #expect(throws: SkillCategoryError.invalidName) {
            _ = try tree.createCategory(name: "bad\nname")
        }
        #expect(throws: SkillCategoryError.invalidName) {
            _ = try tree.createCategory(name: String(repeating: "a", count: 81))
        }

        // Create root categories + case-insensitive sibling duplicate rejection
        let work = try tree.createCategory(name: "办公")
        let dev = try tree.createCategory(name: "Development")
        #expect(throws: SkillCategoryError.duplicateName) {
            _ = try tree.createCategory(name: "development")
        }

        // Same name under a different parent is allowed
        let nestedDev = try tree.createCategory(name: "Development", parentId: work.id)
        #expect(tree.depth(of: work.id) == 1)
        #expect(tree.depth(of: nestedDev.id) == 2)
        #expect(tree.breadcrumb(of: nestedDev.id) == "办公 / Development")

        // Rename validates sibling conflict
        try tree.renameCategory(id: nestedDev.id, name: "会议")
        #expect(tree.breadcrumb(of: nestedDev.id) == "办公 / 会议")
        #expect(throws: SkillCategoryError.duplicateName) {
            try tree.renameCategory(id: work.id, name: "DEVELOPMENT")
        }

        // Nest up to maxDepth (5) and reject level 6
        let l3 = try tree.createCategory(name: "L3", parentId: nestedDev.id)
        let l4 = try tree.createCategory(name: "L4", parentId: l3.id)
        let l5 = try tree.createCategory(name: "L5", parentId: l4.id)
        #expect(tree.depth(of: l5.id) == SkillCategoryTree.maxDepth)
        #expect(throws: SkillCategoryError.maxDepthExceeded) {
            _ = try tree.createCategory(name: "L6", parentId: l5.id)
        }

        // Cycle prevention on move
        #expect(throws: SkillCategoryError.cycle) {
            try tree.moveCategory(id: work.id, toParent: work.id)
        }
        #expect(throws: SkillCategoryError.cycle) {
            try tree.moveCategory(id: work.id, toParent: l3.id)
        }

        // Subtree height check on move: moving 2-level subtree into L4 (depth 4) would reach depth 6 -> reject
        let branch = try tree.createCategory(name: "Branch", parentId: dev.id)
        _ = try tree.createCategory(name: "Leaf", parentId: branch.id)
        #expect(tree.subtreeHeight(of: branch.id) == 2)
        #expect(throws: SkillCategoryError.maxDepthExceeded) {
            try tree.moveCategory(id: branch.id, toParent: l4.id)
        }
        // Moving into L3 (depth 3) reaches depth 5 -> allowed
        try tree.moveCategory(id: branch.id, toParent: l3.id)
        #expect(tree.depth(of: branch.id) == 4)

        // Reorder siblings
        try tree.reorderCategory(id: dev.id, earlier: true)
        #expect(tree.children(of: nil).map(\.id) == [dev.id, work.id])
        // Boundary reorder is a safe no-op
        try tree.reorderCategory(id: dev.id, earlier: true)
        #expect(tree.children(of: nil).map(\.id) == [dev.id, work.id])

        try tree.validate()
    }

    @Test("Deleting categories preserves skills and moves them to parent or uncategorized")
    func deleteCategoryPreservesSkills() throws {
        var tree = SkillCategoryTree()
        let office = try tree.createCategory(name: "办公")
        let meetings = try tree.createCategory(name: "会议", parentId: office.id)
        let notes = try tree.createCategory(name: "纪要", parentId: meetings.id)

        try tree.assignSkill("meeting-notes", to: notes.id)
        try tree.assignSkill("agenda-check", to: meetings.id)
        try tree.assignSkill("office-mail", to: office.id)

        // Invalid slug and missing category rejected
        #expect(throws: SkillCategoryError.invalidSkill) {
            try tree.assignSkill("../escape", to: office.id)
        }
        #expect(throws: SkillCategoryError.categoryMissing) {
            try tree.assignSkill("agenda-check", to: UUID())
        }

        // Deleting child category `meetings` removes `meetings` + `notes`, moves their skills up to `office`
        try tree.deleteCategory(id: meetings.id)
        #expect(tree.categories.map(\.id) == [office.id])
        #expect(tree.categoryID(for: "meeting-notes") == office.id)
        #expect(tree.categoryID(for: "agenda-check") == office.id)
        #expect(tree.categoryID(for: "office-mail") == office.id)

        // Deleting root category `office` moves all its skills to uncategorized (nil)
        try tree.deleteCategory(id: office.id)
        #expect(tree.categories.isEmpty)
        #expect(tree.categoryID(for: "meeting-notes") == nil)
        #expect(tree.categoryID(for: "agenda-check") == nil)
        #expect(tree.categoryID(for: "office-mail") == nil)
        #expect(tree.assignments.isEmpty)
    }

    @Test("Visible rows flatten cleanly when empty, respect collapse, and auto-expand on search")
    func visibleRowsProjection() throws {
        let alpha = Skill(name: "alpha-tool", alias: "会议整理", description: "总结会议纪要")
        let beta = Skill(name: "beta-tool", alias: "代码检查", description: "检查 Swift 并发")
        let gamma = Skill(name: "gamma-tool", alias: "临时脚本", description: "处理 CSV")
        let allSkills = [alpha, beta, gamma]
        let sort: (Skill, Skill) -> Bool = { $0.name < $1.name }

        // No categories -> flat skills at depth 0
        var tree = SkillCategoryTree()
        let flatRows = tree.visibleRows(
            skills: allSkills,
            collapsedCategories: [],
            isUncategorizedCollapsed: false,
            searchQuery: "",
            sort: sort
        )
        #expect(flatRows.map(\.id) == [.skill("alpha-tool"), .skill("beta-tool"), .skill("gamma-tool")])
        #expect(flatRows.allSatisfy { $0.depth == 0 })

        // With nested categories + uncategorized
        let office = try tree.createCategory(name: "办公")
        let meetings = try tree.createCategory(name: "会议", parentId: office.id)
        let dev = try tree.createCategory(name: "开发")
        try tree.assignSkill("alpha-tool", to: meetings.id)
        try tree.assignSkill("beta-tool", to: dev.id)

        // Collapsing `office` hides `meetings` and `alpha-tool`, while keeping recursive count = 1
        let collapsedRows = tree.visibleRows(
            skills: allSkills,
            collapsedCategories: [office.id],
            isUncategorizedCollapsed: false,
            searchQuery: "",
            sort: sort
        )
        #expect(collapsedRows.map(\.id) == [
            .category(office.id),
            .category(dev.id),
            .skill("beta-tool"),
            .uncategorized,
            .skill("gamma-tool")
        ])
        if case .category(_, let count, let expanded, let hasChildren) = collapsedRows[0].kind {
            #expect(count == 1)
            #expect(expanded == false)
            #expect(hasChildren == true)
        } else {
            Issue.record("Expected root office category row")
        }

        // Searching for a skill inside collapsed `office` auto-expands ancestor chain
        let searchBySkill = tree.visibleRows(
            skills: allSkills,
            collapsedCategories: [office.id, meetings.id],
            isUncategorizedCollapsed: true,
            searchQuery: "会议纪要",
            sort: sort
        )
        #expect(searchBySkill.map(\.id) == [
            .category(office.id),
            .category(meetings.id),
            .skill("alpha-tool")
        ])

        // Searching by category name returns that category and its skills
        let searchByCategory = tree.visibleRows(
            skills: allSkills,
            collapsedCategories: [dev.id],
            isUncategorizedCollapsed: true,
            searchQuery: "开发",
            sort: sort
        )
        #expect(searchByCategory.map(\.id) == [
            .category(dev.id),
            .skill("beta-tool")
        ])

        // Non-matching search returns empty rows
        let noMatch = tree.visibleRows(
            skills: allSkills,
            collapsedCategories: [],
            isUncategorizedCollapsed: false,
            searchQuery: "no-match-xyz",
            sort: sort
        )
        #expect(noMatch.isEmpty)
    }

    @Test("Persistence enforces space isolation and optimistic concurrency")
    func persistenceAndSpaceIsolation() async throws {
        let personalQueue = try makeSpaceQueue()
        let workQueue = try makeSpaceQueue()
        let personalPrefs = ProductPreferencesService(databaseQueue: personalQueue)
        let workPrefs = ProductPreferencesService(databaseQueue: workQueue)

        let sharedID = UUID()
        let personalTree = SkillCategoryTree(
            categories: [SkillCategory(id: sharedID, name: "生活", parentId: nil, sortOrder: 0)],
            assignments: ["daily-plan": sharedID]
        )
        let workTree = SkillCategoryTree(
            categories: [SkillCategory(id: sharedID, name: "工作", parentId: nil, sortOrder: 0)],
            assignments: ["daily-plan": sharedID]
        )

        _ = try await personalPrefs.saveSkillCategoryTree(personalTree, replacing: SkillCategoryTree())
        _ = try await workPrefs.saveSkillCategoryTree(workTree, replacing: SkillCategoryTree())

        #expect(try await personalPrefs.skillCategoryTree() == personalTree)
        #expect(try await workPrefs.skillCategoryTree() == workTree)

        // Optimistic concurrency rejects stale expected snapshot
        await #expect(throws: SkillCategoryError.changed) {
            _ = try await workPrefs.saveSkillCategoryTree(SkillCategoryTree(), replacing: SkillCategoryTree())
        }

        // Presentation round-trip stays isolated per space
        try await workPrefs.saveSkillListPresentation(SkillListPresentation(viewMode: .flat))
        #expect(try await workPrefs.skillListPresentation().viewMode == .flat)
        #expect(try await personalPrefs.skillListPresentation().viewMode == .tree)
    }

    @Test("Space backup restores skill category tree and rejects cyclic backup data")
    func spaceBackupRoundTripAndValidation() async throws {
        let source = try makeSpaceQueue()
        let target = try makeSpaceQueue()
        let sourcePrefs = ProductPreferencesService(databaseQueue: source)

        var tree = SkillCategoryTree()
        let root = try tree.createCategory(name: "文档")
        let child = try tree.createCategory(name: "PDF", parentId: root.id)
        try tree.assignSkill("pdf-summary", to: child.id)
        _ = try await sourcePrefs.saveSkillCategoryTree(tree, replacing: SkillCategoryTree())
        try await sourcePrefs.saveSkillListPresentation(SkillListPresentation(viewMode: .flat))

        let exporter = SpaceDatabaseBackupStore(queue: source, space: "work")
        let archive = try await exporter.export()
        let importer = SpaceDatabaseBackupStore(queue: target, space: "work")
        let plan = try await importer.plan(archive, sourceSpace: "work")
        let observed = try await importer.apply(plan) { _ in }
        try await importer.verify(observed)

        let targetPrefs = ProductPreferencesService(databaseQueue: target)
        #expect(try await targetPrefs.skillCategoryTree() == tree)
        #expect(try await targetPrefs.skillListPresentation().viewMode == .flat)

        // Inject a cyclic category tree directly in SQLite -> export must reject it
        let a = UUID()
        let b = UUID()
        let cyclic = SkillCategoryTree(
            categories: [
                SkillCategory(id: a, name: "A", parentId: b, sortOrder: 0),
                SkillCategory(id: b, name: "B", parentId: a, sortOrder: 0)
            ],
            assignments: [:]
        )
        let badData = try JSONEncoder().encode(cyclic)
        try await source.write { db in
            try db.execute(
                sql: "UPDATE product_preferences SET value = ? WHERE key = ?",
                arguments: [badData, SkillCategoryTree.preferenceKey]
            )
        }
        await #expect(throws: SkillCategoryError.cycle) {
            _ = try await exporter.export()
        }
    }
}
