import AppKit
import Foundation
import GRDB
import SwiftUI
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Auxiliary provider role routing", .serialized, .appKitHost)
struct ProductExperienceOptimizationTests {
    private func makeGlobalDatabase() throws -> DatabaseQueue {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareGlobal(db)
        return db
    }

    @Test("Auxiliary provider resolves explicitly selected enabled model and falls back when unset or disabled")
    func auxiliaryResolutionAndFallback() async throws {
        let previous = ProviderConfigService.auxiliaryProviderID
        defer { ProviderConfigService.setAuxiliaryProviderID(previous) }

        let db = try makeGlobalDatabase()
        let service = ProviderConfigService(databaseQueue: db)

        let primary = LLMProviderConfig(
            name: "Primary",
            endpoint: "https://primary.invalid/v1/chat/completions",
            model: "reasoning-pro",
            isEnabled: true
        )
        var fast = LLMProviderConfig(
            name: "Fast Helper",
            endpoint: "https://helper.invalid/v1/chat/completions",
            model: "fast-mini",
            isEnabled: true
        )
        try await service.save(primary, apiKey: nil)
        try await service.save(fast, apiKey: nil)

        // Unset: falls back to active primary provider.
        ProviderConfigService.setAuxiliaryProviderID(nil)
        #expect(try await service.explicitAuxiliaryConfiguration() == nil)
        let fallback = try await service.auxiliaryConfiguration()
        #expect(fallback?.id == primary.id)

        // Explicitly set to fast helper: resolves fast helper.
        ProviderConfigService.setAuxiliaryProviderID(fast.id)
        let explicit = try await service.explicitAuxiliaryConfiguration()
        #expect(explicit?.id == fast.id)
        let resolved = try await service.auxiliaryConfiguration()
        #expect(resolved?.id == fast.id)

        // Disabled auxiliary provider: falls back cleanly to primary.
        fast.isEnabled = false
        try await service.save(fast, apiKey: nil)
        #expect(try await service.explicitAuxiliaryConfiguration() == nil)
        let afterDisable = try await service.auxiliaryConfiguration()
        #expect(afterDisable?.id == primary.id)
    }

    @Test("Explicit auxiliary provider still rejects remote endpoints under localOnly session data policy")
    @MainActor
    func auxiliaryHonorsLocalOnlyPolicy() async throws {
        let previous = ProviderConfigService.auxiliaryProviderID
        defer { ProviderConfigService.setAuxiliaryProviderID(previous) }

        let globalDB = try makeGlobalDatabase()
        let personalDB = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(personalDB)

        let providerService = ProviderConfigService(databaseQueue: globalDB)
        let remoteHelper = LLMProviderConfig(
            name: "Remote Helper",
            endpoint: "https://remote-helper.invalid/v1/chat/completions",
            model: "fast-mini",
            isEnabled: true
        )
        try await providerService.save(remoteHelper, apiKey: nil)
        ProviderConfigService.setAuxiliaryProviderID(remoteHelper.id)

        let spaceStore = SpaceStore(space: .personal, databaseQueue: personalDB)
        let hub = Hub(spaceStore: spaceStore, providerService: providerService)
        let scope = hub.scope(for: .personal)

        await #expect(throws: TaskDataPolicyError.self) {
            _ = try await scope.makeAuxiliaryProvider(
                source: "conversation-title",
                dataPolicy: .localOnly
            )
        }
    }

    @Test("Unified slash suggestions include snippets, skills, workflows and commands without duplicate overlays")
    @MainActor
    func unifiedSlashSuggestions() {
        let snippets = [ChatPromptSnippet(trigger: "sum", title: "Weekly Summary", content: "Summarize this week")]
        let skills = [Skill(name: "summary-helper", alias: "周报总结", description: "Build summary", content: "# Skill")]

        let allItems = ComposerSlashCommandSuggestions.matches(
            "/",
            snippets: snippets,
            skills: skills,
            includeWorkflows: true
        ) { $0.rawValue }

        #expect(allItems.contains { if case .snippet = $0 { return true }; return false })
        #expect(allItems.contains { if case .skill(let name, _) = $0 { return name == "summary-helper" }; return false })
        #expect(allItems.contains { if case .workflow = $0 { return true }; return false })
        #expect(allItems.contains { if case .command = $0 { return true }; return false })

        let filtered = ComposerSlashCommandSuggestions.matches(
            "/sum",
            snippets: snippets,
            skills: skills,
            includeWorkflows: true
        ) { $0.rawValue }

        #expect(filtered.contains { if case .snippet(let s) = $0 { return s.trigger == "sum" }; return false })
        #expect(filtered.contains { if case .skill(let name, _) = $0 { return name == "summary-helper" }; return false })
    }

    @Test("Agent display label omits UUID suffix unless display names collide")
    @MainActor
    func agentDisplayLabelCollisionRule() {
        let unique = Agent(name: "Researcher")
        let dupA = Agent(name: "Reviewer")
        let dupB = Agent(name: "Reviewer")
        let catalog = [unique, dupA, dupB]

        #expect(ArrangementCatalog.agentDisplayLabel(unique, among: catalog) == "Researcher")
        #expect(ArrangementCatalog.agentDisplayLabel(dupA, among: catalog).contains(String(dupA.id.uuidString.prefix(8))))
        #expect(ArrangementCatalog.agentDisplayLabel(dupB, among: catalog).contains(String(dupB.id.uuidString.prefix(8))))
    }

    @Test("QuickCapturePanel disables SwiftUI window sizing to avoid borderless NSPanel layout recursion")
    @MainActor
    func quickCapturePanelAvoidsWindowSizingRecursion() throws {
        _ = NSApplication.shared
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: db))
        let controller = QuickCapturePanelController.shared
        defer { controller.close() }

        controller.show(hub: hub, initialText: "Quick check", initialMode: .ask, onOpenMainWindow: {})
        let panel = try #require(controller.hostedPanel)
        #expect(panel.contentViewController == nil)
        #expect(panel.isReleasedWhenClosed == false)

        let hostingView = try #require(panel.contentView as? NSHostingView<AnyView>)
        #expect(hostingView.sizingOptions.isEmpty)
        #expect(panel.contentRect(forFrameRect: panel.frame).size == QuickCapturePanelController.panelSize)

        for _ in 0..<3 {
            panel.layoutIfNeeded()
            panel.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        #expect(panel.contentRect(forFrameRect: panel.frame).size == QuickCapturePanelController.panelSize)

        // Re-showing updates rootView in place without recreating a preferredContentSize controller.
        controller.show(hub: hub, initialText: "", initialMode: .note, onOpenMainWindow: {})
        #expect(controller.hostedPanel === panel)
        #expect(panel.contentViewController == nil)
        #expect((panel.contentView as? NSHostingView<AnyView>)?.sizingOptions.isEmpty == true)
    }

    @Test("QuickCapture image-only note uses a non-empty fallback title and saves cleanly")
    @MainActor
    func quickCaptureImageOnlyNoteSavesCleanly() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let store = NoteStore(databaseQueue: db)

        let fallbackTitle = QuickCaptureBarView.resolvedImageTitle("   ")
        #expect(!fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(QuickCaptureBarView.resolvedImageTitle("whiteboard") == "whiteboard")

        let pngStub = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let saved = try await store.createQuickNote(
            text: "",
            image: pngStub,
            imageName: "clipboard.png",
            imageTitle: fallbackTitle
        )
        #expect(saved.title == fallbackTitle)
        let attachments = try await store.media(noteID: saved.id)
        #expect(attachments.count == 1)
        #expect(attachments.first?.name == "clipboard.png")
    }

    @Test("ArtifactLibraryHandoff reads retained immutable snapshot even after source file is removed")
    @MainActor
    func artifactHandoffUsesRetainedSnapshotAfterSourceDeletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgRoomArtifactHandoff-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let store = TaskArtifactStore(databaseQueue: db, space: .work, previewRoot: root.appendingPathComponent("previews"))

        let sourceFile = root.appendingPathComponent("report.md")
        try Data("# Snapshot Title\n\nVerified immutable content.".utf8).write(to: sourceFile)

        let recorded = try await store.capture(
            sourceFile,
            root: root,
            logicalPath: "report.md",
            origin: .init(space: .work, sessionID: UUID(), runID: UUID(), workspaceID: nil, operationID: "op-1", tool: "files_write")
        )
        let versionID = try #require(recorded.versionID)
        let version = try #require(try await store.version(id: versionID, includeHidden: true))

        // Delete the original workspace file: handoff must still read the retained snapshot, not fall back to a path string.
        try FileManager.default.removeItem(at: sourceFile)

        let draft = try await ArtifactLibraryHandoff.makeKnowledgeDraft(record: version, store: store)
        #expect(draft.title == "report.md")
        #expect(draft.content.contains("Verified immutable content."))
        #expect(!draft.content.contains(sourceFile.path))
    }

    @Test("TeamApprovalRequest carries session attribution and ChatViewModel marks that session as awaiting approval")
    @MainActor
    func teamApprovalSessionAttributionMarksSidebarSession() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: db))
        let viewModel = ChatViewModel(hub: hub, space: .work, observeHostServices: false)

        let sessionID = UUID()
        let otherSessionID = UUID()
        let request = TeamApprovalRequest(
            space: AppSpace.work.rawValue,
            taskID: UUID(),
            taskGoal: "Review architecture doc",
            subtaskID: UUID(),
            subtaskTitle: "Write summary",
            path: "/tmp/summary.md",
            oldContent: nil,
            newContent: "# Summary",
            sessionID: sessionID
        )
        #expect(request.sessionID == sessionID)

        viewModel.pendingTeamApprovalSessionIDs = Set([request].compactMap(\.sessionID))
        #expect(viewModel.isAwaitingApproval(sessionID))
        #expect(!viewModel.isAwaitingApproval(otherSessionID))
    }

    @Test("快速采集延迟回执只确认原版本，切换回来和重新打开均失效")
    @MainActor
    func quickCaptureTickets() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let store = NoteStore(databaseQueue: db)
        let controller = QuickCapturePanelController.shared
        defer {
            controller.clearDraft(for: .work)
            controller.clearDraft(for: .personal)
        }
        var draft = QuickCapturePanelController.SavedDraft(mode: .note, text: "first", attachedFiles: [],
            pastedImageData: nil, pastedImageName: "", appendToActiveSession: true)
        controller.saveDraft(draft, for: .work)
        let old = controller.ticket(for: .work, selection: 0)
        let (ready, release) = AsyncStream<Void>.makeStream()
        let saving = Task { [draft] in
            for await _ in ready { break }
            let note = try await store.createQuickNote(text: draft.text, image: nil, imageName: "", imageTitle: "")
            controller.acknowledge(old)
            return note
        }
        draft.text = "other"
        controller.saveDraft(draft, for: .personal)
        #expect(controller.ticket(for: .personal, selection: 1) != old)
        #expect(controller.ticket(for: .work, selection: 2) != old)
        draft.text = "changed"
        controller.saveDraft(draft, for: .work)
        release.finish()
        let saved = try await saving.value
        #expect(try await store.get(id: saved.id)?.text == "first")
        #expect(controller.savedDraft(for: .work)?.text == "changed")
        #expect(controller.savedDraft(for: .personal)?.text == "other")
        let current = controller.ticket(for: .work, selection: 2)
        controller.close()
        #expect(controller.ticket(for: .work, selection: 2) != current)
        controller.acknowledge(current)
        #expect(controller.savedDraft(for: .work) == nil)
        #expect(controller.savedDraft(for: .personal)?.text == "other")
    }

    @Test("快速粘图拒收、接收和移除只释放本应用生成的图片")
    @MainActor
    func quickCaptureTransferLifecycle() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: db))
        let model = ChatViewModel(hub: hub, space: .work, observeHostServices: false)
        let fm = FileManager.default
        let original = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("original".utf8).write(to: original)
        defer { try? fm.removeItem(at: original) }
        var results: [Bool] = []
        #expect(throws: (any Error).self) {
            _ = try QuickCaptureTransfer(space: .work, image: Data([42]), staging: .init(root: original)) { results.append($0) }
        }
        #expect(results.isEmpty)
        let rejected = try QuickCaptureTransfer(space: .work, image: Data([1])) { results.append($0) }
        let stale = try #require(rejected.image)
        #expect(!rejected.claim(for: .personal))
        rejected.reject()
        rejected.reject()
        #expect(!fm.fileExists(atPath: stale.path))
        let transfer = try QuickCaptureTransfer(space: .work, image: Data([2])) { results.append($0) }
        let paste = try #require(transfer.image)
        #expect(transfer.claim(for: .work))
        #expect(!transfer.claim(for: .work))
        transfer.accept(by: model, files: [original])
        transfer.reject()
        #expect(results == [false, true])
        #expect(model.pendingAttachments == [paste, original])
        #expect(model.managedPastes == [paste])
        #expect(fm.fileExists(atPath: paste.path))
        let run = UUID()
        model.importingURLs[run] = [paste]
        model.pendingAttachments = []
        await model.attachmentPruneTask?.value
        #expect(fm.fileExists(atPath: paste.path))
        model.draftAttachments[run] = [paste]
        model.importingURLs[run] = nil
        await model.attachmentPruneTask?.value
        #expect(fm.fileExists(atPath: paste.path))
        model.importingURLs[run] = [paste]
        model.draftAttachments[run] = nil
        await model.attachmentPruneTask?.value
        #expect(fm.fileExists(atPath: paste.path))
        model.importingURLs[run] = nil
        await model.attachmentPruneTask?.value
        #expect(!fm.fileExists(atPath: paste.path))
        #expect(model.managedPastes.isEmpty)
        #expect(fm.fileExists(atPath: original.path))
    }

    @Test("QuickCapturePanelController retains unsent drafts strictly isolated per space")
    @MainActor
    func quickCaptureRetainsSpaceScopedDraftsIndependently() {
        let controller = QuickCapturePanelController.shared
        defer {
            controller.clearDraft(for: .personal)
            controller.clearDraft(for: .work)
        }
        controller.clearDraft(for: .personal)
        controller.clearDraft(for: .work)

        let workFile = URL(fileURLWithPath: "/tmp/work-spec.md")
        controller.saveDraft(.init(
            mode: .ask,
            text: "Summarize Q4 metrics",
            attachedFiles: [workFile],
            pastedImageData: nil,
            pastedImageName: "",
            appendToActiveSession: true
        ), for: .work)
        controller.saveDraft(.init(
            mode: .note,
            text: "Buy groceries",
            attachedFiles: [],
            pastedImageData: nil,
            pastedImageName: "",
            appendToActiveSession: false
        ), for: .personal)

        #expect(controller.savedDraft(for: .work)?.text == "Summarize Q4 metrics")
        #expect(controller.savedDraft(for: .work)?.attachedFiles == [workFile])
        #expect(controller.savedDraft(for: .personal)?.text == "Buy groceries")
        #expect(controller.savedDraft(for: .personal)?.attachedFiles.isEmpty == true)

        controller.clearDraft(for: .work)
        #expect(controller.savedDraft(for: .work) == nil)
        #expect(controller.savedDraft(for: .personal)?.text == "Buy groceries")
    }

    @Test("MessageBubble.summarizeInvolvedParties coalesces sub-agent inner tool calls into one party summary")
    @MainActor
    func messageBubbleInvolvedPartiesCoalescing() {
        let trace: [DispatcherTraceEntry] = [
            DispatcherTraceEntry(toolName: "agent_xiaotong > project_inspect", argumentsPreview: "{}", resultPreview: "ok", duration: 0.2, succeeded: true),
            DispatcherTraceEntry(toolName: "agent_xiaotong > files_read_range", argumentsPreview: "{}", resultPreview: "ok", duration: 0.1, succeeded: true),
            DispatcherTraceEntry(toolName: "agent_xiaotong > repo_search", argumentsPreview: "{}", resultPreview: "ok", duration: 0.3, succeeded: true),
            DispatcherTraceEntry(toolName: "agent_xiaotong > repo_search", argumentsPreview: "{}", resultPreview: "ok", duration: 0.1, succeeded: true),
            DispatcherTraceEntry(toolName: "agent_xiaotong > failed_tool", argumentsPreview: "{}", resultPreview: "err", duration: 0.1, succeeded: false),
            DispatcherTraceEntry(toolName: "skill_load", argumentsPreview: "{\"name\":\"swift_review\"}", resultPreview: "ok", duration: 0.1, succeeded: true),
            DispatcherTraceEntry(toolName: "skill_load", argumentsPreview: "{\"name\":\"swift_review\"}", resultPreview: "ok", duration: 0.1, succeeded: true)
        ]

        let summaries = MessageBubble.summarizeInvolvedParties(from: trace)
        #expect(summaries.count == 2)
        #expect(summaries[0].party == .agent(toolName: "agent_xiaotong"))
        #expect(summaries[0].callCount == 4)
        #expect(summaries[0].innerTools == ["project_inspect", "files_read_range", "repo_search"])
        #expect(summaries[1].party == .skill(name: "swift_review"))
        #expect(summaries[1].callCount == 2)
    }
}

@MainActor @Test("Question overrides follow adjacent answer versions and tolerate partial history")
func transcriptQuestionOverrides() {
    let first = ChatMessage(role: .user, content: "current")
    let second = ChatMessage(role: .user, content: "next")
    var answer = ChatMessage(role: .assistant, content: "answer")
    answer.variations = [.init(question: "earlier", content: "a"), .init(question: "current", content: "b")]
    #expect(ChatView.displayedQuestionOverrides(in: []).isEmpty)
    #expect(ChatView.displayedQuestionOverrides(in: [answer, first]).isEmpty)
    #expect(ChatView.displayedQuestionOverrides(in: [first, answer, second]) == [first.id: "earlier"])
    #expect(ChatView.displayedQuestionOverrides(in: [first, second, answer]) == [second.id: "earlier"])
    for invalidOrUnchanged in [-1, 1, 2] {
        answer.activeVariationIndex = invalidOrUnchanged
        #expect(ChatView.displayedQuestionOverrides(in: [first, answer]).isEmpty)
    }
    var failed = ChatMessage(role: .error, content: "failed")
    failed.variations = answer.variations
    #expect(ChatView.displayedQuestionOverrides(in: [first, failed]) == [first.id: "earlier"])
}

@MainActor @Test("Turn previews preserve whitespace folding, grapheme boundaries and attachment fallback")
func boundedTurnPreview() {
    let full = String(repeating: "👩🏽‍💻", count: 44)
    let inputs = ["\n\t   ", "  first\t\n  second\u{3000}third  ", full + "\n\n", full + "   next",
                  String(repeating: "字", count: 43) + "\n  one", String(repeating: "e\u{301} ", count: 5000)]
    var session = ChatSession()
    session.messages = inputs.map { content in
        var message = ChatMessage(role: .user, content: content)
        message.attachments = [.init(name: "fallback", path: "example", isImage: false)]
        return message
    }
    let actual = ChatTurnIndex().update(session).map(\.preview)
    let expected = inputs.map { content -> String in
        let folded = content.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if folded.isEmpty { return "fallback" }
        return folded.count > 44 ? String(folded.prefix(44)) + "…" : folded
    }
    #expect(actual == expected)
}

@Test("滚动和助手流式更新复用轮次索引", arguments: [100, 1_000, 5_000])
@MainActor
func turnIndexRebuilds(n: Int) {
    var session = ChatSession()
    session.messages = (0..<n).flatMap {
        [ChatMessage(role: .user, content: "Some question \($0)"), ChatMessage(role: .assistant, content: "response")]
    }
    let index = ChatTurnIndex()
    for _ in 0..<25 {
        let turns = index.update(session)
        #expect(index.owner(of: session.messages.last?.id) == turns.last?.id)
    }
    for _ in 0..<25 {
        session.messages[2*n-1].content += " delta"
        #expect(index.update(session).count == n)
    }
    #expect(index.rebuildCount == 1)
    session.messages.insert(.init(role: .user, content: "earlier"), at: 0)
    #expect(index.update(session).count == n + 1)
    #expect(index.rebuildCount == 2)
    session.messages[1].content = "edited"
    index.invalidate()
    #expect(index.update(session)[1].preview == "edited")
    #expect(index.rebuildCount == 3)
    #expect(index.update(ChatSession()).isEmpty)
    #expect(index.owner(of: session.messages.last?.id) == nil)
}
