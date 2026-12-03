import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    var allowsAttachmentSweep: Bool {
        // A damaged or not-yet-loaded defaults entry cannot prove that the archive is unused.
        if let stored = draftDefaults?.object(forKey: draftsKey) {
            guard let bytes = stored as? Data,
                  let persisted = try? JSONDecoder().decode([String: String].self, from: bytes),
                  persisted.values.allSatisfy(\.isEmpty) else { return false }
        }
        return isLoaded && runState.allRuns.isEmpty && attachmentPreparations.isEmpty && uncertainHandoffs.isEmpty
            && handedOffSessionIds.isEmpty && pendingConfirmations.isEmpty && pendingQuestions.isEmpty
            && inputText.isEmpty && drafts.values.allSatisfy(\.isEmpty) && pendingAttachments.isEmpty
            && draftAttachments.values.allSatisfy(\.isEmpty) && !sendQueue.hasAnyPending && skillGenerationOffers.isEmpty
            && savingCounts.values.allSatisfy { $0 == 0 } && persistFailuresBySession.isEmpty
            && metadataMutationSessionIds.isEmpty && pendingBranchSources.isEmpty && managedPastes.isEmpty
    }

    // MARK: - Attachments

    /// 待发附件落地为消息附件模型（导入失败时保留原文件名并以提示占位）
    func importAttachments(_ urls: [URL]) async -> [ChatAttachment] {
        let importAttachment = self.importAttachment, space = self.space, origins = artifactAttachmentOrigins
        let task = Task.detached(priority: .userInitiated) {
            urls.compactMap { url -> ChatAttachment? in
                guard !Task.isCancelled else { return nil }
                let imported: URL
                do { imported = try importAttachment(url, space.rawValue) }
                catch {
                    guard !Task.isCancelled else { return nil }
                    HubLogger.shared.warning("Chat attachment import failed: \(HubLogger.safeErrorSummary(error))")
                    return ChatAttachment(
                        name: url.lastPathComponent,
                        path: url.path,
                        isImage: ChatMediaKind.detect(url.absoluteString) == .image,
                        importWarning: true
                    )
                }
                return ChatAttachment(
                    name: url.lastPathComponent,
                    path: imported.path,
                    isImage: ChatMediaKind.detect(imported.absoluteString) == .image,
                    sourceArtifactVersionID: origins[url]?.versionID,
                    sourceArtifactSpace: origins[url]?.sourceSpace
                )
            }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// 重建发送给引擎的消息文本：用户文本 + 附件路径引用（重试时从附件元数据恢复）。
    /// 历史只标记归档状态。选中的旧文件随当前请求列出，避免历史裁剪后丢失可读路径。
    /// questionOverride：重试历史版本时以该版本的问句原文替代最新问句
    static func engineText(for message: ChatMessage, questionOverride: String? = nil, historical: Bool = false) -> String {
        let content = questionOverride ?? message.content
        guard let attachments = message.attachments, !attachments.isEmpty else {
            return content
        }
        if historical {
            let note = "[Historical attachments archived. Only attachments listed in the latest request are available.]"
            return content.isEmpty ? note : content + "\n\n" + note
        }
        return appendingAttachments(attachments, to: content)
    }

    static func appendingAttachments(_ attachments: [ChatAttachment], to content: String) -> String {
        guard !attachments.isEmpty else { return content }
        var lines: [String] = []
        for attachment in attachments {
            if attachment.importWarning == true { lines.append("- \(attachment.name) (import failed, unavailable)"); continue }
            let hint: String
            if AttachmentService.isAudio(url: URL(fileURLWithPath: attachment.path)) {
                hint = "audio file — use transcribe_audio to get its transcript"
            } else if attachment.mediaKind == .image {
                hint = "image file"
            } else if attachment.mediaKind == .video {
                hint = "video file"
            } else {
                hint = "file"
            }
            lines.append("- \(attachment.path) (\(hint))")
        }
        let section = "[Attached files]\n" + lines.joined(separator: "\n")
        return content.isEmpty
            ? section
            : content + "\n\n" + section
    }

    /// 追加待发附件（去重）
    func addAttachments(_ urls: [URL]) {
        for url in urls where !pendingAttachments.contains(url) {
            pendingAttachments.append(url)
        }
    }

    func appendSearchReference(_ preview: SpaceSearchPreview, expectedSessionID: UUID?) throws {
        guard spaceScope.isCurrent && spaceScope.space == space, preview.hit.space == space,
              activeSessionId == expectedSessionID, activeSkillGenerationOffer == nil,
              preview.canQuote else { throw SpaceSearchError.invalidScope }
        let text = SearchReferenceDraft.text(preview)
        inputText += (inputText.isEmpty ? "" : "\n\n") + text
        saveDraftForActive()
    }

    func attachArtifactSnapshot(_ artifact: TaskArtifact, url: URL, store: TaskArtifactStore? = nil) {
        guard artifact.sourceSpace == space, artifact.versionID != nil else { return }
        do {
            guard let store = store ?? spaceScope.makeArtifactStore() else { throw TaskArtifactError.storage }
            artifactAttachmentPins[url] = try store.pinPreview(artifact, at: url)
            artifactAttachmentOrigins[url] = artifact
            addAttachments([url])
        } catch { errorMessage = L.errorDescription(error) }
    }

    func pruneArtifactAttachmentPins() {
        let used = Set(importingURLs.values.flatMap { $0 } + pendingAttachments + draftAttachments.values.flatMap { $0 } + sendQueue.attachmentURLs + skillGenerationOffers.values.flatMap(\.attachments))
        for url in managedPastes.subtracting(used) {
            SpaceTemporaryImages().discardPaste(url, space: space)
            managedPastes.remove(url)
        }
        artifactAttachmentPins = artifactAttachmentPins.filter { used.contains($0.key) }
        artifactAttachmentOrigins = artifactAttachmentOrigins.filter { used.contains($0.key) }
    }

    func removeAttachment(_ url: URL) {
        pendingAttachments.removeAll { $0 == url }
    }

    /// Prepare a draft from a verified, pinned version. An occupied or waiting
    /// source keeps its own draft; new drafts use only registered workspace IDs.
    /// This method never sends, executes a tool, or expands directory authority.
    @discardableResult
    func prepareArtifactContinuation(_ artifact: TaskArtifact, sessionID: UUID?, workspaceID: String?, mode: ChatMode? = nil,
                                     snapshot: URL? = nil, store: TaskArtifactStore? = nil) async -> Bool {
        let ticket = UUID(); artifactContinuationID = ticket
        let originSpace = space
        do {
            guard let sessionService else { throw TaskArtifactError.storage }
            guard artifact.sourceSpace == nil || artifact.sourceSpace == originSpace else { throw TaskArtifactError.unsafeFile }
            var pin: TaskArtifactPreviewPin?
            if let snapshot {
                guard let store = store ?? spaceScope.makeArtifactStore() else { throw TaskArtifactError.storage }
                pin = try store.pinPreview(artifact, at: snapshot)
            }
            await load()
            if let sessionID, session(id: sessionID) == nil { await refreshFromDatabase() }
            var hasSavedPending = false
            if let sessionID, session(id: sessionID) != nil {
                let pending = try await sessionService.getPendingSnapshots(id: sessionID)
                hasSavedPending = pending.confirmation != nil || pending.question != nil
            }
            guard !Task.isCancelled, artifactContinuationID == ticket, space == originSpace, spaceScope.selectedSpace == originSpace else { return false }
            guard isLoaded else { throw TaskArtifactError.storage }
            if activeSessionId == nil, !inputText.isEmpty || !pendingAttachments.isEmpty {
                let text = inputText
                newSession()
                inputText = text
                saveDraftForActive()
            }
            let source = sessionID.flatMap { session(id: $0) }
            let hasSourceDraft = source.map { value in
                let text = activeSessionId == value.id ? inputText : (drafts[value.id] ?? "")
                let files = activeSessionId == value.id ? pendingAttachments : (draftAttachments[value.id] ?? [])
                return !text.isEmpty || !files.isEmpty
            } ?? false
            if let source, !hasSourceDraft, (!source.isHidden || showHiddenSessions), !protectsLocalState(source.id),
               !hasSavedPending {
                setSessionFilter(source.isArchived ? .archived : .active)
                activeSessionId = source.id
            } else {
                let requestedWorkspace = source?.workspaceId ?? workspaceID
                let workspace = taskWorkspace(id: requestedWorkspace) ?? workspaces.first(where: \.isDefault)
                setSessionFilter(.active)
                newSession(workspaceId: workspace?.id, workflowHint: source?.mode ?? mode ?? .chat)
            }
            if let snapshot, let pin {
                artifactAttachmentPins[snapshot] = pin
                artifactAttachmentOrigins[snapshot] = artifact
                addAttachments([snapshot])
            }
            inputText = snapshot.map { L.format("product.artifact.continue.version.prompt", $0.lastPathComponent) }
                ?? L.format("product.artifact.continue.prompt", artifact.path)
            saveDraftForActive()
            return true
        } catch {
            guard artifactContinuationID == ticket, space == originSpace else { return false }
            errorMessage = L.errorDescription(error)
            return false
        }
    }

    /// Keep Return from sending just the text while the pasteboard is still being decoded.
    private func startAttachmentLoad() -> @MainActor @Sendable ([URL], [URL], Bool) -> Void {
        let owner = space, session = activeSessionId, generation = folderDraftSessionGeneration
        loadingAttachmentBatches[session, default: 0] += 1
        return { [weak self] files, pastes, failed in
            if let self {
                let remaining = self.loadingAttachmentBatches[session, default: 1] - 1
                self.loadingAttachmentBatches[session] = remaining > 0 ? remaining : nil
            }
            guard let self, self.spaceScope.isCurrent, self.space == owner, self.activeSessionId == session,
                  self.folderDraftSessionGeneration == generation else {
                for url in pastes { SpaceTemporaryImages().discardPaste(url, space: owner) }
                return
            }
            self.managedPastes.formUnion(pastes)
            self.addAttachments(files + pastes)
            if failed { self.errorMessage = L.string("chat.attach.paste_failed") }
        }
    }

    func handleDrop(_ providers: [NSItemProvider]) {
        handlePaste(providers)
    }

    /// 粘贴回调：剪贴板中的文件 URL 直接并入；位图（截图/复制的图片）落临时文件后并入。
    /// 与拖放同源，最终都汇入 pendingAttachments 单一状态
    func handlePaste(_ providers: [NSItemProvider]) {
        let collector = URLCollector()
        let staged = URLCollector()
        let pasteSpace = space, finish = startAttachmentLoad()
        let group = DispatchGroup()
        var requested = 0
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                requested += 1
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let data = item as? Data,
                       let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                        collector.append(url)
                    } else if let url = item as? URL, url.isFileURL {
                        collector.append(url)
                    }
                }
            } else if let typeIdentifier = Self.preferredImageType(provider.registeredTypeIdentifiers) {
                requested += 1
                group.enter()
                provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                    guard let data else {
                        group.leave()
                        return
                    }
                    // 落盘离开主 actor（图片可能很大），写完再统一并入待发附件
                    DispatchQueue.global(qos: .userInitiated).async {
                        if let url = Self.writePastedImage(data, space: pasteSpace) {
                            staged.append(url)
                        }
                        group.leave()
                    }
                }
            }
        }
        group.notify(queue: .main) { [requested] in
            let files = collector.urls, pastes = staged.urls
            finish(files, pastes, files.count + pastes.count < requested)
        }
    }

    private static func preferredImageType(_ types: [String]) -> String? {
        [UTType.png, .jpeg, .tiff].map(\.identifier).first(where: types.contains)
            ?? types.first { UTType($0)?.conforms(to: .image) == true }
    }

    /// TextField 的原生粘贴会先消费 ⌘V；从剪贴板直接提取文件或位图，
    /// 让输入框只在纯文本时继续执行系统粘贴。
    @discardableResult
    func handlePasteboard(_ pasteboard: NSPasteboard) -> Bool {
        var fileURLs: [URL] = []
        var images: [Data] = []

        for item in pasteboard.pasteboardItems ?? [] {
            if let value = item.string(forType: .fileURL),
               let url = URL(string: value), url.isFileURL {
                fileURLs.append(url)
                continue
            }
            if let type = Self.preferredImageType(item.types.map(\.rawValue)), let data = item.data(forType: .init(type)) {
                images.append(data)
            }
        }

        // 某些 App 只公开 NSImage 可读表示，没有可直接读取的图片 item 数据。
        if fileURLs.isEmpty, images.isEmpty,
           let image = NSImage(pasteboard: pasteboard),
           let data = image.tiffRepresentation {
            images.append(data)
        }

        guard !fileURLs.isEmpty || !images.isEmpty else { return false }
        addAttachments(fileURLs)
        if !images.isEmpty {
            let pasteSpace = space, finish = startAttachmentLoad()
            Task.detached(priority: .userInitiated) { [images] in
                let urls = images.compactMap { Self.writePastedImage($0, space: pasteSpace) }
                await finish([], urls, urls.count != images.count)
            }
        }
        return true
    }

    nonisolated private static func writePastedImage(_ data: Data, space: AppSpace) -> URL? {
        do {
            let image = try ConversationImage.prepare(data)
            guard let ext = UTType(mimeType: image.mimeType)?.preferredFilenameExtension else { return nil }
            return try SpaceTemporaryImages().write(image.data, kind: .paste, space: space, ext: ext)
        } catch {
            HubLogger.shared.warning("Chat image paste failed: \(HubLogger.safeErrorSummary(error))")
            return nil
        }
    }
}
