import SwiftUI
import AgRoomCore

// MARK: - Name Sheet (Create / Rename)

struct SkillCategoryNamePrompt: Identifiable, Equatable {
    enum Mode: Equatable {
        case createRoot
        case createChild(parentID: UUID, parentPath: String)
        case createAndAssign(skillName: String, skillDisplayName: String)
        case rename(categoryID: UUID, currentName: String)
    }

    let id = UUID()
    let mode: Mode

    var initialName: String {
        if case .rename(_, let currentName) = mode { return currentName }
        return ""
    }

    var titleKey: String {
        switch mode {
        case .createRoot, .createAndAssign: "skills.category.new"
        case .createChild: "skills.category.new_sub"
        case .rename: "skills.category.rename"
        }
    }

    var submitKey: String {
        switch mode {
        case .rename: "common.save"
        default: "common.create"
        }
    }
}

struct SkillCategoryNameSheet: View {
    let prompt: SkillCategoryNamePrompt
    let onSubmit: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool
    @State private var name: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(prompt: SkillCategoryNamePrompt, onSubmit: @escaping (String) async throws -> Void) {
        self.prompt = prompt
        self.onSubmit = onSubmit
        self._name = State(initialValue: prompt.initialName)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpacing.md) {
            Text(L.string(prompt.titleKey))
                .font(MeetTypography.pageTitle)

            if case .createChild(_, let parentPath) = prompt.mode {
                Text(L.format("skills.category.parent_hint", parentPath))
                    .font(MeetTypography.control)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if case .createAndAssign(_, let skillDisplayName) = prompt.mode {
                Text(L.format("skills.category.assign_hint", skillDisplayName))
                    .font(MeetTypography.control)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            TextField(L.string("skills.category.name_placeholder"), text: $name)
                .textFieldStyle(.roundedBorder)
                .font(MeetTypography.control)
                .focused($isFocused)
                .disabled(isSaving)
                .onSubmit { submit() }

            if let errorMessage {
                Text(errorMessage)
                    .font(MeetTypography.secondary)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isSaving {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(L.string("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button(L.string(prompt.submitKey)) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedName.isEmpty || isSaving)
            }
        }
        .padding(MeetSpacing.xl)
        .frame(width: 400)
        .interactiveDismissDisabled(isSaving)
        .onAppear { isFocused = true }
    }

    private func submit() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await onSubmit(trimmed)
                dismiss()
            } catch {
                errorMessage = SkillCategoryErrorFormatter.describe(error)
                isSaving = false
            }
        }
    }
}

// MARK: - Move Category Sheet

struct SkillCategoryMoveRequest: Identifiable, Equatable {
    let id = UUID()
    let category: SkillCategory
}

struct SkillCategoryMoveSheet: View {
    private enum Destination: Hashable {
        case root
        case category(UUID)
    }

    let tree: SkillCategoryTree
    let category: SkillCategory
    let onMove: (UUID?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Destination?
    @State private var isMoving = false
    @State private var errorMessage: String?

    private var excludedIDs: Set<UUID> {
        tree.descendantIDs(of: category.id)
    }

    private var movingSubtreeHeight: Int {
        tree.subtreeHeight(of: category.id)
    }

    private var validDestinations: [(category: SkillCategory, depth: Int)] {
        tree.orderedEntries().filter { entry in
            !excludedIDs.contains(entry.category.id)
                && tree.depth(of: entry.category.id) + movingSubtreeHeight <= SkillCategoryTree.maxDepth
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpacing.md) {
            Text(L.string("skills.category.move"))
                .font(MeetTypography.pageTitle)
            Text(L.format("skills.category.move.help", category.name))
                .font(MeetTypography.control)
                .foregroundStyle(.secondary)

            List(selection: $selection) {
                Label(L.string("skills.category.root"), systemImage: "square.grid.2x2")
                    .tag(Destination.root)
                    .foregroundStyle(selection == .root ? Color.white : Color.primary)
                ForEach(validDestinations, id: \.category.id) { entry in
                    Label(tree.breadcrumb(of: entry.category.id), systemImage: "folder")
                        .padding(.leading, CGFloat(entry.depth) * 12)
                        .tag(Destination.category(entry.category.id))
                        .foregroundStyle(selection == .category(entry.category.id) ? Color.white : Color.primary)
                }
            }
            .font(MeetTypography.navigation)
            .disabled(isMoving)

            if let errorMessage {
                Text(errorMessage)
                    .font(MeetTypography.secondary)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isMoving { ProgressView().controlSize(.small) }
                Spacer()
                Button(L.string("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isMoving)
                Button(L.string("skills.category.move.confirm")) { performMove() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(selection == nil || isMoving)
            }
        }
        .padding(MeetSpacing.xl)
        .frame(width: 460, height: 400)
        .interactiveDismissDisabled(isMoving)
        .onAppear {
            selection = category.parentId.map(Destination.category) ?? .root
        }
    }

    private func performMove() {
        guard let selection, !isMoving else { return }
        let targetParent: UUID? = switch selection {
        case .root: nil
        case .category(let id): id
        }
        isMoving = true
        errorMessage = nil
        Task {
            do {
                try await onMove(targetParent)
                dismiss()
            } catch {
                errorMessage = SkillCategoryErrorFormatter.describe(error)
                isMoving = false
            }
        }
    }
}

// MARK: - Error Formatter

@MainActor
enum SkillCategoryErrorFormatter {
    static func describe(_ error: Error) -> String {
        if let categoryError = error as? SkillCategoryError {
            return L.string(categoryError.localizationKey)
        }
        return L.errorDescription(error)
    }
}
