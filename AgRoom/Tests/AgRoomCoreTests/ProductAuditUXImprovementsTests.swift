import Foundation
import GRDB
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Product UX Audit Improvements", .serialized)
struct ProductAuditUXImprovementsTests {
    @Test("ChatErrorKind deterministically classifies structured runtime errors regardless of UI locale")
    func errorClassificationCoversKeyFailures() {
        #expect(ChatErrorKind.classify(BudgetError.tokensExhausted) == .budgetExceeded)
        #expect(ChatErrorKind.classify(LLMError.networkError(statusCode: 401, message: "invalid_api_key")) == .providerAuth)
        #expect(ChatErrorKind.classify(LLMError.networkError(statusCode: 403, message: "forbidden")) == .providerAuth)
        #expect(ChatErrorKind.classify(LLMError.networkError(statusCode: 429, message: "rate limit exceeded")) == .rateLimited)
        #expect(ChatErrorKind.classify(LLMError.rateLimited) == .rateLimited)
        #expect(ChatErrorKind.classify(LLMError.networkError(statusCode: 400, message: "maximum context length exceeded")) == .contextOverflow)
        #expect(ChatErrorKind.classify(LLMError.contextBudgetExceeded) == .contextOverflow)
        #expect(ChatErrorKind.classify(LLMError.invalidAPIKey) == .providerAuth)
        #expect(ChatErrorKind.classify(TaskDataPolicyError.localModelRequired) == .localPolicyMismatch)
        #expect(ChatErrorKind.classify(LLMError.streamStalled(seconds: 60)) == .network)
    }

    @Test("ChatMessage and AnswerVariation decode legacy JSON without errorKind or references and round-trip new fields")
    func chatMessageCodableBackwardCompatibility() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "role": "assistant",
          "content": "Legacy reply",
          "timestamp": 1000
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: legacyJSON)
        #expect(decoded.errorKind == nil)
        #expect(decoded.references == nil)

        let ref = ChatMessageReference(
            kind: "knowledge",
            title: "Design Doc",
            content: "Line A\nLine B",
            truncated: true,
            sourceID: "doc-1"
        )
        let modern = ChatMessage(
            role: .user,
            content: "Summarize this",
            errorKind: .rateLimited,
            references: [ref]
        )
        let data = try JSONEncoder().encode(modern)
        let roundTripped = try JSONDecoder().decode(ChatMessage.self, from: data)
        #expect(roundTripped.references == [ref])
        #expect(roundTripped.errorKind == ChatErrorKind.rateLimited)
    }

    @Test("TeamPlan sourceSessionID preserves backward compatibility when absent in legacy JSON")
    func teamPlanSourceSessionIDCodable() throws {
        let sessionID = UUID()
        var plan = TeamPlan(
            goal: "Audit report",
            subtasks: [TeamSubtask(title: "Step 1", objective: "Collect facts")]
        )
        plan.sourceSessionID = sessionID
        let encoded = try JSONEncoder().encode(plan)
        let decoded = try JSONDecoder().decode(TeamPlan.self, from: encoded)
        #expect(decoded.sourceSessionID == sessionID)

        // Strip sourceSessionID to simulate legacy persisted JSON
        var dict = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        dict.removeValue(forKey: "sourceSessionID")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacyDecoded = try JSONDecoder().decode(TeamPlan.self, from: legacyData)
        #expect(legacyDecoded.sourceSessionID == nil)
        #expect(legacyDecoded.goal == "Audit report")
    }

    @Test("Starter agent templates create three enabled roles isolated to the target space")
    func starterAgentTemplatesAndSpaceIsolation() async throws {
        let personalDB = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(personalDB)
        let workDB = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(workDB)

        let personalService = AgentService(databaseQueue: personalDB)
        let workService = AgentService(databaseQueue: workDB)

        #expect(AgentStarterTemplate.starterTeam.count == 3)
        for template in AgentStarterTemplate.starterTeam {
            let agent = template.makeAgent(
                localizedName: template.id,
                localizedDescription: template.descriptionKey
            )
            try await workService.save(agent)
        }

        let workAgents = try await workService.getAll()
        let personalAgents = try await personalService.getAll()
        #expect(workAgents.count == 3)
        #expect(workAgents.allSatisfy { $0.isEnabled })
        #expect(personalAgents.isEmpty)
    }

    @Test("TeamWriteApprovalCard computes accurate diff line counts and countdown labels")
    @MainActor
    func teamWriteApprovalCardHelpers() {
        let sampleDiff = """
        --- a/README.md
        +++ b/README.md
        @@ -1,2 +1,3 @@
         unchanged
        -old line
        +new line 1
        +new line 2
        """
        let counts = TeamWriteApprovalCard.diffLineCounts(sampleDiff)
        #expect(counts.added == 2)
        #expect(counts.removed == 1)

        #expect(TeamWriteApprovalCard.formattedCountdown(125) == "2:05")
        #expect(TeamWriteApprovalCard.formattedCountdown(5) == "0:05")
        #expect(TeamWriteApprovalCard.formattedCountdown(-4) == "0:00")
    }

    @Test("All 7 supported UI languages contain every newly added product UX localization key")
    func allSevenLocalesContainNewUXKeys() throws {
        let requiredKeys = [
            "onboarding.space_isolation_hint",
            "onboarding.provider.quick_connect_and_test",
            "product.setup.check.no_file_steps",
            "workspace.settings.title",
            "search.space.toolbar_short",
            "filter.reset",
            "permissions.effective.summary",
            "chat.permission.preset.section_numbered",
            "permissions.data.section_numbered",
            "goal.composer.disabled.reference",
            "goal.composer.disabled.arrange",
            "team.approval.badge.rollbackable",
            "team.approval.expiring_soon",
            "team.approval.countdown_help",
            "chat.context.omitted_badge",
            "chat.live.thinking",
            "chat.error.action.switch_model",
            "agents.starter.import",
            "agents.starter.researcher.name",
            "agents.starter.researcher.desc",
            "agents.starter.reviewer.name",
            "agents.starter.reviewer.desc",
            "agents.starter.writer.name",
            "agents.starter.writer.desc",
            "team.arrange.advanced",
            "team.verifying.live",
            "team.open_source_chat",
            "team.artifacts.continue_in_chat",
            "team.artifacts.saved_to_note",
            "product.artifact.save_to_note",
            "files.tab.workspace",
            "files.tab.artifacts",
            "product.tasks.follow_up.short_prompt",
            "product.tasks.view_formatted",
            "product.tasks.view_raw",
            "chat.confirm.badge.delete",
            "chat.confirm.badge.create",
            "chat.confirm.badge.move",
            "chat.confirm.badge.copy",
            "chat.confirm.badge.mkdir",
            "chat.confirm.badge.hard",
            "settings.section.global",
            "settings.section.current_space",
            "settings.provider.pricing.title",
            "settings.provider.pricing.desc",
            "settings.provider.pricing.open",
        ]
        let languages = ["ar", "en", "es", "fr", "ru", "zh-Hans", "zh-Hant"]
        let resourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AgRoomCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AgRoom
            .appendingPathComponent("Sources/AgRoomUI/Resources", isDirectory: true)
        for lang in languages {
            let url = resourcesDir.appendingPathComponent("\(lang).lproj/Localizable.strings")
            let dict = try #require(NSDictionary(contentsOf: url) as? [String: String], "Failed to parse \(url.path)")
            for key in requiredKeys {
                let value = dict[key]
                #expect(value != nil && !(value?.isEmpty ?? true), "Missing key '\(key)' in \(lang).lproj")
            }
        }
    }

    @Test("JobIndicatorView routes directly to the highest-priority actionable destination")
    @MainActor
    func jobIndicatorSmartDestinationRouting() {
        let onlyTeam = JobIndicatorView.initialDestination(pendingTeamApprovals: 2, otherAttentionCount: 0, activeCount: 0)
        #expect(onlyTeam.tab == .collaboration && onlyTeam.group == nil)

        let mixedAttention = JobIndicatorView.initialDestination(pendingTeamApprovals: 1, otherAttentionCount: 1, activeCount: 1)
        #expect(mixedAttention.tab == .tasks && mixedAttention.group == .attention)

        let onlyChatAttention = JobIndicatorView.initialDestination(pendingTeamApprovals: 0, otherAttentionCount: 3, activeCount: 0)
        #expect(onlyChatAttention.tab == .tasks && onlyChatAttention.group == .attention)

        let onlyActive = JobIndicatorView.initialDestination(pendingTeamApprovals: 0, otherAttentionCount: 0, activeCount: 2)
        #expect(onlyActive.tab == .tasks && onlyActive.group == .active)

        let idle = JobIndicatorView.initialDestination(pendingTeamApprovals: 0, otherAttentionCount: 0, activeCount: 0)
        #expect(idle.tab == .tasks && idle.group == nil)
    }

    @Test("ConfirmationCard disables default Return approval for hard confirmations and file deletions")
    @MainActor
    func confirmationCardDisablesDefaultReturnForHighRisk() {
        #expect(ConfirmationCard.allowsDefaultReturnApproval(isHard: true, previewKind: nil) == false)
        #expect(ConfirmationCard.allowsDefaultReturnApproval(isHard: true, previewKind: .create) == false)
        #expect(ConfirmationCard.allowsDefaultReturnApproval(isHard: false, previewKind: .delete) == false)
        #expect(ConfirmationCard.allowsDefaultReturnApproval(isHard: false, previewKind: .create) == true)
        #expect(ConfirmationCard.allowsDefaultReturnApproval(isHard: false, previewKind: .overwrite) == true)
    }

    @Test("ScheduledResultText.reference produces a structured reference chip with bounded excerpt")
    @MainActor
    func scheduledResultReferenceChip() {
        var run = ScheduledRun(
            taskID: UUID(),
            taskName: "Morning Digest",
            trigger: .manual,
            scheduledFor: Date(),
            status: .succeeded
        )
        run.outputText = String(repeating: "Line content.\n", count: 2_000)

        let result = ScheduledResultText.reference(run, report: false)
        #expect(!result.prompt.contains("> "))
        #expect(result.reference.kind == "scheduled")
        #expect(result.reference.title == "Morning Digest")
        #expect(result.reference.truncated == true)
        #expect(result.reference.content.count == 16_000)
        #expect(result.reference.sourceID == run.id.uuidString)
    }

    @Test("ProductTaskDetailView parses formatted Markdown results and skips oversized inputs safely")
    @MainActor
    func taskDetailMarkdownFormatting() {
        let parsed = ProductTaskDetailView.markdownAttributedText("**Summary**: ready")
        #expect(parsed != nil)
        #expect(String(parsed!.characters) == "Summary: ready")

        let huge = String(repeating: "a", count: 45_000)
        #expect(ProductTaskDetailView.markdownAttributedText(huge) == nil)
    }

    @Test("Round 3 UX localization keys exist across all 7 languages")
    func round3LocalizationKeysPresentAcrossAllLanguages() throws {
        let requiredKeys = [
            "workspace.reauthorize.short",
            "search.space.commands.hint",
            "permissions.pending.open_tasks",
            "permissions.records.filter.label",
            "permissions.records.filter.all",
            "permissions.records.filter.approved",
            "permissions.records.filter.rejected",
            "permissions.records.filter.other",
            "permissions.records.search",
            "permissions.records.filter.empty",
            "product.edits.inline_preview",
            "goal.filter.label",
            "goal.filter.all",
            "goal.filter.active",
            "goal.filter.awaitingReview",
            "goal.filter.finished",
            "goal.filter.empty",
            "db.sql.ask_in_chat",
            "db.sql.export_csv",
            "db.sql.exported_csv",
            "db.sql.save_note",
            "skills.validation.menu",
            "skills.editor.try_in_chat",
            "skills.workspace.rebind",
            "apps.templates.gallery",
            "apps.templates.gallery.subtitle",
            "apps.templates.browse_all",
            "memory.filters.button",
            "memory.filters.title",
            "memory.filters.category",
            "memory.filters.status",
            "memory.filters.grouping",
            "memory.filters.reset",
            "memory.health.duplicates.disable_all",
            "memory.health.duplicates.disable_all.title",
            "memory.health.duplicates.disable_all.confirm",
            "memory.health.duplicates.disable_all.message",
            "product.price.hide_editor",
            "product.price.unknown.fix",
            "product.price.missing.badge",
            "product.cost.budget.button",
            "product.cost.budget.title",
            "product.cost.budget.help",
            "product.cost.budget.placeholder",
            "product.cost.budget.clear",
            "product.cost.budget.progress",
            "product.cost.budget.exceeded",
        ]
        let languages = ["ar", "en", "es", "fr", "ru", "zh-Hans", "zh-Hant"]
        let resourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AgRoomUI/Resources", isDirectory: true)
        for lang in languages {
            let url = resourcesDir.appendingPathComponent("\(lang).lproj/Localizable.strings")
            let dict = try #require(NSDictionary(contentsOf: url) as? [String: String], "Failed to parse \(url.path)")
            for key in requiredKeys {
                let value = dict[key]
                #expect(value != nil && !(value?.isEmpty ?? true), "Missing key '\(key)' in \(lang).lproj")
            }
        }
    }

    @Test("FileChangePreviewBuilder.textDiffSummary counts added and removed lines for edits and new files")
    func textDiffSummaryLineCounts() {
        let overwrite = FileChangePreviewBuilder.textDiffSummary(old: "line1\nline2\nline3\n", new: "line1\nline2-mod\nline3\nline4\n")
        #expect(overwrite.added == 2)
        #expect(overwrite.removed == 1)
        #expect(overwrite.diff != nil)

        let created = FileChangePreviewBuilder.textDiffSummary(old: nil, new: "a\nb\nc")
        #expect(created.added == 3)
        #expect(created.removed == 0)
        #expect(created.diff == nil)
    }

    @Test("TeamWriteChangesInlineCard shortens shared directory prefixes cleanly")
    @MainActor
    func teamWriteDisplayPathShortening() {
        let paths = [
            "/Users/demo/project/src/App.swift",
            "/Users/demo/project/src/Models/User.swift"
        ]
        #expect(TeamWriteChangesInlineCard.displayPath(for: paths[0], allPaths: paths) == "App.swift")
        #expect(TeamWriteChangesInlineCard.displayPath(for: paths[1], allPaths: paths) == "Models/User.swift")
        #expect(TeamWriteChangesInlineCard.displayPath(for: "/a/b/c/d/File.md", allPaths: ["/a/b/c/d/File.md"]) == "c/d/File.md")
    }

    @Test("GoalsPanel status filter groups goals cleanly and SpaceSearchView keeps empty actions concise")
    @MainActor
    func goalsFilterAndSearchEmptyActions() {
        #expect(GoalsPanel.StatusFilter.active.matches(.running))
        #expect(GoalsPanel.StatusFilter.active.matches(.paused))
        #expect(!GoalsPanel.StatusFilter.active.matches(.awaitingReview))
        #expect(GoalsPanel.StatusFilter.awaitingReview.matches(.awaitingReview))
        #expect(GoalsPanel.StatusFilter.finished.matches(.succeeded))
        #expect(GoalsPanel.StatusFilter.finished.matches(.cancelled))
        #expect(!GoalsPanel.StatusFilter.finished.matches(.running))

        #expect(SpaceSearchView.emptyPrimaryActions == [.newChat, .taskCenter, .artifactLibrary])
        #expect(DraftReferenceChip.iconName(for: "skill") == "wand.and.stars")
        #expect(DraftReferenceChip.iconName(for: "database") == "cylinder.split.1x2")
        #expect(DraftReferenceChip.iconName(for: "trace") == "list.bullet.rectangle")
        #expect(DraftReferenceChip.iconName(for: "memory") == "brain.head.profile")
        #expect(ProductCostView.budgetAmountKey(for: .personal) != ProductCostView.budgetAmountKey(for: .work))
    }

    @Test("JobIndicatorView surfaces attention count alongside active tasks instead of masking it")
    @MainActor
    func jobIndicatorNeverMasksAttentionDuringActiveRuns() {
        #expect(JobIndicatorView.indicatorDisplay(activeCount: 2, attentionCount: 3) == .activeAndAttention(active: 2, attention: 3))
        #expect(JobIndicatorView.indicatorDisplay(activeCount: 2, attentionCount: 0) == .activeOnly(2))
        #expect(JobIndicatorView.indicatorDisplay(activeCount: 0, attentionCount: 1) == .attentionOnly(1))
        #expect(JobIndicatorView.indicatorDisplay(activeCount: 0, attentionCount: 0) == .idle)
    }

    @Test("Goal mode blocks submission when pending reference chips exist so references are never silently dropped")
    @MainActor
    func goalModeBlocksPendingReferences() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: db))
        let model = ChatViewModel(hub: hub, space: .work, observeHostServices: false)
        await model.load()

        model.setGoalComposerEnabled(true)
        model.inputText = "Organize quarterly report"
        #expect(model.canSubmitComposerGoal == true)

        let ref = ChatMessageReference(kind: "knowledge", title: "Q3 Notes", content: "Facts", truncated: false)
        model.addReferences([ref])
        #expect(model.canSubmitComposerGoal == false)

        model.sendGoalFromComposer()
        #expect(model.errorMessage == L.string("goal.composer.references"))
        #expect(model.pendingReferences == [ref])

        model.pendingReferences.removeAll()
        #expect(model.canSubmitComposerGoal == true)
    }

    @Test("Artifact mini-app eligibility, QuickCapture modes, and PermissionPopover data policy metadata stay consistent")
    @MainActor
    func round4AuditHelpersAndBoundaries() {
        let csv = TaskArtifact(path: "/tmp/budget.csv", byteCount: 120, sourceTool: "files_write")
        let md = TaskArtifact(path: "/tmp/plan.md", byteCount: 200, sourceTool: "files_write")
        let png = TaskArtifact(path: "/tmp/chart.png", byteCount: 4000, sourceTool: "files_write")
        #expect(ArtifactLibraryView.supportsMiniAppGeneration(csv))
        #expect(ArtifactLibraryView.supportsMiniAppGeneration(md))
        #expect(!ArtifactLibraryView.supportsMiniAppGeneration(png))

        #expect(QuickCaptureMode.panelModes == [.ask, .note])
        for policy in TaskDataPolicy.allCases {
            #expect(!PermissionPopover.dataPolicyIcon(policy).isEmpty)
            let key = policy == .modelOnly ? "configuredModelOnly" : policy.rawValue
            #expect(PermissionPopover.dataPolicyDescriptionKey(policy) == "permissions.data.\(key).desc")
        }
    }

    @Test("Round 4 comprehensive product audit localization keys exist across all 7 languages")
    func round4LocalizationKeysPresentAcrossAllLanguages() throws {
        let requiredKeys = [
            "goal.composer.references",
            "goal.composer.clear_references",
            "goal.composer.arrangement_paused",
            "product.task.retry.ref_title",
            "product.task.retry.short_prompt",
            "chat.inspector.show",
            "chat.inspector.hide",
            "chat.question.focus_label",
            "chat.blocking.queue_title",
            "team.approval.queue_total",
            "onboarding.start_chat_directly",
            "agents.starter.import_and_enable",
            "scheduled.editor.readonly_scope_note",
            "scheduled.editor.save_and_enable",
            "permissions.data.configuredServices.desc",
            "permissions.data.configuredModelOnly.desc",
            "permissions.data.localOnly.desc",
            "permissions.data.local_remote_conflict",
            "project.unsaved_changes",
            "files.system_dir.files",
            "files.system_dir.default_chat",
            "files.system_dir.workspace",
            "files.system_dir.privatespace",
            "memory.action.quote_in_chat",
            "chat.action.create_app.short_prompt",
            "team.progress.stage_count",
            "chat.overview.folders_count",
            "chat.overview.memory_count",
        ]
        let languages = ["ar", "en", "es", "fr", "ru", "zh-Hans", "zh-Hant"]
        let resourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AgRoomUI/Resources", isDirectory: true)
        for lang in languages {
            let url = resourcesDir.appendingPathComponent("\(lang).lproj/Localizable.strings")
            let dict = try #require(NSDictionary(contentsOf: url) as? [String: String], "Failed to parse \(url.path)")
            for key in requiredKeys {
                let value = dict[key]
                #expect(value != nil && !(value?.isEmpty ?? true), "Missing key '\(key)' in \(lang).lproj")
            }
        }
    }

    @Test("Round 5 TaskCenter tabs, Usage sidebar consolidation, BrowserApproval risk tiering, and reference icons")
    @MainActor
    func round5AuditStructuralGuarantees() {
        #expect(TaskCenterPanel.CenterTab.panelTabs == [.tasks, .collaboration, .goals])
        #expect(UsageSection.sidebarCases == [.overview, .models, .sessions])
        #expect(UsageSection.allCases.count == 5)

        #expect(BrowserApprovalCard.isHighRiskReason("browser_fill"))
        #expect(BrowserApprovalCard.isHighRiskReason("browser_action"))
        #expect(!BrowserApprovalCard.isHighRiskReason("browser_navigation"))
        #expect(!BrowserApprovalCard.isHighRiskReason("browser_query"))

        #expect(DraftReferenceChip.iconName(for: "web") == "globe")
        #expect(DraftReferenceChip.iconName(for: "discussion") == "bubble.left.and.bubble.right")
        #expect(DraftReferenceChip.iconName(for: "app") == "square.grid.3x3")
    }

    @Test("Round 5 deep product audit localization keys exist across all 7 languages")
    func round5LocalizationKeysPresentAcrossAllLanguages() throws {
        let requiredKeys = [
            "team.search.placeholder",
            "team.filter.all",
            "team.filter.pendingApproval",
            "team.filter.running",
            "team.filter.failed",
            "team.filter.completed",
            "browser.approval.badge.browser",
            "permissions.pending.question",
            "daemon.blocker.goal",
            "daemon.blocker.remote_mcp",
            "daemon.blocker.tool_batch",
            "daemon.blocker.waiting_user",
            "daemon.blocker.attachments",
            "daemon.blocker.saving",
            "daemon.blocker.active",
            "daemon.live.handoff_ready",
            "daemon.live.foreground_only",
            "goal.foreground_only_notice",
            "chat.action.save_menu",
            "chat.action.save_menu.help",
            "mail.find.toggle",
            "browser.action.quote_in_chat",
            "chat.context.presend.warning",
            "apps.window.refine_with_ai",
            "apps.window.refine_with_ai.help",
            "apps.template.section.examples",
            "usage.attribution.title",
            "usage.attribution.subtitle",
            "usage.attribution.calls",
            "usage.session.open",
        ]
        let languages = ["ar", "en", "es", "fr", "ru", "zh-Hans", "zh-Hant"]
        let resourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AgRoomUI/Resources", isDirectory: true)
        for lang in languages {
            let url = resourcesDir.appendingPathComponent("\(lang).lproj/Localizable.strings")
            let dict = try #require(NSDictionary(contentsOf: url) as? [String: String], "Failed to parse \(url.path)")
            for key in requiredKeys {
                let value = dict[key]
                #expect(value != nil && !(value?.isEmpty ?? true), "Missing key '\(key)' in \(lang).lproj")
            }
        }
    }
}
