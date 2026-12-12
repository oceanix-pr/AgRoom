import AppKit
import Foundation
import GRDB
import SwiftUI
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Rich mail composition", .serialized, .appKitHost)
struct MailRichComposeTests {
    private var image: MailDraftAttachment {
        .init(filename: "logo.png", mimeType: "image/png", data: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j9ZkAAAAASUVORK5CYII=")!, contentID: "logo@example.test")
    }

    @MainActor @Test("Reply and forward retain a complete original while AI remains bounded")
    func completeQuote() async throws {
        let f = try await MailServerDraftTests().fixture()
        let original = MailMessage(accountId: f.account.id, folderId: f.folder.id, uid: 5, messageId: "<long@example.test>", bodyState: .ready)
        try await f.mail.upsertMessages([original])
        let full = String(repeating: "正文", count: 4000) + "TAIL_MARKER"
        try await f.mail.saveBody(.init(messageId: original.id, textBody: full))
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: f.queue))
        for kind in [MailComposeKind.reply, .forward] {
            let model = MailComposeViewModel(draft: .init(accountId: f.account.id, composeKind: kind, sourceMessageId: original.id),
                spaceScope: hub.scope(for: .work), fromDescription: "Synthetic", isAIPanelVisible: false)
            await model.prepareSourceIfNeeded()
            #expect(model.sourceStatus == .ready)
            #expect(model.quotedText.contains("TAIL_MARKER"))
            #expect(model.sourceContext?.body.count == MailAIContextService.defaultBodyCharacterBudget)
            #expect(model.sourceContext?.isTruncated == true)
            model.onWindowClosed()
        }
    }

    @Test("Imported HTML preserves links and supported marks without active content or external image loads")
    func inertHTML() throws {
        let html = "<html><head><style>secret</style></head><body><p><b>Team</b> <a href='https://example.test/?a=1&amp;b=2'>Site</a></p><script>private()</script><img src='https://tracker.test/pixel'><img src='cid:logo%40example.test'><a href='javascript:bad()'>Unsafe</a></body></html>"
        let rich = try MailRichText.html(html, includeImages: true)
        #expect(rich.text.contains("Team Site") && !rich.text.contains("private") && !rich.text.contains("secret"))
        #expect(rich.styles.contains { $0.style.contains(.bold) })
        #expect(rich.styles.contains { $0.link == "https://example.test/?a=1&b=2" })
        #expect(rich.styles.compactMap(\.inlineImageID) == ["logo@example.test"])
        #expect(!rich.styles.contains { $0.link?.hasPrefix("javascript:") == true })
        #expect(MailAIContextService.htmlToText("<p>Open <a href='https://example.test/approve'>approval</a></p>")?.contains("https://example.test/approve") == true)
        #expect(!MailStyleSpan.isValidLink("https://user:pass@example.test/"))
        #expect(!MailStyleSpan.isValidLink("mailto:user@example.test\r\nBcc:other@example.test"))
    }

    @Test("Inline MIME remains readable with independent file attachments and draft decoding")
    func inlineMIME() async throws {
        let f = try await MailServerDraftTests().fixture()
        let logo = image
        let text = "Team \u{FFFC} site"
        let spans: [MailStyleSpan] = [.init(range: NSRange(location: 0, length: 4), style: [.bold, .strikethrough]),
            .init(range: NSRange(location: 5, length: 1), inlineImageID: logo.contentID),
            .init(range: NSRange(location: 7, length: 4), link: "https://example.test")]
        var draft = f.draft; draft.bodyText = text; draft.bodyStyles = spans; draft.quotedText = ""
        draft.attachments = f.draft.attachments + [logo]
        let raw = try MailSmtpAdapter.serializedDraft(draft, account: f.account, messageID: "<rich@example.test>", date: Date())
        let wire = String(decoding: raw, as: UTF8.self)
        #expect(wire.contains("multipart/related") && wire.contains("multipart/alternative") && wire.contains("multipart/mixed"))
        let body = try MailSmtpAdapter.localBody(raw)
        #expect(body.textBody?.contains("[logo.png]") == true)
        #expect(body.htmlBody?.contains("cid:logo@example.test") == true)
        let decoded = try MailSmtpAdapter.decodedDraft(raw, id: draft.id, accountID: draft.accountId)
        #expect(decoded.bodyStyles.contains { $0.inlineImageID == logo.contentID })
        #expect(decoded.bodyStyles.contains { $0.link == "https://example.test" })
        #expect(decoded.attachments.first(where: { $0.contentID == logo.contentID })?.data == logo.data)
        let sent = try #require(try await f.sync.send(draft: draft))
        let metadata = try await f.mail.attachments(messageId: sent.id)
        let inline = try #require(metadata.first { $0.contentId == logo.contentID })
        #expect(inline.isInline && inline.partID == "local:0")
        let recovered = try MailSmtpAdapter.localAttachment(raw, index: 0, filename: logo.filename, mimeType: logo.mimeType)
        #expect(recovered == logo.data)
    }

    @MainActor @Test("Reopened rich signatures replace their own assets and survive backup with their identity")
    func signatureLifecycle() async throws {
        let f = try await MailServerDraftTests().fixture()
        let first = MailComposePreset(kind: .signature, name: "Logo", body: "Alpha \u{FFFC}",
            bodyStyles: [.init(range: NSRange(location: 0, length: 5), style: .bold), .init(range: NSRange(location: 6, length: 1), inlineImageID: image.contentID)], attachments: [image])
        let second = MailComposePreset(kind: .signature, name: "Second", body: "Beta", bodyStyles: [.init(range: NSRange(location: 0, length: 4), link: "https://example.test")])
        var values = MailComposePresets(); values.items = [first, second]; values.defaultSignatures[f.account.id.uuidString] = first.id
        _ = try await f.mail.saveComposePresets(values, replacing: .init())
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: f.queue)), draft = MailDraft(accountId: f.account.id)
        let model = MailComposeViewModel(draft: draft, spaceScope: hub.scope(for: .work), fromDescription: "Synthetic", isAIPanelVisible: false)
        await model.loadComposePresets(applyDefault: true)
        #expect(model.authoredBodyForAI.isEmpty)
        model.bodyText = "Hello" + model.bodyText
        #expect(model.authoredBodyForAI == "Hello")
        #expect(await model.saveDraft())
        let saved = try #require(try await f.mail.draft(id: draft.id))
        #expect(saved.signature?.presetID == first.id && saved.attachments.count == 1)
        let reopened = MailComposeViewModel(draft: saved, spaceScope: hub.scope(for: .work), fromDescription: "Synthetic", isAIPanelVisible: false)
        await reopened.loadComposePresets(applyDefault: true)
        #expect(reopened.authoredBodyForAI == "Hello")
        reopened.previewPreset(second); let review = try #require(reopened.presetPreview)
        #expect(review.canReplaceSignature)
        reopened.applyPreset(review, replacing: true)
        #expect(reopened.bodyText == "Hello\n\n-- \nBeta" && reopened.attachments.isEmpty)
        #expect(reopened.bodyStyles.last?.link == "https://example.test")
        reopened.undoPreset()
        #expect(reopened.bodyText == saved.bodyText && reopened.attachments == saved.attachments && reopened.bodyStyles == saved.bodyStyles)
        let backup = try await SpaceDatabaseBackupStore(queue: f.queue, space: "work").export()
        let restored = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(restored)
        let store = SpaceDatabaseBackupStore(queue: restored, space: "work")
        let plan = try await store.plan(backup, sourceSpace: "work")
        _ = try await store.apply(plan, willCommit: { _ in })
        let roundTrip = try #require(try await MailService(databaseQueue: restored).draft(id: draft.id))
        #expect(roundTrip.signature == saved.signature && roundTrip.bodyStyles == saved.bodyStyles && roundTrip.attachments == saved.attachments)
        model.onWindowClosed(); reopened.onWindowClosed()
    }

    @Test("CID URI encoding preserves literal percent signs and non-ASCII identifiers")
    func encodedImageID() throws {
        let id = "logo%25+中文@example.test"
        let logo = MailDraftAttachment(filename: "logo.png", mimeType: "image/png", data: image.data, contentID: id)
        let draft = MailDraft(accountId: UUID(), bodyText: "\u{FFFC}", bodyStyles: [.init(range: NSRange(location: 0, length: 1), inlineImageID: id)], attachments: [logo])
        let html = try #require(try draft.formattedHTML())
        #expect(html.contains("%2525") && html.contains("%2B"))
        #expect(try MailRichText.html(html, includeImages: true).styles.first?.inlineImageID == id)
    }

    @Test("Remote rich draft edits keep their formatting when adopted")
    func remoteDraftFormatting() async throws {
        let f = try await MailServerDraftTests().fixture()
        let saved = try await f.service.save(f.service.reviewSave(f.draft)), version = try #require(saved.current)
        var external = f.draft; external.bodyText = "External body"; external.bodyStyles = [.init(range: NSRange(location: 0, length: 8), style: .bold)]
        let raw = try MailSmtpAdapter.serializedDraft(external, account: f.account, messageID: version.messageID, date: version.createdAt)
        await f.client.changeDraftRaw(uid: try #require(version.uid), data: raw)
        let read = try await f.service.reviewRead(draftID: f.draft.id)
        #expect(read.remoteChanged && read.draft.bodyStyles.first?.style.contains(.bold) == true)
        let adopted = try await f.service.adopt(read, replacing: f.draft)
        #expect(try adopted.formattedHTML()?.contains("<strong>External</strong>") == true)
    }

    @Test("Selected signature import retains its rich fragment, reads only its CID and refuses stale sources")
    func importRichSignature() async throws {
        let f = try await MailServerDraftTests().fixture()
        let folder = RemoteMailFolder(path: "Sent", name: "Sent", role: .sent)
        let summary = RemoteMessageSummary(uid: 7, messageId: "<signature@example.test>", subject: "Signature", from: [], to: [], cc: [], date: nil, isRead: true, isStarred: false, sizeBytes: 200, snippet: "")
        let body = RemoteMessageBody(textBody: nil, htmlBody: "<p>Private introduction</p><div><b>Team</b><img src='cid:logo@example.test'><a href='https://example.test'>Site</a></div>", attachments: [
            .init(filename: "logo.png", mimeType: "image/png", sizeBytes: 3, contentId: "<logo@example.test>", isInline: true, partID: "2"),
            .init(filename: "other.png", mimeType: "image/png", sizeBytes: 3, contentId: "other@example.test", isInline: true, partID: "3")])
        let mock = MockMailClient(folders: [folder], statuses: ["Sent": .init(uidValidity: 4, uidNext: 8, messageCount: 1, unreadCount: 0)], summaries: ["Sent": [summary]], bodies: [7: body])
        let service = MailSyncService(accountService: .init(databaseQueue: f.queue, space: .work), mail: f.mail, space: .work,
            clientFactory: { _ in mock }, passwordProvider: { _ in "synthetic" })
        let source = try #require(try await service.signatureSources(account: f.account, folder: folder).first)
        let preview = try await service.signaturePreview(from: source)
        let range = (preview.text as NSString).range(of: "Team\u{FFFC}Site")
        #expect(range.location != NSNotFound)
        let result = try await service.importSignature(from: source, preview: preview, range: range)
        #expect(result.body == "Team\u{FFFC}Site" && result.bodyStyles.contains { $0.style.contains(.bold) })
        #expect(result.bodyStyles.contains { $0.link == "https://example.test" })
        #expect(result.attachments.count == 1 && result.attachments.first?.contentID == "logo@example.test")
        await mock.configure(statuses: ["Sent": .init(uidValidity: 5, uidNext: 8, messageCount: 1, unreadCount: 0)])
        await #expect(throws: MailSignatureImportError.changed) { try await service.importSignature(from: source, preview: preview, range: range) }
        let otherQueue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(otherQueue)
        let other = MailSyncService(accountService: .init(databaseQueue: otherQueue, space: .personal), mail: .init(databaseQueue: otherQueue), space: .personal)
        await #expect(throws: MailSignatureImportError.changed) { try await other.importSignature(from: source, preview: preview, range: range) }
    }

    @MainActor @Test("Native link edits preserve marks and inline image attachments across editor updates")
    func nativeEditor() async throws {
        let f = try await MailServerDraftTests().fixture(), hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: f.queue))
        let logo = image
        let model = MailComposeViewModel(draft: .init(accountId: f.account.id, bodyText: "Website"), spaceScope: hub.scope(for: .work), fromDescription: "Synthetic", isAIPanelVisible: false)
        let controls = MailBodyFormatControls()
        let host = NSHostingView(rootView: MailBodyEditor(model: model, controls: controls))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 200); host.layoutSubtreeIfNeeded()
        let editor = try #require(controls.editor)
        editor.setSelectedRange(NSRange(location: 0, length: 7))
        controls.setLink("https://example.test"); controls.toggle(.bold)
        #expect(model.bodyStyles.first?.link == "https://example.test" && model.bodyStyles.first?.style.contains(.bold) == true)
        try model.addInlineImages([logo]); editor.setSelectedRange(NSRange(location: 7, length: 0)); controls.insertImages([logo])
        #expect(model.bodyText == "Website\u{FFFC}" && model.bodyStyles.last?.inlineImageID == logo.contentID)
        model.removeAttachment(logo.id)
        #expect(model.bodyText == "Website" && model.attachments.isEmpty)
        model.onWindowClosed()
    }
}
