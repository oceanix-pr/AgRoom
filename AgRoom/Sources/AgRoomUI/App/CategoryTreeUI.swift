import SwiftUI
import AgRoomCore

// MARK: - Name Sheet (Create / Rename)

struct LogicalCategoryNamePrompt: Identifiable, Equatable {
    enum Mode: Equatable {
        case createRoot
        case createChild(parentID: UUID, parentPath: String)
        case createAndAssign(itemKeys: [String], displayLabel: String)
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

struct LogicalCategoryNameSheet: View {
    let prompt: LogicalCategoryNamePrompt
    let onSubmit: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool
    @State private var name: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(prompt: LogicalCategoryNamePrompt, onSubmit: @escaping (String) async throws -> Void) {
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
            } else if case .createAndAssign(_, let displayLabel) = prompt.mode {
                Text(L.format("skills.category.assign_hint", displayLabel))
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
                errorMessage = LogicalCategoryErrorFormatter.describe(error)
                isSaving = false
            }
        }
    }
}

// MARK: - Move Category Sheet

struct LogicalCategoryMoveRequest: Identifiable, Equatable {
    let id = UUID()
    let category: LogicalCategory
}

struct LogicalCategoryMoveSheet: View {
    private enum Destination: Hashable {
        case root
        case category(UUID)
    }

    let tree: LogicalCategoryTree
    let category: LogicalCategory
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

    private var validDestinations: [(category: LogicalCategory, depth: Int)] {
        tree.orderedEntries().filter { entry in
            !excludedIDs.contains(entry.category.id)
                && tree.depth(of: entry.category.id) + movingSubtreeHeight <= LogicalCategoryTree.maxDepth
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
                ForEach(validDestinations, id: \.category.id) { entry in
                    Label(tree.breadcrumb(of: entry.category.id), systemImage: "folder")
                        .padding(.leading, CGFloat(entry.depth) * 12)
                        .tag(Destination.category(entry.category.id))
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
                errorMessage = LogicalCategoryErrorFormatter.describe(error)
                isMoving = false
            }
        }
    }
}

// MARK: - Error Formatter

@MainActor
enum LogicalCategoryErrorFormatter {
    static func describe(_ error: Error) -> String {
        if let treeError = error as? CategoryTreeError {
            return L.string(treeError.localizationKey)
        }
        if let skillError = error as? SkillCategoryError {
            return L.string(skillError.localizationKey)
        }
        return L.errorDescription(error)
    }

    static func deleteMessage(
        for category: LogicalCategory,
        in tree: LogicalCategoryTree,
        itemPluralKey: String
    ) -> String {
        let itemsLabel = L.string(itemPluralKey)
        if let parentID = category.parentId,
           let parent = tree.categories.first(where: { $0.id == parentID }) {
            return L.format("category.delete.message_to_parent", category.name, itemsLabel, parent.name)
        }
        return L.format("category.delete.message_to_uncategorized", category.name, itemsLabel)
    }
}

// MARK: - Drag Payload Codec

enum LogicalCategoryDragPayload: Equatable, Sendable {
    case item(String)
    case category(UUID)
}

struct LogicalCategoryDragCodec: Sendable {
    let domain: LogicalCategoryDomain
    let space: AppSpace

    private var prefix: String {
        "agroom-\(domain.rawValue):\(space.rawValue):"
    }

    func encodeItem(_ key: String) -> String {
        prefix + "item:" + key
    }

    func encodeCategory(_ id: UUID) -> String {
        prefix + "category:" + id.uuidString
    }

    func decode(_ raw: String) -> LogicalCategoryDragPayload? {
        guard raw.hasPrefix(prefix) else { return nil }
        let rest = String(raw.dropFirst(prefix.count))
        if rest.hasPrefix("item:") {
            let key = String(rest.dropFirst("item:".count))
            return domain.keyRule.isValid(key) ? .item(key) : nil
        }
        if rest.hasPrefix("category:") {
            let uuidString = String(rest.dropFirst("category:".count))
            return UUID(uuidString: uuidString).map(LogicalCategoryDragPayload.category)
        }
        return nil
    }
}

// MARK: - Shared Category & Uncategorized Rows

struct LogicalCategoryRowView<Actions: View>: View {
    let category: LogicalCategory
    let itemCount: Int
    let isExpanded: Bool
    let hasChildren: Bool
    let depth: Int
    let isFiltered: Bool
    let isDropTargeted: Bool
    let accessibilityPrefix: String
    let onToggleExpand: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 6) {
            if hasChildren && !isFiltered {
                Button(action: onToggleExpand) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .meetIcon(.micro, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L.string(isExpanded ? "skills.category.collapse" : "skills.category.expand"))
            } else if hasChildren {
                Image(systemName: "chevron.down")
                    .meetIcon(.micro, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 22)
            } else {
                Color.clear.frame(width: 14, height: 22)
            }

            Image(systemName: "folder.fill")
                .meetIcon(.control)
                .foregroundStyle(MeetStatusColor.resource)
                .frame(width: 16)

            Text(category.name)
                .font(MeetTypography.listTitle)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(category.name)

            Spacer(minLength: 4)

            Text(itemCount.formatted())
                .font(MeetTypography.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Menu {
                actions()
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L.format("library.item.actions", category.name))
            .accessibilityLabel(L.format("library.item.actions", category.name))
        }
        .padding(.leading, CGFloat(depth) * 14)
        .padding(.vertical, MeetSpacing.xs)
        .padding(.horizontal, MeetSpacing.sm)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard !isFiltered else { return }
            onToggleExpand()
        }
        .accessibilityIdentifier("\(accessibilityPrefix).category." + category.id.uuidString)
        .contextMenu { actions() }
    }
}

struct LogicalUncategorizedRowView: View {
    let itemCount: Int
    let isExpanded: Bool
    let isFiltered: Bool
    let isDropTargeted: Bool
    let accessibilityPrefix: String
    let onToggleExpand: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if itemCount > 0 && !isFiltered {
                Button(action: onToggleExpand) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .meetIcon(.micro, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L.string(isExpanded ? "skills.category.collapse" : "skills.category.expand"))
            } else if itemCount > 0 {
                Image(systemName: "chevron.down")
                    .meetIcon(.micro, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 22)
            } else {
                Color.clear.frame(width: 14, height: 22)
            }

            Image(systemName: "tray")
                .meetIcon(.control)
                .foregroundStyle(.secondary)
                .frame(width: 16)

            Text(L.string("skills.category.uncategorized"))
                .font(MeetTypography.listTitle)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text(itemCount.formatted())
                .font(MeetTypography.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, MeetSpacing.xs)
        .padding(.horizontal, MeetSpacing.sm)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard !isFiltered, itemCount > 0 else { return }
            onToggleExpand()
        }
        .accessibilityIdentifier("\(accessibilityPrefix).category.uncategorized")
    }
}

// MARK: - Shared Menu Builders

struct LogicalCategoryActionMenu<Extra: View>: View {
    let category: LogicalCategory
    let tree: LogicalCategoryTree
    let onNewSubcategory: () -> Void
    let onRename: () -> Void
    let onMove: () -> Void
    let onReorderEarlier: () -> Void
    let onReorderLater: () -> Void
    let onDelete: () -> Void
    @ViewBuilder let extraActions: () -> Extra

    init(
        category: LogicalCategory,
        tree: LogicalCategoryTree,
        onNewSubcategory: @escaping () -> Void,
        onRename: @escaping () -> Void,
        onMove: @escaping () -> Void,
        onReorderEarlier: @escaping () -> Void,
        onReorderLater: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        @ViewBuilder extraActions: @escaping () -> Extra = { EmptyView() }
    ) {
        self.category = category
        self.tree = tree
        self.onNewSubcategory = onNewSubcategory
        self.onRename = onRename
        self.onMove = onMove
        self.onReorderEarlier = onReorderEarlier
        self.onReorderLater = onReorderLater
        self.onDelete = onDelete
        self.extraActions = extraActions
    }

    var body: some View {
        let canAddChild = tree.depth(of: category.id) < LogicalCategoryTree.maxDepth
        let siblings = tree.children(of: category.parentId)
        let siblingIndex = siblings.firstIndex(where: { $0.id == category.id })

        Button(action: onNewSubcategory) {
            Label(L.string("skills.category.new_sub"), systemImage: "folder.badge.plus")
        }
        .disabled(!canAddChild)

        Button(action: onRename) {
            Label(L.string("skills.category.rename"), systemImage: "pencil")
        }

        Button(action: onMove) {
            Label(L.string("skills.category.move"), systemImage: "folder")
        }

        Divider()

        Button(action: onReorderEarlier) {
            Label(L.string("skills.category.order_earlier"), systemImage: "arrow.up")
        }
        .disabled(siblingIndex == nil || siblingIndex == 0)

        Button(action: onReorderLater) {
            Label(L.string("skills.category.order_later"), systemImage: "arrow.down")
        }
        .disabled(siblingIndex == nil || siblingIndex == siblings.count - 1)

        extraActions()

        Divider()

        Button(role: .destructive, action: onDelete) {
            Label(L.string("skills.category.delete"), systemImage: "trash")
        }
    }
}

struct LogicalAssignCategoryMenu: View {
    let tree: LogicalCategoryTree
    let currentCategoryID: UUID?
    let showsCurrentCheckmark: Bool
    let titleKey: String
    let onSelect: (UUID?) -> Void
    let onCreateNew: () -> Void

    init(
        tree: LogicalCategoryTree,
        currentCategoryID: UUID?,
        showsCurrentCheckmark: Bool = true,
        titleKey: String = "skills.category.move_skill",
        onSelect: @escaping (UUID?) -> Void,
        onCreateNew: @escaping () -> Void
    ) {
        self.tree = tree
        self.currentCategoryID = currentCategoryID
        self.showsCurrentCheckmark = showsCurrentCheckmark
        self.titleKey = titleKey
        self.onSelect = onSelect
        self.onCreateNew = onCreateNew
    }

    var body: some View {
        Menu {
            Button {
                onSelect(nil)
            } label: {
                if showsCurrentCheckmark && currentCategoryID == nil {
                    Label(L.string("skills.category.uncategorized"), systemImage: "checkmark")
                } else {
                    Text(L.string("skills.category.uncategorized"))
                }
            }
            let ordered = tree.orderedEntries()
            if !ordered.isEmpty {
                Divider()
                ForEach(ordered, id: \.category.id) { entry in
                    let path = tree.breadcrumb(of: entry.category.id)
                    Button {
                        onSelect(entry.category.id)
                    } label: {
                        if showsCurrentCheckmark && currentCategoryID == entry.category.id {
                            Label(path, systemImage: "checkmark")
                        } else {
                            Text(path)
                        }
                    }
                }
            }
            Divider()
            Button(action: onCreateNew) {
                Label(L.string("skills.category.new_ellipsis"), systemImage: "folder.badge.plus")
            }
        } label: {
            Label(L.string(titleKey), systemImage: "folder")
        }
    }
}
