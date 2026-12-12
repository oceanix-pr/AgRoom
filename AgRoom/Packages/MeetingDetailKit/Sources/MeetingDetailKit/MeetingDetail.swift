import SwiftUI

public enum MeetingSection: CaseIterable, Sendable {
    case transcript, visual, summary, todos

    public static func availableTabs(professional: Bool, hasVideoAttachment: Bool) -> [Self] {
        professional && hasVideoAttachment ? [.transcript, .visual, .summary, .todos] : [.transcript, .summary, .todos]
    }
}

/// The host owns playback, processing and the content of each section.
public struct MeetingDetail<Player: View, Content: View, Footer: View>: View {
    @Binding private var selection: MeetingSection
    private let sections: [MeetingSection]
    private let navigationLabel: String
    private let title: (MeetingSection) -> String
    private let player: Player
    private let content: (MeetingSection, ScrollViewProxy) -> Content
    private let footer: (MeetingSection) -> Footer

    public init(selection: Binding<MeetingSection>, professional: Bool, hasVideoAttachment: Bool,
                navigationLabel: String, title: @escaping (MeetingSection) -> String,
                @ViewBuilder player: () -> Player,
                @ViewBuilder content: @escaping (MeetingSection, ScrollViewProxy) -> Content,
                @ViewBuilder footer: @escaping (MeetingSection) -> Footer) {
        _selection = selection
        sections = MeetingSection.availableTabs(professional: professional, hasVideoAttachment: hasVideoAttachment)
        self.navigationLabel = navigationLabel
        self.title = title
        self.player = player()
        self.content = content
        self.footer = footer
    }

    public var body: some View {
        let selected = sections.contains(selection) ? selection : .transcript
        VStack(spacing: 0) {
            player
            Divider()
            Picker(navigationLabel, selection: $selection) {
                ForEach(sections, id: \.self) { section in Text(title(section)).tag(section) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
                .padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { content(selected, proxy) }
                        .frame(maxWidth: 760, alignment: .leading).padding(20).frame(maxWidth: .infinity)
                }.id(selected)
            }
            footer(selected)
        }
        .onChange(of: sections, initial: true) { if !sections.contains(selection) { selection = .transcript } }
    }
}
