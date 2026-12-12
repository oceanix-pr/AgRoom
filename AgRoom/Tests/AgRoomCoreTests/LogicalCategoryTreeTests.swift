import Foundation
import GRDB
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Logical category tree & multi-domain categorization")
struct LogicalCategoryTreeTests {
    private func makeSpaceQueue(cipher: NoteContentCipher = .plaintext) throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue, noteCipher: cipher)
        return queue
    }

    private func makeTestCipher(scope: String = "work") -> NoteContentCipher {
        let key = Data(repeating: 0x42, count: 32)
        return NoteContentCipher(key: key, scope: scope)
    }

    @Test("Domain validation, CRUD, cycle prevention, max depth and non-destructive delete")
    func domainTreeInvariants() throws {
        var tree = LogicalCategoryTree()

        #expect(throws: CategoryTreeError.emptyName) {
            _ = try tree.createCategory(name: "  ")
        }
        #expect(throws: CategoryTreeError.invalidName) {
            _ = try tree.createCategory(name: "bad\tname")
        }

        let work = try tree.createCategory(name: "项目")
        let sub = try tree.createCategory(name: "前端", parentId: work.id)
        #expect(throws: CategoryTreeError.duplicateName) {
            _ = try tree.createCategory(name: "项目")
        }

        let agentID = UUID()
        try tree.assign(agentID.uuidString, to: sub.id, for: .agents)
        #expect(tree.categoryID(for: agentID) == sub.id)

        // UUID rule rejects arbitrary strings for agents/notes/scheduled/artifacts
        #expect(throws: CategoryTreeError.invalidItem) {
            try tree.assign("not-a-uuid", to: work.id, for: .agents)
        }

        // Cycle rejected
        #expect(throws: CategoryTreeError.cycle) {
            try tree.moveCategory(id: work.id, toParent: sub.id)
        }

        // Deleting subcategory preserves item and moves it up to parent
        try tree.deleteCategory(id: sub.id)
        #expect(tree.categoryID(for: agentID) == work.id)

        // Deleting root category moves item to uncategorized
        try tree.deleteCategory(id: work.id)
        #expect(tree.categoryID(for: agentID) == nil)
        try tree.validate(for: .agents)
    }

    @Test("Visible rows support exact override counts, quick filtering, and month sub-headers within categories")
    func visibleRowsWithPaginationCountsAndMonthSubheaders() throws {
        struct StubNote: Equatable, Sendable {
            let id: UUID
            let title: String
            let createdAt: Date
        }

        var tree = LogicalCategoryTree()
        let projects = try tree.createCategory(name: "Projects")
        let n1 = StubNote(id: UUID(), title: "Jan kickoff", createdAt: Date(timeIntervalSince1970: 1_736_000_000))
        let n2 = StubNote(id: UUID(), title: "Feb review", createdAt: Date(timeIntervalSince1970: 1_739_000_000))
        let n3 = StubNote(id: UUID(), title: "Loose note", createdAt: Date(timeIntervalSince1970: 1_739_100_000))
        try tree.assignMany([n1.id.uuidString, n2.id.uuidString], to: projects.id, for: .notes)

        let calendar = Calendar(identifier: .gregorian)
        let rows = tree.visibleRows(
            items: [n1, n2, n3],
            itemKey: { $0.id.uuidString },
            collapsedCategories: [],
            isUncategorizedCollapsed: false,
            searchQuery: "",
            matchesSearch: { $0.title.localizedCaseInsensitiveContains($1) },
            sort: { $0.createdAt > $1.createdAt },
            overrideCounts: [projects.id: 12],
            overrideUncategorizedCount: 4,
            monthBucket: { calendar.dateInterval(of: .month, for: $0.createdAt)?.start ?? $0.createdAt },
            showFlatWhenNoCategories: false
        )

        // First row is Projects category with override count 12
        if case .category(let cat, let count, let expanded, _) = rows.first?.kind {
            #expect(cat.id == projects.id)
            #expect(count == 12)
            #expect(expanded)
        } else {
            Issue.record("Expected category row first")
        }

        // Month headers appear inside Projects (Feb then Jan)
        let monthHeaders = rows.compactMap { row -> Date? in
            if case .monthHeader(let month, _) = row.kind { return month }
            return nil
        }
        #expect(monthHeaders.count == 3) // Feb & Jan under Projects + Feb under Uncategorized

        // Filtered mode hides empty categories without mutating collapsed state
        let emptyCat = try tree.createCategory(name: "Empty")
        let filteredRows = tree.visibleRows(
            items: [n1],
            itemKey: { $0.id.uuidString },
            collapsedCategories: [projects.id],
            isUncategorizedCollapsed: true,
            searchQuery: "",
            isFiltered: true,
            matchesSearch: { $0.title.localizedCaseInsensitiveContains($1) },
            sort: { $0.createdAt > $1.createdAt },
            showFlatWhenNoCategories: false
        )
        #expect(filteredRows.contains { $0.id == .category(projects.id) })
        #expect(!filteredRows.contains { $0.id == .category(emptyCat.id) })
        #expect(!filteredRows.contains { $0.id == .uncategorized })
    }

    @Test("Multi-domain persistence and space isolation")
    func multiDomainPersistenceAndIsolation() async throws {
        let personalDB = try makeSpaceQueue()
        let workDB = try makeSpaceQueue()
        let personalPrefs = ProductPreferencesService(databaseQueue: personalDB)
        let workPrefs = ProductPreferencesService(databaseQueue: workDB)

        let agentID = UUID()
        let taskID = UUID()

        try await personalPrefs.mutateCategoryTree(for: .agents) { tree in
            let cat = try tree.createCategory(name: "生活助手")
            try tree.assign(agentID.uuidString, to: cat.id, for: .agents)
        }
        try await workPrefs.mutateCategoryTree(for: .apps) { tree in
            let cat = try tree.createCategory(name: "研发工具")
            try tree.assign("quote-calculator", to: cat.id, for: .apps)
        }
        try await workPrefs.mutateCategoryTree(for: .scheduled) { tree in
            let cat = try tree.createCategory(name: "每日巡检")
            try tree.assign(taskID.uuidString, to: cat.id, for: .scheduled)
        }

        try await personalPrefs.saveNotesListPresentation(
            NotesListPresentation(groupingMode: .byCategory, groupByMonthWithinCategory: true)
        )
        try await personalPrefs.saveMemoryListPresentation(
            MemoryListPresentation(groupingMode: .byScope)
        )

        #expect(try await personalPrefs.categoryTree(for: .agents).categories.map(\.name) == ["生活助手"])
        #expect(try await workPrefs.categoryTree(for: .agents).categories.isEmpty)
        #expect(try await workPrefs.categoryTree(for: .apps).categories.map(\.name) == ["研发工具"])
        #expect(try await personalPrefs.categoryTree(for: .apps).categories.isEmpty)
        #expect(try await workPrefs.categoryTree(for: .scheduled).categoryID(for: taskID) != nil)

        let notesPres = try await personalPrefs.notesListPresentation()
        #expect(notesPres.groupingMode == .byCategory)
        #expect(notesPres.groupByMonthWithinCategory == true)
        #expect(try await personalPrefs.memoryListPresentation().groupingMode == .byScope)
    }

    @Test("NoteStore encrypts category tree at rest, hydrates notes by ID, and round-trips through backup")
    func encryptedNoteCategoriesHydrationAndBackup() async throws {
        let cipher = makeTestCipher(scope: "work")
        let sourceDB = try makeSpaceQueue(cipher: cipher)
        let store = NoteStore(databaseQueue: sourceDB, cipher: cipher)

        let activeNote = try await store.save(WorkNote(title: "Secret Project Note"))
        var archivedDraft = WorkNote(title: "Old Archived Note")
        archivedDraft.archived = true
        let archivedNote = try await store.save(archivedDraft)

        let updatedTree = try await store.mutateCategoryTree { tree in
            let cat = try tree.createCategory(name: "Confidential Board")
            try tree.assignMany([activeNote.id.uuidString, archivedNote.id.uuidString], to: cat.id, for: .notes)
        }
        #expect(updatedTree.categories.map(\.name) == ["Confidential Board"])

        // Raw stored bytes in product_preferences must NOT contain plaintext category name
        let rawStored = try await sourceDB.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT value FROM product_preferences WHERE key = ?",
                arguments: [LogicalCategoryDomain.notes.categoriesPreferenceKey]
            )
        }
        #expect(rawStored != nil)
        if let rawStored {
            let text = String(decoding: rawStored, as: UTF8.self)
            #expect(!text.contains("Confidential Board"))
        }

        // NoteStore transparently decrypts categories & hydrates specific IDs
        let reloadedTree = try await store.categoryTree()
        #expect(reloadedTree == updatedTree)
        let activeIDs = try await store.allIDs(archived: false)
        let archivedIDs = try await store.allIDs(archived: true)
        #expect(activeIDs == [activeNote.id])
        #expect(archivedIDs == [archivedNote.id])

        let hydrated = try await store.notes(ids: [activeNote.id, archivedNote.id], archived: false)
        #expect(hydrated.notes.map(\.id) == [activeNote.id])

        // Backup export -> portable plaintext -> restore into new encrypted DB -> re-sealed with target key
        let exporter = SpaceDatabaseBackupStore(queue: sourceDB, space: "work", noteCipher: cipher)
        let archive = try await exporter.export()

        let destCipher = NoteContentCipher(key: Data(repeating: 0x99, count: 32), scope: "work")
        let destDB = try makeSpaceQueue(cipher: destCipher)
        let importer = SpaceDatabaseBackupStore(queue: destDB, space: "work", noteCipher: destCipher)
        let plan = try await importer.plan(archive, sourceSpace: "work")
        let observed = try await importer.apply(plan) { _ in }
        try await importer.verify(observed)

        let destStore = NoteStore(databaseQueue: destDB, cipher: destCipher)
        let restoredTree = try await destStore.categoryTree()
        #expect(restoredTree == updatedTree)

        let destRaw = try await destDB.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT value FROM product_preferences WHERE key = ?",
                arguments: [LogicalCategoryDomain.notes.categoriesPreferenceKey]
            )
        }
        #expect(destRaw != nil)
        if let destRaw {
            #expect(!String(decoding: destRaw, as: UTF8.self).contains("Confidential Board"))
        }
    }

    @Test("Drag payload codec isolates both domain and space")
    func dragPayloadIsolation() {
        let workAgents = LogicalCategoryDragCodec(domain: .agents, space: .work)
        let personalAgents = LogicalCategoryDragCodec(domain: .agents, space: .personal)
        let workNotes = LogicalCategoryDragCodec(domain: .notes, space: .work)

        let id = UUID()
        let encodedItem = workAgents.encodeItem(id.uuidString)
        let encodedCategory = workAgents.encodeCategory(id)

        #expect(workAgents.decode(encodedItem) == .item(id.uuidString))
        #expect(workAgents.decode(encodedCategory) == .category(id))
        #expect(personalAgents.decode(encodedItem) == nil)
        #expect(personalAgents.decode(encodedCategory) == nil)
        #expect(workNotes.decode(encodedItem) == nil)
        #expect(workNotes.decode(encodedCategory) == nil)
    }
}
